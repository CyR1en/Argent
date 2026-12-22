import Accelerate
import Foundation

enum AttentionGuidedFusion {
    /// What the fusion takes from the original and the attention, and nothing of the model's picture: ready before that is decoded.
    struct Prepared: Sendable {
        let width: Int
        let height: Int
        fileprivate let inside: [UInt8]
        fileprivate let merged: [Float]
        fileprivate let high: [Float]
    }

    private struct Input: @unchecked Sendable {
        let picture: UnsafePointer<UInt8>
        let inside: UnsafePointer<UInt8>
    }

    private struct Planes: @unchecked Sendable {
        let high: UnsafeMutablePointer<Float>
        let merged: UnsafeMutablePointer<Float>
    }

    private struct Drawing: @unchecked Sendable {
        let high: UnsafePointer<Float>
        let merged: UnsafePointer<Float>
        let out: UnsafeMutablePointer<UInt8>
    }

    static func fuse(original: [UInt8], removed: [UInt8], attention: [UInt8], width: Int, height: Int) -> [UInt8] {
        fuse(prepare(original: original, attention: attention, width: width, height: height), removed: removed)
    }

    static func prepare(original: [UInt8], attention: [UInt8], width: Int, height: Int) -> Prepared {
        let plane = width * height, scale = ObjectClear.latentScale, latentWidth = width / scale
        precondition(original.count == 3 * plane && attention.count == latentWidth * (height / scale))
        // cv2.threshold is strict; each latent repeated over its 8 x 8 pixels.
        var inside = [UInt8](repeating: 0, count: plane)
        for y in 0..<height {
            for x in 0..<width where attention[(y / scale) * latentWidth + x / scale] > 128 { inside[y * width + x] = 1 }
        }
        var merged = [Float](repeating: 0, count: plane), high = [Float](repeating: 0, count: 3 * plane)
        original.withUnsafeBufferPointer { original in
            inside.withUnsafeBufferPointer { inside in
                merged.withUnsafeMutableBufferPointer { merged in
                    high.withUnsafeMutableBufferPointer { high in
                        let input = Input(picture: original.baseAddress!, inside: inside.baseAddress!)
                        let planes = Planes(high: high.baseAddress!, merged: merged.baseAddress!)
                        DispatchQueue.concurrentPerform(iterations: 4) { c in
                            if c == 3 {
                                merge(input.inside, width: width, height: height, into: planes.merged)
                            } else {
                                let sum = planes.high + c * plane
                                wavelets(of: input, channel: c, width: width, height: height) { current, low in
                                    for p in 0..<plane { sum[p] += current[p] - low[p] }
                                }
                            }
                        }
                    }
                }
            }
        }
        return Prepared(width: width, height: height, inside: inside, merged: merged, high: high)
    }

    static func fuse(_ prepared: Prepared, removed: [UInt8]) -> [UInt8] {
        let width = prepared.width, height = prepared.height, plane = width * height
        precondition(removed.count == 3 * plane)
        var out = [UInt8](repeating: 0, count: 3 * plane)
        removed.withUnsafeBufferPointer { removed in
            prepared.inside.withUnsafeBufferPointer { inside in
                prepared.high.withUnsafeBufferPointer { high in
                    prepared.merged.withUnsafeBufferPointer { merged in
                        out.withUnsafeMutableBufferPointer { out in
                            let input = Input(picture: removed.baseAddress!, inside: inside.baseAddress!)
                            let to = Drawing(high: high.baseAddress!, merged: merged.baseAddress!, out: out.baseAddress!)
                            DispatchQueue.concurrentPerform(iterations: 3) { c in
                                compose(input, to, channel: c, width: width, height: height)
                            }
                        }
                    }
                }
            }
        }
        return out
    }

    private static func compose(_ input: Input, _ to: Drawing, channel c: Int, width: Int, height: Int) {
        let plane = width * height, high = to.high + c * plane, merged = to.merged
        withUnsafeTemporaryAllocation(of: Float.self, capacity: 2 * plane) { room in
            let style = room.baseAddress!, drawn = style + plane
            var level = 0
            wavelets(of: input, channel: c, width: width, height: height) { _, low in
                level += 1
                if level == levels { style.update(from: low, count: plane) }
            }
            vDSP_vfltu8(input.picture + c, 3, drawn, 1, vDSP_Length(plane))
            for p in 0..<plane {
                let m = merged[p], wave = min(max((high[p] + style[p]) * 255, 0), 255).rounded(.towardZero)
                drawn[p] = wave * (1 - m) + drawn[p] * m
            }
            vDSP_vfixu8(drawn, 1, to.out + c, 3, vDSP_Length(plane))
        }
    }

    private static let levels = 5

    /// One channel outside the mask, 0 to 1, blurred five times over: `each` is given what went into a blur and what came out.
    private static func wavelets(of input: Input, channel: Int, width: Int, height: Int,
                                 _ each: (_ current: UnsafePointer<Float>, _ low: UnsafePointer<Float>) -> Void) {
        let plane = width * height
        withUnsafeTemporaryAllocation(of: Float.self, capacity: 2 * plane) { room in
            var current = room.baseAddress!, low = current + plane
            vDSP_vfltu8(input.picture + channel, 3, current, 1, vDSP_Length(plane))
            for p in 0..<plane { current[p] = current[p] * (input.inside[p] == 0 ? 1 : 0) / 255 }
            for level in 0..<levels {
                waveletBlur(current, width: width, height: height, radius: 1 << level, into: low)
                each(current, low)
                swap(&current, &low)
            }
        }
    }

    /// The 3 x 3 blur, then past a radius of 1 the zoom down by it and up again. Only the blurred rows the zoom reads are made.
    static func waveletBlur(_ x: UnsafePointer<Float>, width: Int, height: Int, radius: Int, into out: UnsafeMutablePointer<Float>) {
        guard radius > 1 else {
            for y in 0..<height { blur3(x, row: y, width: width, height: height, into: out + y * width) }
            return
        }
        let smallHeight = Int((Double(height) / Double(radius)).rounded(.toNearestOrEven))
        let smallWidth = Int((Double(width) / Double(radius)).rounded(.toNearestOrEven))
        withUnsafeTemporaryAllocation(of: Float.self, capacity: smallWidth * smallHeight + 2 * width) { room in
            let small = room.baseAddress!, upper = small + smallWidth * smallHeight, lower = upper + width
            zoomLinear(width: width, height: height, toWidth: smallWidth, toHeight: smallHeight, into: small) { r0, r1 in
                blur3(x, row: r0, width: width, height: height, into: upper)
                blur3(x, row: r1, width: width, height: height, into: lower)
                return (UnsafePointer(upper), UnsafePointer(lower))
            }
            zoomLinear(width: smallWidth, height: smallHeight, toWidth: width, toHeight: height, into: out) { r0, r1 in
                (UnsafePointer(small + r0 * smallWidth), UnsafePointer(small + r1 * smallWidth))
            }
        }
    }

    /// A row of `_blur3`: scipy.ndimage.convolve with `[1 2 1; 2 4 2; 1 2 1] / 16`, the edge repeated, summed in doubles in the
    /// reference's order. The weights are powers of two, so a product is exact and adding it fused rounds as adding it apart does.
    static func blur3(_ x: UnsafePointer<Float>, row y: Int, width: Int, height: Int, into out: UnsafeMutablePointer<Float>) {
        let above = x + max(y - 1, 0) * width, here = x + y * width, below = x + min(y + 1, height - 1) * width
        @inline(__always) func value(_ left: Int, _ column: Int, _ right: Int) -> Float {
            Float((0.0).addingProduct(Double(above[left]), 0.0625).addingProduct(Double(above[column]), 0.125)
                .addingProduct(Double(above[right]), 0.0625).addingProduct(Double(here[left]), 0.125)
                .addingProduct(Double(here[column]), 0.25).addingProduct(Double(here[right]), 0.125)
                .addingProduct(Double(below[left]), 0.0625).addingProduct(Double(below[column]), 0.125)
                .addingProduct(Double(below[right]), 0.0625))
        }
        out[0] = value(0, 0, min(1, width - 1))
        for column in 1..<max(width - 1, 1) { out[column] = value(column - 1, column, column + 1) }
        out[width - 1] = value(max(width - 2, 0), width - 1, width - 1)
    }

    /// `_zoom_linear`: scipy.ndimage.zoom with order 1, the corners of input and output aligned, in doubles. `rows` gives the two
    /// rows a row of the output lies between.
    static func zoomLinear(width: Int, height: Int, toWidth: Int, toHeight: Int, into out: UnsafeMutablePointer<Float>,
                           rows: (Int, Int) -> (UnsafePointer<Float>, UnsafePointer<Float>)) {
        func axis(_ sizeIn: Int, _ sizeOut: Int) -> [(first: Int, second: Int, before: Double, after: Double)] {
            (0..<sizeOut).map { i in
                let source = sizeOut > 1 ? Double(i) * (Double(sizeIn - 1) / Double(sizeOut - 1)) : 0
                let i0 = min(Int(source.rounded(.down)), sizeIn - 1), t = source - Double(i0)
                return (i0, min(i0 + 1, sizeIn - 1), 1 - t, t)
            }
        }
        let down = axis(height, toHeight)
        axis(width, toWidth).withUnsafeBufferPointer { columns in
            withUnsafeTemporaryAllocation(of: Double.self, capacity: width) { across in
                let across = across.baseAddress!
                for (j, row) in down.enumerated() {
                    let (upper, lower) = rows(row.first, row.second), before = row.before, after = row.after
                    for i in 0..<width { across[i] = Double(upper[i]) * before + Double(lower[i]) * after }
                    let target = out + j * toWidth
                    for i in 0..<toWidth {
                        let column = columns[i]
                        target[i] = Float(across[column.first] * column.before + across[column.second] * column.after)
                    }
                }
            }
        }
    }

    /// How much of the model's picture to keep: the mask, and round it the mask grown and softened.
    private static func merge(_ inside: UnsafePointer<UInt8>, width: Int, height: Int, into merged: UnsafeMutablePointer<Float>) {
        let plane = width * height
        withUnsafeTemporaryAllocation(of: UInt8.self, capacity: plane) { dilated in
            dilateEllipse21(inside, width: width, height: height, into: dilated.baseAddress!)
            gaussian9(UnsafePointer(dilated.baseAddress!), width: width, height: height, into: merged)
        }
        for p in 0..<plane { merged[p] = min(max(max(Float(inside[p]), merged[p]), 0), 1) }
    }

    /// `_dilate_ellipse21`: cv2.dilate by the 21 x 21 ellipse, the greatest value under it, the picture's outside ignored.
    static func dilateEllipse21(_ x: UnsafePointer<UInt8>, width: Int, height: Int, into out: UnsafeMutablePointer<UInt8>) {
        let reaches = (-10...10).map { dy in Int((10 * (Double(100 - dy * dy) / 100).squareRoot()).rounded(.toNearestOrEven)) }
        let plane = width * height
        out.update(repeating: 0, count: plane)
        withUnsafeTemporaryAllocation(of: UInt8.self, capacity: plane) { span in
            // The value widened by one more pixel a side each time round, and laid on the rows the ellipse is that wide at.
            let span = span.baseAddress!
            span.update(from: x, count: plane)
            for reach in 0...10 {
                if reach > 0 {
                    for y in 0..<height {
                        let row = span + y * width, from = x + y * width
                        for column in min(reach, width)..<width { row[column] = max(row[column], from[column - reach]) }
                        for column in 0..<max(width - reach, 0) { row[column] = max(row[column], from[column + reach]) }
                    }
                }
                for (index, wide) in reaches.enumerated() where wide == reach {
                    let dy = index - 10
                    for y in max(-dy, 0)..<max(min(height - dy, height), max(-dy, 0)) {
                        let row = out + y * width, from = span + (y + dy) * width
                        for column in 0..<width { row[column] = max(row[column], from[column]) }
                    }
                }
            }
        }
    }

    /// `_gaussian9`: cv2.GaussianBlur with 9 taps of sigma 2 a side, the border mirrored without repeating the edge, in doubles.
    static func gaussian9(_ x: UnsafePointer<UInt8>, width: Int, height: Int, into out: UnsafeMutablePointer<Float>) {
        var kernel = (0..<9).map { Foundation.exp(-Double(($0 - 4) * ($0 - 4)) / 8) }
        let sum = ObjectClear.numpySum(kernel)
        kernel = kernel.map { Double(Float($0 / sum)) }
        func mirror(_ i: Int, _ n: Int) -> Int {
            var i = i
            if i < 0 { i = -i }
            if i >= n { i = 2 * (n - 1) - i }
            return i
        }
        withUnsafeTemporaryAllocation(of: Double.self, capacity: width * height + 2 * width + 8) { room in
            let rows = room.baseAddress!, line = rows + width * height, total = line + width + 8
            // Tap by tap over a whole row: each pixel's nine terms are still added in their order.
            for y in 0..<height {
                let from = x + y * width, to = rows + y * width
                for i in 0..<(width + 8) { line[i] = Double(from[mirror(i - 4, width)]) }
                to.update(repeating: 0, count: width)
                for k in 0..<9 {
                    let weight = kernel[k], tap = line + k
                    for column in 0..<width { to[column] += tap[column] * weight }
                }
            }
            for y in 0..<height {
                total.update(repeating: 0, count: width)
                for k in 0..<9 {
                    let weight = kernel[k], tap = rows + mirror(y + k - 4, height) * width
                    for column in 0..<width { total[column] += tap[column] * weight }
                }
                for column in 0..<width { out[y * width + column] = Float(total[column]) }
            }
        }
    }

    /// `resize_bicubic_u8`: Pillow's `resize` of an 8-bit grey picture with its default bicubic, 22-bit fixed point, columns then
    /// rows, each pass rounded to 8 bits. How `run_oc.py` brings the attention map to the working size.
    static func resizeBicubic(_ gray: [UInt8], width: Int, height: Int, toWidth: Int, toHeight: Int) -> [UInt8] {
        precondition(gray.count == width * height)
        let columns = pillowCoefficients(from: width, to: toWidth), rows = pillowCoefficients(from: height, to: toHeight)
        // As Pillow, in 32 bits: 255 times the weights' sizes, which add up to under 1.5 in 22 bits, is short of 2^31.
        var across = [Int32](repeating: 0, count: height * toWidth), out = [UInt8](repeating: 0, count: toWidth * toHeight)
        across.withUnsafeMutableBufferPointer { across in
            gray.withUnsafeBufferPointer { gray in
                for (i, column) in columns.enumerated() {
                    for y in 0..<height {
                        var sum: Int32 = 1 << 21
                        for (k, weight) in column.weights.enumerated() { sum &+= Int32(gray[y * width + column.first + k]) &* weight }
                        across[y * toWidth + i] = min(max(sum >> 22, 0), 255)
                    }
                }
            }
            out.withUnsafeMutableBufferPointer { out in
                withUnsafeTemporaryAllocation(of: Int32.self, capacity: toWidth) { total in
                    for (j, row) in rows.enumerated() {
                        total.update(repeating: 1 << 21)
                        for (k, weight) in row.weights.enumerated() {
                            let from = across.baseAddress! + (row.first + k) * toWidth
                            for i in 0..<toWidth { total[i] &+= from[i] &* weight }
                        }
                        for i in 0..<toWidth { out[j * toWidth + i] = UInt8(truncatingIfNeeded: min(max(total[i] >> 22, 0), 255)) }
                    }
                }
            }
        }
        return out
    }

    private static func bicubic(_ x: Double) -> Double {
        let x = abs(x), a = -0.5
        if x < 1 { return ((a + 2) * x - (a + 3)) * x * x + 1 }
        if x < 2 { return (((x - 5) * x + 8) * x - 4) * a }
        return 0
    }

    private static func pillowCoefficients(from sizeIn: Int, to sizeOut: Int) -> [(first: Int, weights: [Int32])] {
        let scale = Double(sizeIn) / Double(sizeOut), filterScale = max(scale, 1), support = 2 * filterScale
        return (0..<sizeOut).map { i in
            let center = (Double(i) + 0.5) * scale
            let lo = max(Int(center - support + 0.5), 0), hi = min(Int(center + support + 0.5), sizeIn)
            var weights = (0..<(hi - lo)).map { j in bicubic((Double(j + lo) - center + 0.5) / filterScale) }
            let sum = ObjectClear.numpySum(weights)
            weights = weights.map { $0 / sum }
            return (lo, weights.map { $0 < 0 ? Int32(-0.5 + $0 * Double(1 << 22)) : Int32(0.5 + $0 * Double(1 << 22)) })
        }
    }
}

import Foundation

public struct ModelSquareLayout: Sendable, Equatable, Codable {
    public let side: Int
    public let contentWidth: Int
    public let contentHeight: Int
    public let originX: Int
    public let originY: Int

    public init(side: Int, contentWidth: Int, contentHeight: Int, originX: Int, originY: Int) {
        self.side = side; self.contentWidth = contentWidth; self.contentHeight = contentHeight
        self.originX = originX; self.originY = originY
    }

    public init(side: Int, width: Int, height: Int) {
        let scale = Double(side) / Double(max(width, height))
        let w = max(1, min(side, Int((Double(width) * scale).rounded())))
        let h = max(1, min(side, Int((Double(height) * scale).rounded())))
        self.init(side: side, contentWidth: w, contentHeight: h, originX: (side - w) / 2, originY: (side - h) / 2)
    }

    var isInside: Bool {
        contentWidth > 0 && contentHeight > 0 && originX >= 0 && originY >= 0 && contentWidth <= side && contentHeight <= side
            && originX <= side - contentWidth && originY <= side - contentHeight
    }
}

public struct ModelSquare: Sendable {
    /// ImageNet's mean and standard deviation, which both models were trained with.
    public static let mean: SIMD3<Float> = [0.485, 0.456, 0.406]
    public static let std: SIMD3<Float> = [0.229, 0.224, 0.225]

    public struct Padding: Sendable, Equatable, Hashable, Codable, CustomStringConvertible {
        public var mirrored: Int
        public var isBlack: Bool
        public init(mirrored: Int) { self.mirrored = max(0, mirrored); isBlack = false }
        private init(black: Void) { mirrored = 0; isBlack = true }
        public static let edge = Padding(mirrored: 0)
        public static let mirror = Padding(mirrored: Int.max)
        public static let black = Padding(black: ())
        public var description: String {
            if isBlack { return "black" }
            switch mirrored {
            case 0: return "edge"
            case Int.max: return "mirror"
            default: return "mirror \(mirrored), then edge"
            }
        }
    }

    public let layout: ModelSquareLayout
    public let padding: Padding
    public let input: [Float16]

    public init(layout: ModelSquareLayout, padding: Padding = .edge, input: [Float16]) {
        precondition(cellCount(3, layout.side, layout.side) == input.count, "a square's input is 3 × side × side")
        self.layout = layout
        self.padding = padding
        self.input = input
    }

    public init(_ picture: MaskInputPicture, side: Int, padding: Padding) {
        let layout = ModelSquareLayout(side: side, width: picture.width, height: picture.height)
        let content = picture.modelContents[side] ?? picture.withPixels { pixels, bytesPerRow in
            Self.areaResize(pixels, width: picture.width, height: picture.height, bytesPerPixel: MaskInputPicture.bytesPerPixel,
                            bytesPerRow: bytesPerRow, toWidth: layout.contentWidth, height: layout.contentHeight)
        }
        self.init(contentRGB8: content, layout: layout, padding: padding)
    }

    public static func recipe(side: Int, padding: Padding) -> String { "square \(side), area-resized, centred, padding \(padding)" }

    @inline(__always) static func source(_ i: Int, count n: Int, padding: Padding) -> Int {
        guard i < 0 || i >= n else { return i }
        guard n > 1, padding.mirrored > 0 else { return min(max(i, 0), n - 1) }
        let past = min(i < 0 ? -i : i - (n - 1), padding.mirrored)
        let period = 2 * (n - 1)
        var j = (i < 0 ? past : n - 1 + past) % period
        if j >= n { j = period - j }
        return j
    }

    private static let normalised: [[Float16]] = (0..<3).map { c in
        (0...255).map { Float16(((Float($0) / 255) - mean[c]) / std[c]) }
    }

    public init(contentRGB8 content: [UInt8], layout: ModelSquareLayout, padding: Padding = .edge) {
        let n = layout.side, w = layout.contentWidth, h = layout.contentHeight, left = layout.originX, top = layout.originY
        precondition(layout.isInside && cellCount(3, n, n) != nil, "content lies inside its square")
        precondition(cellCount(w, h, 3) == content.count, "content is contentWidth × contentHeight RGB")
        let plane = n * n
        let columns = (0..<n).map { Self.source($0 - left, count: w, padding: padding) }
        let input = MaskPlanes.made(3 * plane) { (input: UnsafeMutablePointer<Float16>) in
            content.withUnsafeBufferPointer { content in
                for c in 0..<3 {
                    let out = input + c * plane
                    Self.normalised[c].withUnsafeBufferPointer { codes in
                        if padding.isBlack { out.update(repeating: codes[0], count: plane) }
                        for y in 0..<h {
                            let from = content.baseAddress! + y * w * 3 + c, row = out + (top + y) * n
                            for x in 0..<w { row[left + x] = codes[Int(from[x * 3])] }
                            if padding.isBlack { continue }
                            for x in 0..<left { row[x] = row[left + columns[x]] }
                            for x in (left + w)..<n { row[x] = row[left + columns[x]] }
                        }
                    }
                    if padding.isBlack { continue }
                    for y in 0..<n where y < top || y >= top + h {
                        (out + y * n).update(from: out + (top + Self.source(y - top, count: h, padding: padding)) * n, count: n)
                    }
                }
            }
        }
        self.init(layout: layout, padding: padding, input: input)
    }

    /// The picture's part of plane `index` of planes laid one after another.
    public static func crop(_ planes: [Float], plane index: Int = 0, planeSide: Int, layout: ModelSquareLayout) -> [Float] {
        guard planeSide == layout.side, let plane = cellCount(planeSide, planeSide), planes.count % plane == 0,
              index >= 0, index < planes.count / plane else { preconditionFailure("crop takes planes at the square's own size") }
        precondition(layout.isInside, "content lies inside its square")
        let w = layout.contentWidth
        return planes.withUnsafeBufferPointer { planes in
            let from = planes.baseAddress! + index * plane + layout.originY * planeSide + layout.originX
            return MaskPlanes.made(w * layout.contentHeight) { out in
                for y in 0..<layout.contentHeight { (out + y * w).update(from: from + y * planeSide, count: w) }
            }
        }
    }

    public static func resample(_ plane: [Float], planeSide: Int, layout: ModelSquareLayout, toWidth width: Int, height: Int) -> [Float] {
        precondition(layout.isInside, "content lies inside its square")
        precondition(cellCount(planeSide, planeSide) == plane.count && cellCount(width, height) != nil, "a plane is planeSide × planeSide")
        let k = Double(layout.side) / Double(planeSide), last = Double(planeSide - 1)
        func reach(_ i: Int, origin: Int, content: Int, count: Int) -> (low: Int, high: Int, weight: Float) {
            let f = min(max((Double(origin) + (Double(i) + 0.5) * Double(content) / Double(count)) / k - 0.5, 0), last)
            let low = Int(f.rounded(.down))
            return (low, min(low + 1, planeSide - 1), Float(f - Double(low)))
        }
        let columns = (0..<width).map { reach($0, origin: layout.originX, content: layout.contentWidth, count: width) }
        // The plane's rows already stretched to `width`, the even one and the odd one of the two a row lies between.
        var stretched = [Float](repeating: 0, count: 2 * width), held = [-1, -1]
        return plane.withUnsafeBufferPointer { plane in
            stretched.withUnsafeMutableBufferPointer { stretched in
                func stretch(_ row: Int) -> UnsafeMutablePointer<Float> {
                    let out = stretched.baseAddress! + (row & 1) * width
                    guard held[row & 1] != row else { return out }
                    held[row & 1] = row
                    let from = plane.baseAddress! + row * planeSide
                    for x in 0..<width {
                        let (low, high, weight) = columns[x]
                        out[x] = from[low] * (1 - weight) + from[high] * weight
                    }
                    return out
                }
                return MaskPlanes.made(width * height) { out in
                    for y in 0..<height {
                        let (low, high, weight) = reach(y, origin: layout.originY, content: layout.contentHeight, count: height)
                        let upper = stretch(low), lower = stretch(high), row = out + y * width
                        for x in 0..<width { row[x] = upper[x] * (1 - weight) + lower[x] * weight }
                    }
                }
            }
        }
    }

    struct Tap { var dst: Int; var src: Int; var alpha: Float }

    /// The fractional-box weights of a resize from `srcSize` to `dstSize` samples, as OpenCV's `computeResizeAreaTab`.
    static func areaTable(srcSize: Int, dstSize: Int) -> [Tap] {
        let scale = Double(srcSize) / Double(dstSize)
        var table: [Tap] = []
        table.reserveCapacity(srcSize * 2)
        for d in 0..<dstSize {
            let f1 = Double(d) * scale, f2 = f1 + scale
            let cell = min(scale, Double(srcSize) - f1)
            var s1 = Int(f1.rounded(.up)), s2 = Int(f2.rounded(.down))
            s2 = min(s2, srcSize - 1)
            s1 = min(s1, s2)
            if Double(s1) - f1 > 1e-3 { table.append(Tap(dst: d, src: s1 - 1, alpha: Float((Double(s1) - f1) / cell))) }
            if s1 < s2 { for s in s1..<s2 { table.append(Tap(dst: d, src: s, alpha: Float(1.0 / cell))) } }
            if f2 - Double(s2) > 1e-3 { table.append(Tap(dst: d, src: s2, alpha: Float(min(min(f2 - Double(s2), 1.0), cell) / cell))) }
        }
        return table
    }

    /// Whether a picture's bytes are all there: the last row may end with its last pixel.
    static func holds(_ byteCount: Int, width: Int, height: Int, bytesPerPixel: Int, bytesPerRow: Int) -> Bool {
        guard bytesPerPixel >= 3, let row = cellCount(width, bytesPerPixel), row <= bytesPerRow, let whole = cellCount(height, bytesPerRow) else { return false }
        return byteCount >= whole - (bytesPerRow - row)
    }

    /// Each source row is shrunk to `dstW` as the row it goes into needs it, so nothing the height of the source is held. The order of the
    /// additions is OpenCV's, across a row and then down it: another order rounds otherwise.
    public static func areaResize(_ src: UnsafeRawBufferPointer, width srcW: Int, height srcH: Int, bytesPerPixel: Int, bytesPerRow: Int,
                                  toWidth dstW: Int, height dstH: Int) -> [UInt8] {
        precondition(holds(src.count, width: srcW, height: srcH, bytesPerPixel: bytesPerPixel, bytesPerRow: bytesPerRow) && cellCount(dstW, dstH, 3) != nil,
                     "a picture is height rows of bytesPerRow")
        let across = areaTable(srcSize: srcW, dstSize: dstW), down = areaTable(srcSize: srcH, dstSize: dstH)
        return MaskPlanes.made(dstH * dstW * 3) { (out: UnsafeMutablePointer<UInt8>) in
            withUnsafeTemporaryAllocation(of: SIMD4<Float>.self, capacity: 2 * dstW) { scratch in
                let shrunk = scratch.baseAddress!, sum = shrunk + dstW
                var held = -1, tap = 0
                for y in 0..<dstH {
                    sum.update(repeating: .zero, count: dstW)
                    while tap < down.count, down[tap].dst == y {
                        let (row, weight) = (down[tap].src, down[tap].alpha)
                        if row != held {
                            shrink(src.baseAddress! + row * bytesPerRow, bytesPerPixel: bytesPerPixel, taps: across, to: shrunk, count: dstW)
                            held = row
                        }
                        for x in 0..<dstW { sum[x] += weight * shrunk[x] }
                        tap += 1
                    }
                    let to = out + y * dstW * 3
                    for x in 0..<dstW {
                        let v = sum[x]
                        for c in 0..<3 { to[x * 3 + c] = MaskPlanes.byte(min(max(v[c].rounded(.toNearestOrEven), 0), 255)) }
                    }
                }
            }
        }
    }

    private static func shrink(_ row: UnsafeRawPointer, bytesPerPixel: Int, taps: [Tap], to out: UnsafeMutablePointer<SIMD4<Float>>, count: Int) {
        let row = row.assumingMemoryBound(to: UInt8.self)
        out.update(repeating: .zero, count: count)
        taps.withUnsafeBufferPointer { taps in
            var i = 0
            while i < taps.count {
                let dst = taps[i].dst
                var sum = SIMD4<Float>.zero
                repeat {
                    let p = row + taps[i].src * bytesPerPixel
                    sum += taps[i].alpha * SIMD4(Float(p[0]), Float(p[1]), Float(p[2]), 0)
                    i += 1
                } while i < taps.count && taps[i].dst == dst
                out[dst] = sum
            }
        }
    }

    public static func areaResize(_ rgb8: [UInt8], width: Int, height: Int, toWidth dstW: Int, height dstH: Int) -> [UInt8] {
        rgb8.withUnsafeBytes { areaResize($0, width: width, height: height, bytesPerPixel: 3, bytesPerRow: width * 3, toWidth: dstW, height: dstH) }
    }
}

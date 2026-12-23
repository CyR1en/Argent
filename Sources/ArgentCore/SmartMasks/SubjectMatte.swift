import Foundation
import simd

public enum SubjectMatte {
    public static let outBand = 16, inBand = 16
    public static let tile = MatteRunner.side, stride = 768, ramp = 128
    public static let blend = 4.0, gain = 1.5
    public static let version = "y2-band16-16-tile1024-768-ramp128-blend4-gain1.5-1"

    public struct Result: Sendable {
        public let alpha: MaskRaster
        public let tiles: Int
        public let unknownShare: Double
    }

    struct Trimap {
        let values: [UInt8]
        let inside: [Bool]
        /// Squared, to the nearest pixel on the contour's other side: exact in the band, and past it only larger than the band's.
        let distances: [UInt16]
    }

    public static func alpha(seed: MaskRaster, picturePixels bytes: UnsafeRawBufferPointer, width: Int, height: Int, rowBytes: Int, bytesPerPixel: Int,
                             run: ([Float16]) async throws -> [Float]) async throws -> Result {
        let inside = bilinearThreshold(seed, toWidth: width, height: height)
        let trimap = makeTrimap(inside: inside, width: width, height: height)
        let unknown = trimap.values.withUnsafeBufferPointer { values in
            var unknown: UInt32 = 0
            for i in 0..<values.count { unknown &+= values[i] == 128 ? 1 : 0 }
            return Int(unknown)
        }
        let (accumulated, tiles) = try await tileLoop(trimap: trimap.values, picturePixels: bytes, width: width, height: height, rowBytes: rowBytes, bytesPerPixel: bytesPerPixel, run: run)
        let plane = composite(alpha: accumulated, trimap: trimap, width: width, height: height)
        return Result(alpha: try MaskRaster(width: width, height: height, plane: plane), tiles: tiles, unknownShare: Double(unknown) / Double(width * height))
    }

    /// `Image.resize((toW, toH), Image.BILINEAR) >= 128`: Pillow's fixed-point resampling, which the frozen script's trimap reads.
    static func bilinearThreshold(_ seed: MaskRaster, toWidth: Int, height toHeight: Int) -> [Bool] {
        let resized = pilBilinear(seed.plane, width: seed.width, height: seed.height, toWidth: toWidth, toHeight: toHeight)
        return resized.withUnsafeBufferPointer { resized in
            MaskPlanes.made(resized.count) { inside in for i in 0..<resized.count { inside[i] = resized[i] >= SmartSeed.selectedLevel } }
        }
    }

    /// Pillow's `ImagingResample` for an 8-bit single-channel image with a bilinear filter: the horizontal pass to 8 bits, then the vertical pass.
    static func pilBilinear(_ plane: [UInt8], width w: Int, height h: Int, toWidth W: Int, toHeight H: Int) -> [UInt8] {
        if w == W && h == H { return plane }
        precondition(plane.count == w * h, "a plane is width times height")
        let across = coefficients(inSize: w, outSize: W), down = coefficients(inSize: h, outSize: H)
        let half = Int32(1) << (preciseBits - 1)
        // The weights of a sample add to 2²², give or take their rounding, so a sum of bytes times them stays within 32 bits.
        let narrowed: [UInt8] = plane.withUnsafeBufferPointer { plane in
            across.weights.withUnsafeBufferPointer { weights in
                MaskPlanes.made(W * h) { out in
                    for y in 0..<h {
                        let row = plane.baseAddress! + y * w, to = out + y * W
                        for x in 0..<W {
                            let (first, count, offset) = across.bounds[x]
                            var sum = half
                            for k in 0..<count { sum &+= Int32(row[first + k]) &* weights[offset + k] }
                            to[x] = clip8(sum)
                        }
                    }
                }
            }
        }
        return narrowed.withUnsafeBufferPointer { narrowed in
            withUnsafeTemporaryAllocation(of: Int32.self, capacity: W) { sums in
                let sums = sums.baseAddress!
                return MaskPlanes.made(W * H) { out in
                    for y in 0..<H {
                        let (first, count, offset) = down.bounds[y]
                        sums.update(repeating: half, count: W)
                        for k in 0..<count {
                            let row = narrowed.baseAddress! + (first + k) * W, weight = down.weights[offset + k]
                            for x in 0..<W { sums[x] &+= Int32(row[x]) &* weight }
                        }
                        let to = out + y * W
                        for x in 0..<W { to[x] = clip8(sums[x]) }
                    }
                }
            }
        }
    }

    private static let preciseBits = 22

    @inline(__always) private static func clip8(_ value: Int32) -> UInt8 { UInt8(truncatingIfNeeded: min(max(value >> Int32(preciseBits), 0), 255)) }

    /// `precompute_coeffs` and `normalize_coeffs_8bpc` for a bilinear filter, support 1.
    private static func coefficients(inSize: Int, outSize: Int) -> SpanTable {
        let scale = Double(inSize) / Double(outSize)
        let filterScale = max(scale, 1.0)
        let support = 1.0 * filterScale
        var bounds = [(Int, Int, Int)](repeating: (0, 0, 0), count: outSize)
        var weights: [Int32] = []
        weights.reserveCapacity(outSize * (Int(support.rounded(.up)) * 2 + 1))
        var line = [Double]()
        for xx in 0..<outSize {
            let center = (Double(xx) + 0.5) * scale
            var xmin = Int(center - support + 0.5)
            if xmin < 0 { xmin = 0 }
            var xmax = Int(center + support + 0.5)
            if xmax > inSize { xmax = inSize }
            xmax -= xmin
            line.removeAll(keepingCapacity: true)
            var sum = 0.0
            for x in 0..<xmax {
                var f = (Double(x + xmin) - center + 0.5) * (1.0 / filterScale)
                if f < 0 { f = -f }
                let weight = f < 1 ? 1 - f : 0
                line.append(weight)
                sum += weight
            }
            let offset = weights.count
            for x in 0..<xmax {
                let k = sum != 0 ? line[x] / sum : line[x]
                let scaled = k * Double(1 << preciseBits)
                weights.append(Int32(scaled < 0 ? Int(-0.5 + scaled) : Int(0.5 + scaled)))
            }
            bounds[xx] = (xmin, xmax, offset)
        }
        return SpanTable(bounds: bounds, weights: weights)
    }

    private struct SpanTable {
        let bounds: [(Int, Int, Int)]
        let weights: [Int32]
    }

    static func makeTrimap(inside: [Bool], width w: Int, height h: Int) -> Trimap {
        let distances = squaredDistances(across: inside, width: w, height: h, reach: max(outBand, inBand))
        let limitOut = UInt16(outBand * outBand), limitIn = UInt16(inBand * inBand)
        let values: [UInt8] = inside.withUnsafeBufferPointer { inside in
            distances.withUnsafeBufferPointer { distances in
                MaskPlanes.made(w * h) { values in
                    for i in 0..<(w * h) {
                        let known: UInt8 = inside[i] ? 255 : 0, limit = inside[i] ? limitIn : limitOut
                        values[i] = distances[i] <= limit ? 128 : known
                    }
                }
            }
        }
        return Trimap(values: values, inside: inside, distances: distances)
    }

    /// The squared distance from each pixel to the nearest that is on the other side of the contour, exact to `reach` pixels; further off
    /// it is only more than `reach` squared. First the steps up or down a column, then the least of those over `reach` columns each side.
    static func squaredDistances(across inside: [Bool], width w: Int, height h: Int, reach r: Int) -> [UInt16] {
        precondition(inside.count == w * h && w > 0 && h > 0 && (1...100).contains(r), "a mask is width times height, and the reach fits its sums")
        let far = UInt8(r + 1), block = 64, lanes = 8
        precondition(block >= r && block % lanes == 0)
        let steps: [UInt8] = inside.withUnsafeBytes { inside in
            let inside = inside.bindMemory(to: UInt8.self).baseAddress!
            return MaskPlanes.made(w * h) { steps in
                steps.update(repeating: far, count: w)
                for y in 1..<max(h, 1) {
                    let here = inside + y * w, to = steps + y * w
                    for x in 0..<w { to[x] = here[x] == here[x - w] ? min(to[x - w] &+ 1, far) : 1 }
                }
                for y in Swift.stride(from: h - 2, through: 0, by: -1) {
                    let here = inside + y * w, to = steps + y * w
                    for x in 0..<w { to[x] = min(to[x], here[x] == here[x + w] ? to[x + w] &+ 1 : 1) }
                }
            }
        }
        let beyond = UInt16(far) * UInt16(far), blocks = (w + block - 1) / block, width = blocks * block
        // One row's squared steps to a pixel outside and to one inside, in margins no distance is found in.
        let margin = r + lanes
        return inside.withUnsafeBytes { inside in
            let inside = inside.bindMemory(to: UInt8.self)
            return steps.withUnsafeBufferPointer { steps in
                withUnsafeTemporaryAllocation(of: UInt16.self, capacity: 2 * width + 4 * margin) { scratch in
                    withUnsafeTemporaryAllocation(of: Bool.self, capacity: blocks + 2) { active in
                        scratch.update(repeating: beyond)
                        let toOutside = scratch.baseAddress! + margin, toInside = toOutside + width + 2 * margin
                        return MaskPlanes.made(w * h) { out in
                            for y in 0..<h {
                                let side = inside.baseAddress! + y * w, step = steps.baseAddress! + y * w, to = out + y * w
                                active.update(repeating: false)
                                for b in 0..<blocks {
                                    let start = b * block, end = min(start + block, w), before = side[max(start - 1, 0)]
                                    var nearest = far, crossed: UInt8 = 0
                                    for x in start..<end { nearest = min(nearest, step[x]); crossed |= side[x] ^ before }
                                    active[b + 1] = nearest < far || crossed != 0
                                }
                                guard active.contains(true) else { to.update(repeating: beyond, count: w); continue }
                                for x in 0..<w {
                                    let squared = UInt16(step[x]) &* UInt16(step[x])
                                    toOutside[x] = side[x] != 0 ? squared : 0
                                    toInside[x] = side[x] != 0 ? 0 : squared
                                }
                                for b in 0..<blocks {
                                    let start = b * block, end = min(start + block, w)
                                    guard active[b] || active[b + 1] || active[b + 2] else {
                                        (to + start).update(repeating: beyond, count: end - start)
                                        continue
                                    }
                                    for x in Swift.stride(from: start, to: end, by: lanes) {
                                        let a = least(toOutside + x, reach: r), z = least(toInside + x, reach: r)
                                        for i in 0..<min(lanes, end - x) { to[x + i] = side[x + i] != 0 ? a[i] : z[i] }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    @inline(__always) private static func least(_ row: UnsafePointer<UInt16>, reach r: Int) -> SIMD8<UInt16> {
        let row = UnsafeRawPointer(row)
        var best = row.loadUnaligned(as: SIMD8<UInt16>.self)
        for d in 1...r {
            let left = row.loadUnaligned(fromByteOffset: -2 * d, as: SIMD8<UInt16>.self), right = row.loadUnaligned(fromByteOffset: 2 * d, as: SIMD8<UInt16>.self)
            best = simd_min(best, simd_min(left, right) &+ UInt16(d * d))
        }
        return best
    }

    static func axis(_ n: Int) -> [Int] {
        if n <= tile { return [0] }
        var positions = Array(Swift.stride(from: 0, to: n - tile, by: stride))
        positions.append(n - tile)
        return positions
    }

    /// The blending window's one-dimensional ramp, float32 as numpy's `linspace` makes it: `np.linspace(0, 1, r + 2, dtype=float32)[1:-1]` at each end.
    static func rampWindow(count n: Int, ramp r: Int) -> [Float] {
        var a = [Float](repeating: 1, count: n)
        for i in 1...r {
            let e = Float(Double(i) * (1.0 / Double(r + 1)))
            a[i - 1] = e
            a[n - i] = e
        }
        return a
    }

    static func tileLoop(trimap: [UInt8], picturePixels bytes: UnsafeRawBufferPointer, width w: Int, height h: Int, rowBytes: Int, bytesPerPixel: Int,
                         run: ([Float16]) async throws -> [Float]) async throws -> (alpha: [Float], tiles: Int) {
        precondition(w > 0 && h > 0 && trimap.count == w * h, "a trimap is the picture's size")
        precondition(bytesPerPixel >= 3 && rowBytes >= w * bytesPerPixel && bytes.count >= (h - 1) * rowBytes + w * bytesPerPixel,
                     "a picture is height rows of rowBytes")
        var acc = [Float](repeating: 0, count: w * h), weight = [Float](repeating: 0, count: w * h)
        let window1 = rampWindow(count: tile, ramp: ramp)
        let codes: [Float16] = (0...255).map { Float16((Float($0) / 255 - 0.5) / 0.5) }
        let triCodes: [Float16] = (0...255).map { Float16(Float($0) / 255) }
        var tiles = 0
        let plane = tile * tile
        for y0 in axis(h) {
            for x0 in axis(w) {
                let ph = min(tile, h - y0), pw = min(tile, w - x0)
                let any = trimap.withUnsafeBytes { trimap in (0..<ph).contains { memchr(trimap.baseAddress! + (y0 + $0) * w + x0, 128, pw) != nil } }
                if !any { continue }
                let input = MaskPlanes.made(4 * plane) { (dst: UnsafeMutablePointer<Float16>) in
                    trimap.withUnsafeBufferPointer { trimap in
                        for c in 0..<4 {
                            let out = dst + c * plane
                            for y in 0..<ph {
                                let row = out + y * tile
                                if c < 3 {
                                    let from = bytes.baseAddress!.assumingMemoryBound(to: UInt8.self) + (y0 + y) * rowBytes + x0 * bytesPerPixel + c
                                    codes.withUnsafeBufferPointer { codes in for x in 0..<pw { row[x] = codes[Int(from[x * bytesPerPixel])] } }
                                } else {
                                    let from = trimap.baseAddress! + (y0 + y) * w + x0
                                    triCodes.withUnsafeBufferPointer { codes in for x in 0..<pw { row[x] = codes[Int(from[x])] } }
                                }
                                for x in pw..<tile { row[x] = row[reflect(x, count: pw)] }
                            }
                            for y in ph..<tile { (out + y * tile).update(from: out + reflect(y, count: ph) * tile, count: tile) }
                        }
                    }
                }
                let alpha = try await run(input)
                precondition(alpha.count == plane, "a tile's alpha is a tile")
                acc.withUnsafeMutableBufferPointer { acc in
                    weight.withUnsafeMutableBufferPointer { weight in
                        alpha.withUnsafeBufferPointer { alpha in
                            window1.withUnsafeBufferPointer { window in
                                for y in 0..<ph {
                                    let sum = acc.baseAddress! + (y0 + y) * w + x0, total = weight.baseAddress! + (y0 + y) * w + x0
                                    let from = alpha.baseAddress! + y * tile, down = window[y]
                                    for x in 0..<pw {
                                        let g = down * window[x]
                                        sum[x] += from[x] * g
                                        total[x] += g
                                    }
                                }
                            }
                        }
                    }
                }
                tiles += 1
            }
        }
        let epsilon = Float(1e-6)
        acc.withUnsafeMutableBufferPointer { acc in
            weight.withUnsafeBufferPointer { weight in
                for i in 0..<(w * h) { acc[i] = weight[i] > 0 ? acc[i] / max(weight[i], epsilon) : 0 }
            }
        }
        return (acc, tiles)
    }

    /// numpy's `pad(mode='reflect')` on the far side only: position `i` past a tile `count` long folds back about its last line (a tile near the frame's edge is padded only if
    /// the frame is shorter than a tile).
    private static func reflect(_ i: Int, count n: Int) -> Int {
        guard i >= n else { return i }
        guard n > 1 else { return 0 }
        let period = 2 * (n - 1), r = (i - (n - 1)) % period
        return r <= n - 1 ? n - 1 - r : r - (n - 1)
    }

    static func composite(alpha: [Float], trimap t: Trimap, width w: Int, height h: Int) -> [UInt8] {
        func fade(_ band: Int) -> [Double] { (0...(band * band)).map { min(max((Double(band) - Double($0).squareRoot()) / blend + 1e-6, 0), 1) } }
        let fadeIn = fade(inBand), fadeOut = fade(outBand)
        // A known pixel is 0 or 255 in the trimap and in the result alike, the contrast being more than 1.
        var out = t.values
        out.withUnsafeMutableBufferPointer { out in
            var i = 0
            while i < out.count, let next = memchr(out.baseAddress! + i, 128, out.count - i) {
                i = out.baseAddress!.distance(to: next.assumingMemoryBound(to: UInt8.self))
                while i < out.count, t.values[i] == 128 {
                    let inside = t.inside[i], known: Double = inside ? 1 : 0
                    let ws = (inside ? fadeIn : fadeOut)[Int(t.distances[i])]
                    let a = Double(min(max(alpha[i], 0), 1))
                    let value = ws * a + (1 - ws) * known
                    let result = min(max(gain * (value - 0.5) + 0.5, 0), 1)
                    out[i] = UInt8((result * 255 + 0.5).rounded(.towardZero))
                    i += 1
                }
            }
        }
        return out
    }
}

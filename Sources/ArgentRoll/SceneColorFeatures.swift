import Accelerate
import ArgentCore
import Foundation
import simd

struct SceneColorRaster: Sendable {
    let width: Int
    let height: Int
    let pixels: [Float16]
    let light: [Float]

    init(width: Int, height: Int, pixels: [Float16]) {
        self.width = width
        self.height = height
        self.pixels = pixels
        light = stride(from: 0, to: pixels.count, by: 4).map { index in
            let rgb = SIMD3(Float(pixels[index]), Float(pixels[index + 1]), Float(pixels[index + 2]))
            return log2(max(0.002, simd_dot(rgb, Rec2020.luma)))
        }
    }

    func luminance(at point: SIMD2<Float>) -> Float {
        let x = Int(point.x), y = Int(point.y), i = y * width + x
        let u = point.x - Float(x), v = point.y - Float(y)
        return (light[i] * (1 - u) + light[i + 1] * u) * (1 - v)
             + (light[i + width] * (1 - u) + light[i + width + 1] * u) * v
    }

    func rgb(at point: SIMD2<Float>) -> SIMD3<Float> {
        let x = Int(point.x), y = Int(point.y), i = (y * width + x) * 4
        let u = point.x - Float(x), v = point.y - Float(y)
        let a = SIMD3(Float(pixels[i]), Float(pixels[i + 1]), Float(pixels[i + 2]))
        let b = SIMD3(Float(pixels[i + 4]), Float(pixels[i + 5]), Float(pixels[i + 6]))
        let j = i + width * 4
        let c = SIMD3(Float(pixels[j]), Float(pixels[j + 1]), Float(pixels[j + 2]))
        let d = SIMD3(Float(pixels[j + 4]), Float(pixels[j + 5]), Float(pixels[j + 6]))
        return (a * (1 - u) + b * u) * (1 - v) + (c * (1 - u) + d * u) * v
    }

    func contains(_ point: SIMD2<Float>, margin: Float) -> Bool {
        point.min() >= margin
            && point.x < Float(width - 1) - margin && point.y < Float(height - 1) - margin
    }
}

struct SceneColorFeatures: Sendable {
    struct Point: Sendable {
        let position: SIMD2<Float>
    }

    struct Match {
        let a: Point
        let b: Point
    }

    private static let bins = 128
    private var points: [Point] = []
    private var oriented: [Float] = []
    private var upright: [Float] = []

    init(_ raster: SceneColorRaster, stopped: () -> Bool) {
        self.init(level: Level(width: raster.width, height: raster.height, light: raster.light),
                  minimumSide: 60, limits: [540, 540, 380, 380, 380], stopped: stopped)
    }

    init(sequence raster: SequenceRaster, parallel: Bool = true) {
        if parallel {
            self.init(levels: Level(width: raster.width, height: raster.height, light: raster.light),
                      minimumSide: 38, limits: [128, 64, 40, 24], shrink: 0.63, gridLimit: 4)
        } else {
            self.init(level: Level(width: raster.width, height: raster.height, light: raster.light),
                      minimumSide: 38, limits: [128, 64, 40, 24], shrink: 0.63, gridLimit: 4, stopped: { false })
        }
    }

    var descriptorBytes: Int { (oriented.capacity + upright.capacity) * MemoryLayout<Float>.stride }

    private init(level base: Level, minimumSide: Int, limits: [Int], shrink: Float = 0.8, gridLimit: Int = 15, stopped: () -> Bool) {
        var level = base
        let totalLimit = limits.reduce(0, +)
        points.reserveCapacity(totalLimit)
        oriented.reserveCapacity(totalLimit * Self.bins)
        upright.reserveCapacity(totalLimit * Self.bins)
        var rotated = [Float](repeating: 0, count: Self.bins), fixed = rotated
        for (index, limit) in limits.enumerated() {
            if stopped() { return }
            if index > 0 { level = level.smaller(by: shrink) }
            guard min(level.width, level.height) >= minimumSide else { break }
            let pixelScale = SIMD2(Float(base.width) / Float(level.width), Float(base.height) / Float(level.height))
            let gradients = level.gradients()
            let corners = level.corners(gradients, limit: limit, gridLimit: gridLimit)
            guard !corners.isEmpty else { continue }
            let polar = Polar(gradients)
            for corner in corners {
                if stopped() { return }
                guard let angle = level.orientation(corner, polar: polar),
                      level.descriptor(corner, polar: polar, angle: angle, into: &rotated),
                      level.descriptor(corner, polar: polar, angle: 0, into: &fixed) else { continue }
                points.append(Point(position: (SIMD2(Float(corner % level.width), Float(corner / level.width))
                    + SIMD2(repeating: 0.5)) * pixelScale - SIMD2(repeating: 0.5)))
                oriented.append(contentsOf: rotated)
                upright.append(contentsOf: fixed)
            }
        }
    }

    private init(levels base: Level, minimumSide: Int, limits: [Int], shrink: Float, gridLimit: Int) {
        var built: [(level: Level, limit: Int)] = []
        var level = base
        for (index, limit) in limits.enumerated() {
            if index > 0 { level = level.smaller(by: shrink) }
            guard min(level.width, level.height) >= minimumSide else { break }
            built.append((level, limit))
        }
        let levels = built
        let gradients = levels.map { $0.level.gradients() }
        var corners = [[Int]](repeating: [], count: levels.count)
        var polars = [Polar?](repeating: nil, count: levels.count)
        corners.withUnsafeMutableBufferPointer { cornersOut in
            polars.withUnsafeMutableBufferPointer { polarsOut in
                let cornersOut = Shared(base: cornersOut.baseAddress!), polarsOut = Shared(base: polarsOut.baseAddress!)
                DispatchQueue.concurrentPerform(iterations: 2 * levels.count) { job in
                    let k = job / 2
                    if job % 2 == 0 {
                        cornersOut.base[k] = levels[k].level.corners(gradients[k], limit: levels[k].limit, gridLimit: gridLimit)
                    } else {
                        polarsOut.base[k] = Polar(gradients[k])
                    }
                }
            }
        }
        let items = corners.indices.flatMap { k in corners[k].map { (level: k, corner: $0) } }
        let polarsBuilt = polars
        let bins = Self.bins, chunk = 4
        var described = [Float](repeating: 0, count: items.count * 2 * bins)
        var kept = [Bool](repeating: false, count: items.count)
        described.withUnsafeMutableBufferPointer { describedOut in
            kept.withUnsafeMutableBufferPointer { keptOut in
                let describedOut = Shared(base: describedOut.baseAddress!), keptOut = Shared(base: keptOut.baseAddress!)
                DispatchQueue.concurrentPerform(iterations: (items.count + chunk - 1) / chunk) { c in
                    var rotated = [Float](repeating: 0, count: bins), fixed = rotated
                    for item in (c * chunk)..<min(items.count, (c + 1) * chunk) {
                        let level = levels[items[item].level].level, corner = items[item].corner
                        guard let polar = polarsBuilt[items[item].level],
                              let angle = level.orientation(corner, polar: polar),
                              level.descriptor(corner, polar: polar, angle: angle, into: &rotated),
                              level.descriptor(corner, polar: polar, angle: 0, into: &fixed) else { continue }
                        let slot = describedOut.base + item * 2 * bins
                        rotated.withUnsafeBufferPointer { slot.update(from: $0.baseAddress!, count: bins) }
                        fixed.withUnsafeBufferPointer { (slot + bins).update(from: $0.baseAddress!, count: bins) }
                        keptOut.base[item] = true
                    }
                }
            }
        }
        points.reserveCapacity(items.count)
        oriented.reserveCapacity(items.count * bins)
        upright.reserveCapacity(items.count * bins)
        for (item, entry) in items.enumerated() where kept[item] {
            let level = levels[entry.level].level, corner = entry.corner
            let pixelScale = SIMD2(Float(base.width) / Float(level.width), Float(base.height) / Float(level.height))
            points.append(Point(position: (SIMD2(Float(corner % level.width), Float(corner / level.width))
                + SIMD2(repeating: 0.5)) * pixelScale - SIMD2(repeating: 0.5)))
            let offset = item * 2 * bins
            oriented.append(contentsOf: described[offset..<(offset + bins)])
            upright.append(contentsOf: described[(offset + bins)..<(offset + 2 * bins)])
        }
    }

    private struct Shared<Element>: @unchecked Sendable {
        let base: UnsafeMutablePointer<Element>
    }

    func matches(_ other: Self, ratio: Float = 0.78) -> [Match] {
        guard points.count >= 2, other.points.count >= 2 else { return [] }
        let matchesByAppearance = mutualMatches(other, ratio: ratio).sorted {
                $0.distance == $1.distance ? ($0.a, $0.b) < ($1.a, $1.b) : $0.distance < $1.distance
            }
        var matches: [Match] = []
        for match in matchesByAppearance {
            let a = points[match.a], b = other.points[match.b]
            if matches.contains(where: { simd_distance_squared($0.a.position, a.position) < 16
                                       || simd_distance_squared($0.b.position, b.position) < 16 }) { continue }
            matches.append(Match(a: a, b: b))
            if matches.count == 360 { break }
        }
        return matches
    }

    private func mutualMatches(_ other: Self, ratio: Float) -> [(a: Int, b: Int, distance: Float)] {
        let m = points.count, n = other.points.count
        let sets = [(oriented, other.oriented), (upright, other.upright)]
        let points = points, targets = other.points
        var scores = [[Float]](repeating: [], count: 2)
        var nearest = [[Nearest]](repeating: [], count: 4)
        if m * n >= 4096 {
            scores.withUnsafeMutableBufferPointer { scores in
                let output = Shared(base: scores.baseAddress!)
                DispatchQueue.concurrentPerform(iterations: 2) { set in
                    output.base[set] = Self.scores(sets[set].0, against: sets[set].1, m: m, n: n)
                }
            }
            let made = scores
            nearest.withUnsafeMutableBufferPointer { nearest in
                let output = Shared(base: nearest.baseAddress!)
                DispatchQueue.concurrentPerform(iterations: 4) { job in
                    output.base[job] = Self.nearest(job, scores: made[job / 2], m: m, n: n, points: points, targets: targets)
                }
            }
        } else {
            for set in 0..<2 { scores[set] = Self.scores(sets[set].0, against: sets[set].1, m: m, n: n) }
            for job in 0..<4 { nearest[job] = Self.nearest(job, scores: scores[job / 2], m: m, n: n, points: points, targets: targets) }
        }
        return (0..<2).flatMap { set in
            let forward = nearest[2 * set], backward = nearest[2 * set + 1]
            return forward.indices.compactMap { i -> (a: Int, b: Int, distance: Float)? in
                let best = forward[i]
                guard best.distinct(ratio), backward[best.index].distinct(ratio), backward[best.index].index == i else { return nil }
                return (i, best.index, best.distance)
            }
        }
    }

    private static func nearest(_ job: Int, scores: [Float], m: Int, n: Int, points: [Point], targets: [Point])
        -> [Nearest] {
        job % 2 == 0 ? forwardNearest(scores, m: m, n: n, targets: targets)
            : backwardNearest(scores, m: m, n: n, points: points)
    }

    private static func scores(_ descriptors: [Float], against targets: [Float], m: Int, n: Int) -> [Float] {
        let k = Self.bins
        var scores = [Float](repeating: 0, count: m * n)
        var transposed = [Float](repeating: 0, count: n * k)
        vDSP_mtrans(targets, 1, &transposed, 1, vDSP_Length(k), vDSP_Length(n))
        vDSP_mmul(descriptors, 1, transposed, 1, &scores, 1, vDSP_Length(m), vDSP_Length(n), vDSP_Length(k))
        return scores
    }

    @inline(__always)
    private static func distances(_ scores: UnsafePointer<Float>) -> SIMD8<Float> {
        let raw = 1 - UnsafeRawPointer(scores).loadUnaligned(as: SIMD8<Float>.self)
        return SIMD8<Float>.zero.replacing(with: raw, where: raw .>= 0)
    }

    @inline(__always)
    private static func bits(_ mask: SIMDMask<SIMD8<Int32>>) -> Int32 {
        SIMD8<Int32>.zero.replacing(with: SIMD8<Int32>(1, 2, 4, 8, 16, 32, 64, 128), where: mask).wrappedSum()
    }

    private static func forwardNearest(_ scores: [Float], m: Int, n: Int, targets: [Point]) -> [Nearest] {
        [Nearest](unsafeUninitializedCapacity: m) { forward, initialized in
            scores.withUnsafeBufferPointer { scores in
                targets.withUnsafeBufferPointer { targets in
                    for i in 0..<m {
                        var nearest = Nearest()
                        let row = scores.baseAddress! + i * n
                        var j = 0
                        while j + 8 <= n {
                            let distance = distances(row + j)
                            var ahead = bits(distance .< nearest.second)
                            while ahead != 0 {
                                let lane = Int(ahead.trailingZeroBitCount)
                                ahead &= ahead &- 1
                                nearest.offer(j + lane, distance[lane], points: targets)
                            }
                            j += 8
                        }
                        while j < n {
                            nearest.offer(j, max(0, 1 - row[j]), points: targets)
                            j += 1
                        }
                        (forward.baseAddress! + i).initialize(to: nearest)
                    }
                }
            }
            initialized = m
        }
    }

    private static func backwardNearest(_ scores: [Float], m: Int, n: Int, points: [Point]) -> [Nearest] {
        var backward = [Nearest](repeating: Nearest(), count: n)
        var seconds = [Float](repeating: .infinity, count: n)
        scores.withUnsafeBufferPointer { scores in
            points.withUnsafeBufferPointer { points in
                backward.withUnsafeMutableBufferPointer { backward in
                    seconds.withUnsafeMutableBufferPointer { seconds in
                        let seconds = seconds.baseAddress!
                        for i in 0..<m {
                            let row = scores.baseAddress! + i * n
                            var j = 0
                            while j + 8 <= n {
                                let distance = distances(row + j)
                                var behind = bits(distance .< UnsafeRawPointer(seconds + j).loadUnaligned(as: SIMD8<Float>.self))
                                while behind != 0 {
                                    let lane = Int(behind.trailingZeroBitCount)
                                    behind &= behind &- 1
                                    backward[j + lane].offer(i, distance[lane], points: points)
                                    seconds[j + lane] = backward[j + lane].second
                                }
                                j += 8
                            }
                            while j < n {
                                backward[j].offer(i, max(0, 1 - row[j]), points: points)
                                seconds[j] = backward[j].second
                                j += 1
                            }
                        }
                    }
                }
            }
        }
        return backward
    }

    private struct Nearest {
        var index = 0
        var distance = Float.infinity
        var second = Float.infinity

        func distinct(_ ratio: Float) -> Bool { distance < ratio * ratio * second && second < .infinity }

        @inline(__always)
        mutating func offer(_ next: Int, _ value: Float, points: UnsafeBufferPointer<Point>) {
            guard value < second else { return }
            let separate = simd_distance_squared(points[index].position, points[next].position) > 25
            if value < distance {
                if separate { second = distance }
                distance = value
                index = next
            } else if separate, value < second {
                second = value
            }
        }
    }

    private struct Gradients {
        let gx: [Float]
        let gy: [Float]
    }

    private struct Polar {
        let angleBin8: [Float]
        let length: [Float]
        let orientBin: [UInt8]

        init(_ gradients: Gradients) {
            let n = gradients.gx.count
            var angle = [Float](unsafeUninitializedCapacity: n) { _, c in c = n }
            var length = [Float](unsafeUninitializedCapacity: n) { _, c in c = n }
            var orientBin = [UInt8](unsafeUninitializedCapacity: n) { _, c in c = n }
            var count = Int32(n)
            gradients.gx.withUnsafeBufferPointer { gx in
                gradients.gy.withUnsafeBufferPointer { gy in
                    angle.withUnsafeMutableBufferPointer { ang in
                        length.withUnsafeMutableBufferPointer { len in
                            orientBin.withUnsafeMutableBufferPointer { oBuf in
                                let aPtr = ang.baseAddress!
                                let oPtr = oBuf.baseAddress!
                                vvatan2f(aPtr, gy.baseAddress!, gx.baseAddress!, &count)
                                vDSP_vdist(gx.baseAddress!, 1, gy.baseAddress!, 1, len.baseAddress!, 1, vDSP_Length(n))
                                let twoPi = 2 * Float.pi
                                let invBinSize = 36 / (2 * Float.pi)
                                let scaleBin: Float = 4 / Float.pi
                                let vTwoPi = SIMD4<Float>(repeating: twoPi)
                                let vInvBin = SIMD4<Float>(repeating: invBinSize)
                                let vScale8 = SIMD4<Float>(repeating: scaleBin)
                                let vZero = SIMD4<Float>.zero
                                let vEight = SIMD4<Float>(repeating: 8)
                                var i = 0
                                while i + 4 <= n {
                                    let a = UnsafeRawPointer(aPtr + i).loadUnaligned(as: SIMD4<Float>.self)
                                    let bF = (a + vTwoPi) * vInvBin
                                    let b0 = Int(bF[0]); oPtr[i] = UInt8(b0 >= 36 ? (b0 < 72 ? b0 &- 36 : b0 % 36) : b0)
                                    let b1 = Int(bF[1]); oPtr[i &+ 1] = UInt8(b1 >= 36 ? (b1 < 72 ? b1 &- 36 : b1 % 36) : b1)
                                    let b2 = Int(bF[2]); oPtr[i &+ 2] = UInt8(b2 >= 36 ? (b2 < 72 ? b2 &- 36 : b2 % 36) : b2)
                                    let b3 = Int(bF[3]); oPtr[i &+ 3] = UInt8(b3 >= 36 ? (b3 < 72 ? b3 &- 36 : b3 % 36) : b3)
                                    var o8 = a * vScale8
                                    o8 = o8.replacing(with: o8 + vEight, where: o8 .< vZero)
                                    o8 = o8.replacing(with: o8 - vEight, where: o8 .>= vEight)
                                    UnsafeMutableRawPointer(aPtr + i).storeBytes(of: o8, as: SIMD4<Float>.self)
                                    i &+= 4
                                }
                                while i < n {
                                    let a = aPtr[i]
                                    var b = Int((a + twoPi) * invBinSize)
                                    if b >= 36 { b &-= 36; if b >= 36 { b %= 36 } }
                                    oPtr[i] = UInt8(b)
                                    var o8 = a * scaleBin
                                    if o8 < 0 { o8 += 8 }
                                    if o8 >= 8 { o8 -= 8 }
                                    aPtr[i] = o8
                                    i &+= 1
                                }
                            }
                        }
                    }
                }
            }
            self.angleBin8 = angle
            self.length = length
            self.orientBin = orientBin
        }
    }

    private static let orientationWeights: [Float] = (-8...8).flatMap { y in (-8...8).map { x in exp(-Float(x * x + y * y) / 32) } }

    private struct SeparableTap {
        let coord: Int
        let fcoord: Float
        let base0: Int
        let weight0: Float
        let base1: Int
        let weight1: Float
        let hasSecond: Bool
    }

    private static let descriptorXTaps: [SeparableTap] = (-10...10).map { x in
        let u = Float(x)
        let gx = exp(-Float(x * x) / 128)
        let cellX = u / 4.5 + 1.5
        let x0 = Int(floor(cellX))
        var entries: [(Int, Float)] = []
        for cx in x0...(x0 + 1) where (0..<4).contains(cx) {
            entries.append((cx * 8, gx * (1 - abs(Float(cx) - cellX))))
        }
        return SeparableTap(
            coord: x, fcoord: u,
            base0: entries[0].0, weight0: entries[0].1,
            base1: entries.count > 1 ? entries[1].0 : 0,
            weight1: entries.count > 1 ? entries[1].1 : 0,
            hasSecond: entries.count > 1
        )
    }

    private static let descriptorYTaps: [SeparableTap] = (-10...10).map { y in
        let v = Float(y)
        let gy = exp(-Float(y * y) / 128)
        let cellY = v / 4.5 + 1.5
        let y0 = Int(floor(cellY))
        var entries: [(Int, Float)] = []
        for cy in y0...(y0 + 1) where (0..<4).contains(cy) {
            entries.append((cy * 32, gy * (1 - abs(Float(cy) - cellY))))
        }
        return SeparableTap(
            coord: y, fcoord: v,
            base0: entries[0].0, weight0: entries[0].1,
            base1: entries.count > 1 ? entries[1].0 : 0,
            weight1: entries.count > 1 ? entries[1].1 : 0,
            hasSecond: entries.count > 1
        )
    }

    private struct Level {
        let width: Int
        let height: Int
        let light: [Float]

        func smaller(by factor: Float) -> Self {
            let nw = Int(Float(width) * factor), nh = Int(Float(height) * factor)
            let w = width, h = height, n = w * h
            let output = [Float](unsafeUninitializedCapacity: nw * nh) { target, initCount in
                light.withUnsafeBufferPointer { source in
                    withUnsafeTemporaryAllocation(of: Float.self, capacity: n + w * 3) { scratch in
                        let src = source.baseAddress!
                        let smooth = scratch.baseAddress!
                        let hRow0 = smooth + n
                        let hRow1 = hRow0 + w
                        let hRow2 = hRow1 + w
                        @inline(__always) func horiz(_ y: Int, _ dst: UnsafeMutablePointer<Float>) {
                            let row = src + y &* w
                            dst[0] = (3 * row[0] + row[1]) * 0.25
                            var x = 1
                            let simdEnd = w - 4
                            while x < simdEnd {
                                let l = UnsafeRawPointer(row + x - 1).loadUnaligned(as: SIMD4<Float>.self)
                                let m = UnsafeRawPointer(row + x).loadUnaligned(as: SIMD4<Float>.self)
                                let r = UnsafeRawPointer(row + x + 1).loadUnaligned(as: SIMD4<Float>.self)
                                UnsafeMutableRawPointer(dst + x).storeBytes(of: (l + 2 * m + r) * 0.25, as: SIMD4<Float>.self)
                                x &+= 4
                            }
                            while x < w - 1 {
                                dst[x] = (row[x &- 1] + 2 * row[x] + row[x &+ 1]) * 0.25
                                x &+= 1
                            }
                            dst[w &- 1] = (row[w &- 2] + 3 * row[w &- 1]) * 0.25
                        }
                        horiz(0, hRow1)
                        if h > 1 { horiz(1, hRow2) }
                        var rPrev = hRow1, rCur = hRow1, rNext = (h > 1) ? hRow2 : hRow1
                        var rFree = hRow0
                        for y in 0..<h {
                            let outRow = smooth + y &* w
                            var x = 0
                            while x + 4 <= w {
                                let a = UnsafeRawPointer(rPrev + x).loadUnaligned(as: SIMD4<Float>.self)
                                let b = UnsafeRawPointer(rCur + x).loadUnaligned(as: SIMD4<Float>.self)
                                let c = UnsafeRawPointer(rNext + x).loadUnaligned(as: SIMD4<Float>.self)
                                UnsafeMutableRawPointer(outRow + x).storeBytes(of: (a + 2 * b + c) * 0.25, as: SIMD4<Float>.self)
                                x &+= 4
                            }
                            while x < w {
                                outRow[x] = (rPrev[x] + 2 * rCur[x] + rNext[x]) * 0.25
                                x &+= 1
                            }
                            let nextY = y &+ 2
                            if y == 0 {
                                rPrev = hRow1
                                rCur = rNext
                                if nextY < h {
                                    horiz(nextY, rFree)
                                    rNext = rFree
                                    rFree = hRow0 // replaced on next step
                                }
                            } else {
                                let recycle = rPrev
                                rPrev = rCur
                                rCur = rNext
                                if nextY < h {
                                    horiz(nextY, recycle)
                                    rNext = recycle
                                }
                            }
                        }
                        var smoothBuf = vImage_Buffer(data: smooth, height: UInt(h), width: UInt(w), rowBytes: w * 4)
                        var dstBuf = vImage_Buffer(data: target.baseAddress, height: UInt(nh), width: UInt(nw), rowBytes: nw * 4)
                        vImageScale_PlanarF(&smoothBuf, &dstBuf, nil, vImage_Flags(kvImageNoFlags))
                    }
                }
                initCount = nw * nh
            }
            return Self(width: nw, height: nh, light: output)
        }

        func gradients() -> Gradients {
            let n = light.count
            var gx = [Float](repeating: 0, count: n)
            var gy = [Float](repeating: 0, count: n)
            let w = width, h = height
            light.withUnsafeBufferPointer { lBuf in
                gx.withUnsafeMutableBufferPointer { gxBuf in
                    gy.withUnsafeMutableBufferPointer { gyBuf in
                        let l = lBuf.baseAddress!, ox = gxBuf.baseAddress!, oy = gyBuf.baseAddress!
                        let simdEnd = w - 4
                        for y in 1..<(h - 1) {
                            let row = y &* w
                            var x = 1
                            while x < simdEnd {
                                let i = row &+ x
                                let lx = UnsafeRawPointer(l + i + 1).loadUnaligned(as: SIMD4<Float>.self)
                                       - UnsafeRawPointer(l + i - 1).loadUnaligned(as: SIMD4<Float>.self)
                                let ly = UnsafeRawPointer(l + i + w).loadUnaligned(as: SIMD4<Float>.self)
                                       - UnsafeRawPointer(l + i - w).loadUnaligned(as: SIMD4<Float>.self)
                                UnsafeMutableRawPointer(ox + i).storeBytes(of: lx, as: SIMD4<Float>.self)
                                UnsafeMutableRawPointer(oy + i).storeBytes(of: ly, as: SIMD4<Float>.self)
                                x &+= 4
                            }
                            while x < w - 1 {
                                let i = row &+ x
                                ox[i] = l[i &+ 1] - l[i &- 1]
                                oy[i] = l[i &+ w] - l[i &- w]
                                x &+= 1
                            }
                        }
                    }
                }
            }
            return Gradients(gx: gx, gy: gy)
        }

        func corners(_ gradients: Gradients, limit: Int, gridLimit: Int) -> [Int] {
            let w = width, h = height, n = light.count
            guard h > 36, w > 36 else { return [] }
            let innerCount = w - 32
            let hStart = 17, hEnd = w - 17
            var candidateKeys: [UInt64] = []
            candidateKeys.reserveCapacity(512)
            withUnsafeTemporaryAllocation(of: Float.self, capacity: n + 12 * w) { scratch in
                let res = scratch.baseAddress!
                // 3 raw tensor buffers (xx, yy, xy) + 3 ring-buffer rows x 3 channels (prev, cur, next)
                let rawXX = res + n
                let rawYY = rawXX + w
                let rawXY = rawYY + w
                var prevXX = rawXY + w, prevYY = prevXX + w, prevXY = prevYY + w
                var curXX = prevXY + w, curYY = curXX + w, curXY = curYY + w
                var nxtXX = curXY + w, nxtYY = nxtXX + w, nxtXY = nxtYY + w
                gradients.gx.withUnsafeBufferPointer { gxBuf in
                    gradients.gy.withUnsafeBufferPointer { gyBuf in
                        let gx = gxBuf.baseAddress!, gy = gyBuf.baseAddress!
                        let scale = SIMD4<Float>(repeating: 0.0625)
                        let kHarris = SIMD4<Float>(repeating: 0.05)
                        for y in 16..<(h - 16) {
                            let row = y &* w
                            // 1. Raw structure tensor on x in 16..<(w-16)
                            var x = 16
                            let rawEnd = 16 + innerCount
                            while x + 4 <= rawEnd {
                                let vx = UnsafeRawPointer(gx + row + x).loadUnaligned(as: SIMD4<Float>.self)
                                let vy = UnsafeRawPointer(gy + row + x).loadUnaligned(as: SIMD4<Float>.self)
                                UnsafeMutableRawPointer(rawXX + x).storeBytes(of: vx * vx, as: SIMD4<Float>.self)
                                UnsafeMutableRawPointer(rawYY + x).storeBytes(of: vy * vy, as: SIMD4<Float>.self)
                                UnsafeMutableRawPointer(rawXY + x).storeBytes(of: vx * vy, as: SIMD4<Float>.self)
                                x &+= 4
                            }
                            while x < rawEnd {
                                let vx = gx[row &+ x], vy = gy[row &+ x]
                                rawXX[x] = vx * vx; rawYY[x] = vy * vy; rawXY[x] = vx * vy
                                x &+= 1
                            }
                            // 2. Horizontal [1, 2, 1] into nxt + optional vertical [1, 2, 1] + Harris response
                            if y >= 18 {
                                let outRow = res + (row &- w)
                                x = hStart
                                while x + 4 <= hEnd {
                                    let hxx = UnsafeRawPointer(rawXX + x - 1).loadUnaligned(as: SIMD4<Float>.self)
                                            + 2 * UnsafeRawPointer(rawXX + x).loadUnaligned(as: SIMD4<Float>.self)
                                            + UnsafeRawPointer(rawXX + x + 1).loadUnaligned(as: SIMD4<Float>.self)
                                    let hyy = UnsafeRawPointer(rawYY + x - 1).loadUnaligned(as: SIMD4<Float>.self)
                                            + 2 * UnsafeRawPointer(rawYY + x).loadUnaligned(as: SIMD4<Float>.self)
                                            + UnsafeRawPointer(rawYY + x + 1).loadUnaligned(as: SIMD4<Float>.self)
                                    let hxy = UnsafeRawPointer(rawXY + x - 1).loadUnaligned(as: SIMD4<Float>.self)
                                            + 2 * UnsafeRawPointer(rawXY + x).loadUnaligned(as: SIMD4<Float>.self)
                                            + UnsafeRawPointer(rawXY + x + 1).loadUnaligned(as: SIMD4<Float>.self)
                                    UnsafeMutableRawPointer(nxtXX + x).storeBytes(of: hxx, as: SIMD4<Float>.self)
                                    UnsafeMutableRawPointer(nxtYY + x).storeBytes(of: hyy, as: SIMD4<Float>.self)
                                    UnsafeMutableRawPointer(nxtXY + x).storeBytes(of: hxy, as: SIMD4<Float>.self)
                                    let cxx = (UnsafeRawPointer(prevXX + x).loadUnaligned(as: SIMD4<Float>.self)
                                             + 2 * UnsafeRawPointer(curXX + x).loadUnaligned(as: SIMD4<Float>.self) + hxx) * scale
                                    let cyy = (UnsafeRawPointer(prevYY + x).loadUnaligned(as: SIMD4<Float>.self)
                                             + 2 * UnsafeRawPointer(curYY + x).loadUnaligned(as: SIMD4<Float>.self) + hyy) * scale
                                    let cxy = (UnsafeRawPointer(prevXY + x).loadUnaligned(as: SIMD4<Float>.self)
                                             + 2 * UnsafeRawPointer(curXY + x).loadUnaligned(as: SIMD4<Float>.self) + hxy) * scale
                                    let tr = cxx + cyy
                                    let rv = cxx * cyy - cxy * cxy - kHarris * tr * tr
                                    UnsafeMutableRawPointer(outRow + x).storeBytes(of: rv, as: SIMD4<Float>.self)
                                    x &+= 4
                                }
                                while x < hEnd {
                                    let hxx = rawXX[x &- 1] + 2 * rawXX[x] + rawXX[x &+ 1]
                                    let hyy = rawYY[x &- 1] + 2 * rawYY[x] + rawYY[x &+ 1]
                                    let hxy = rawXY[x &- 1] + 2 * rawXY[x] + rawXY[x &+ 1]
                                    nxtXX[x] = hxx; nxtYY[x] = hyy; nxtXY[x] = hxy
                                    let cxx = (prevXX[x] + 2 * curXX[x] + hxx) * 0.0625
                                    let cyy = (prevYY[x] + 2 * curYY[x] + hyy) * 0.0625
                                    let cxy = (prevXY[x] + 2 * curXY[x] + hxy) * 0.0625
                                    let tr = cxx + cyy
                                    outRow[x] = cxx * cyy - cxy * cxy - 0.05 * tr * tr
                                    x &+= 1
                                }
                            } else {
                                x = hStart
                                while x + 4 <= hEnd {
                                    let hxx = UnsafeRawPointer(rawXX + x - 1).loadUnaligned(as: SIMD4<Float>.self)
                                            + 2 * UnsafeRawPointer(rawXX + x).loadUnaligned(as: SIMD4<Float>.self)
                                            + UnsafeRawPointer(rawXX + x + 1).loadUnaligned(as: SIMD4<Float>.self)
                                    let hyy = UnsafeRawPointer(rawYY + x - 1).loadUnaligned(as: SIMD4<Float>.self)
                                            + 2 * UnsafeRawPointer(rawYY + x).loadUnaligned(as: SIMD4<Float>.self)
                                            + UnsafeRawPointer(rawYY + x + 1).loadUnaligned(as: SIMD4<Float>.self)
                                    let hxy = UnsafeRawPointer(rawXY + x - 1).loadUnaligned(as: SIMD4<Float>.self)
                                            + 2 * UnsafeRawPointer(rawXY + x).loadUnaligned(as: SIMD4<Float>.self)
                                            + UnsafeRawPointer(rawXY + x + 1).loadUnaligned(as: SIMD4<Float>.self)
                                    UnsafeMutableRawPointer(nxtXX + x).storeBytes(of: hxx, as: SIMD4<Float>.self)
                                    UnsafeMutableRawPointer(nxtYY + x).storeBytes(of: hyy, as: SIMD4<Float>.self)
                                    UnsafeMutableRawPointer(nxtXY + x).storeBytes(of: hxy, as: SIMD4<Float>.self)
                                    x &+= 4
                                }
                                while x < hEnd {
                                    nxtXX[x] = rawXX[x &- 1] + 2 * rawXX[x] + rawXX[x &+ 1]
                                    nxtYY[x] = rawYY[x &- 1] + 2 * rawYY[x] + rawYY[x &+ 1]
                                    nxtXY[x] = rawXY[x &- 1] + 2 * rawXY[x] + rawXY[x &+ 1]
                                    x &+= 1
                                }
                            }
                            let tmpXX = prevXX, tmpYY = prevYY, tmpXY = prevXY
                            prevXX = curXX; prevYY = curYY; prevXY = curXY
                            curXX = nxtXX; curYY = nxtYY; curXY = nxtXY
                            nxtXX = tmpXX; nxtYY = tmpYY; nxtXY = tmpXY
                        }
                        let thresh = SIMD4<Float>(repeating: 0.00002)
                        let nmsEnd = w - 18
                        for y in 18..<(h - 18) {
                            let row = y &* w
                            var x = 18
                            while x + 4 <= nmsEnd {
                                let i = row &+ x
                                let c = UnsafeRawPointer(res + i).loadUnaligned(as: SIMD4<Float>.self)
                                let above = c .> thresh
                                if any(above) {
                                    let maxH = simd_max(UnsafeRawPointer(res + i - 1).loadUnaligned(as: SIMD4<Float>.self),
                                                        UnsafeRawPointer(res + i + 1).loadUnaligned(as: SIMD4<Float>.self))
                                    let maxU = simd_max(simd_max(UnsafeRawPointer(res + i - w - 1).loadUnaligned(as: SIMD4<Float>.self),
                                                                 UnsafeRawPointer(res + i - w).loadUnaligned(as: SIMD4<Float>.self)),
                                                        UnsafeRawPointer(res + i - w + 1).loadUnaligned(as: SIMD4<Float>.self))
                                    let maxD = simd_max(simd_max(UnsafeRawPointer(res + i + w - 1).loadUnaligned(as: SIMD4<Float>.self),
                                                                 UnsafeRawPointer(res + i + w).loadUnaligned(as: SIMD4<Float>.self)),
                                                        UnsafeRawPointer(res + i + w + 1).loadUnaligned(as: SIMD4<Float>.self))
                                    let mask = above .& (c .> simd_max(maxH, simd_max(maxU, maxD)))
                                    if any(mask) {
                                        for lane in 0..<4 where mask[lane] {
                                            let idx = i &+ lane
                                            let key = (UInt64(c[lane].bitPattern) << 32) | UInt64(UInt32(0xFFFF_FFFF) &- UInt32(idx))
                                            candidateKeys.append(key)
                                        }
                                    }
                                }
                                x &+= 4
                            }
                            while x < nmsEnd {
                                let i = row &+ x, response = res[i]
                                if response > 0.00002,
                                   response > res[i &- 1], response > res[i &+ 1],
                                   response > res[i &- w], response > res[i &+ w],
                                   response > res[i &- w &- 1], response > res[i &- w &+ 1],
                                   response > res[i &+ w &- 1], response > res[i &+ w &+ 1] {
                                    let key = (UInt64(response.bitPattern) << 32) | UInt64(UInt32(0xFFFF_FFFF) &- UInt32(i))
                                    candidateKeys.append(key)
                                }
                                x &+= 1
                            }
                        }
                    }
                }
            }
            candidateKeys.sort(by: >)
            var chosen: [Int] = []
            chosen.reserveCapacity(min(limit, candidateKeys.count))
            withUnsafeTemporaryAllocation(of: UInt8.self, capacity: n) { occBuf in
                occBuf.initialize(repeating: 0)
                let occ = occBuf.baseAddress!
                withUnsafeTemporaryAllocation(of: Int.self, capacity: 48) { gridBuf in
                    gridBuf.initialize(repeating: 0)
                    let grid = gridBuf.baseAddress!
                    for key in candidateKeys {
                        let i = Int(UInt32(0xFFFF_FFFF) &- UInt32(truncatingIfNeeded: key))
                        guard occ[i] == 0 else { continue }
                        let x = i % w, y = i / w
                        let cell = (y * 6 / h) * 8 + x * 8 / w
                        guard grid[cell] < gridLimit else { continue }
                        grid[cell] &+= 1
                        for row in (y &- 5)...(y &+ 5) {
                            let base = row &* w
                            for column in (x &- 5)...(x &+ 5) { occ[base &+ column] = 1 }
                        }
                        chosen.append(i)
                        if chosen.count == limit { break }
                    }
                }
            }
            return chosen
        }

        func orientation(_ index: Int, polar: Polar) -> Float? {
            let binSize = 2 * Float.pi / 36
            let w = width
            return withUnsafeTemporaryAllocation(of: Float.self, capacity: 72) { buf in
                let dirs = buf.baseAddress!
                let sm = dirs + 36
                for i in 0..<36 { dirs[i] = 0 }
                polar.orientBin.withUnsafeBufferPointer { binBuf in
                    polar.length.withUnsafeBufferPointer { lengthBuf in
                        SceneColorFeatures.orientationWeights.withUnsafeBufferPointer { weightBuf in
                            let oBin = binBuf.baseAddress!, len = lengthBuf.baseAddress!, wts = weightBuf.baseAddress!
                            var k = 0
                            for y in -8...8 {
                                let row = index &+ y &* w
                                for x in -8...8 {
                                    let p = row &+ x
                                    dirs[Int(oBin[p])] += len[p] * wts[k]
                                    k &+= 1
                                }
                            }
                        }
                    }
                }
                var bestPeak = 0
                var bestVal: Float = -Float.infinity
                for i in 0..<36 {
                    let prev = i == 0 ? 35 : i &- 1
                    let next = i == 35 ? 0 : i &+ 1
                    let v = dirs[prev] + 2 * dirs[i] + dirs[next]
                    sm[i] = v
                    if v > bestVal { bestVal = v; bestPeak = i }
                }
                guard bestVal > 0 else { return nil }
                let smoothPrev = sm[bestPeak == 0 ? 35 : bestPeak &- 1]
                let smoothNext = sm[bestPeak == 35 ? 0 : bestPeak &+ 1]
                let curvature = smoothPrev - 2 * bestVal + smoothNext
                let fraction = curvature == 0 ? 0 : 0.5 * (smoothPrev - smoothNext) / curvature
                return (Float(bestPeak) + 0.5 + fraction) * binSize
            }
        }

        func descriptor(_ index: Int, polar: Polar, angle: Float, into result: inout [Float]) -> Bool {
            let centerX = index % width, centerY = index / width
            let w = width
            return polar.angleBin8.withUnsafeBufferPointer { angleBuf in
                polar.length.withUnsafeBufferPointer { lengthBuf in
                    SceneColorFeatures.descriptorXTaps.withUnsafeBufferPointer { xTapBuf in
                        SceneColorFeatures.descriptorYTaps.withUnsafeBufferPointer { yTapBuf in
                            result.withUnsafeMutableBufferPointer { resBuf in
                                resBuf.update(repeating: 0)
                                let ang8 = angleBuf.baseAddress!, len = lengthBuf.baseAddress!
                                let xTaps = xTapBuf.baseAddress!, yTaps = yTapBuf.baseAddress!
                                let out = resBuf.baseAddress!
                                return withUnsafeTemporaryAllocation(of: Float.self, capacity: 32) { rowBuf in
                                    let rh = rowBuf.baseAddress!
                                    @inline(__always) func foldRow(_ yt: SeparableTap) {
                                        let w0 = SIMD4<Float>(repeating: yt.weight0)
                                        let dst0 = out + yt.base0
                                        for v in 0..<8 {
                                            let off = v &* 4
                                            let r = UnsafeRawPointer(rh + off).loadUnaligned(as: SIMD4<Float>.self)
                                            let c = UnsafeRawPointer(dst0 + off).loadUnaligned(as: SIMD4<Float>.self)
                                            UnsafeMutableRawPointer(dst0 + off).storeBytes(of: c + r * w0, as: SIMD4<Float>.self)
                                        }
                                        if yt.hasSecond {
                                            let w1 = SIMD4<Float>(repeating: yt.weight1)
                                            let dst1 = out + yt.base1
                                            for v in 0..<8 {
                                                let off = v &* 4
                                                let r = UnsafeRawPointer(rh + off).loadUnaligned(as: SIMD4<Float>.self)
                                                let c = UnsafeRawPointer(dst1 + off).loadUnaligned(as: SIMD4<Float>.self)
                                                UnsafeMutableRawPointer(dst1 + off).storeBytes(of: c + r * w1, as: SIMD4<Float>.self)
                                            }
                                        }
                                    }
                                    @inline(__always) func zeroRow() {
                                        let z = SIMD4<Float>.zero
                                        for v in 0..<8 {
                                            UnsafeMutableRawPointer(rh + v &* 4).storeBytes(of: z, as: SIMD4<Float>.self)
                                        }
                                    }
                                    if angle == 0 {
                                        for yi in 0..<21 {
                                            zeroRow()
                                            let yt = yTaps[yi]
                                            let rowBase = (centerY &+ yt.coord) &* w &+ centerX
                                            for xi in 0..<4 {
                                                let xt = xTaps[xi]
                                                let p = rowBase &+ xt.coord
                                                let o = ang8[p]
                                                let b0 = Int(o) & 7
                                                let b1 = (b0 &+ 1) & 7
                                                let t = o - Float(b0)
                                                let mw = len[p] * xt.weight0
                                                rh[b0] += mw * (1 - t)
                                                rh[b1] += mw * t
                                            }
                                            for xi in 4..<17 {
                                                let xt = xTaps[xi]
                                                let p = rowBase &+ xt.coord
                                                let o = ang8[p]
                                                let b0 = Int(o) & 7
                                                let b1 = (b0 &+ 1) & 7
                                                let t = o - Float(b0)
                                                let mag = len[p]
                                                let m0 = mag * (1 - t), m1 = mag * t
                                                let c0 = xt.base0
                                                rh[c0 &+ b0] += m0 * xt.weight0
                                                rh[c0 &+ b1] += m1 * xt.weight0
                                                let c1 = xt.base1
                                                rh[c1 &+ b0] += m0 * xt.weight1
                                                rh[c1 &+ b1] += m1 * xt.weight1
                                            }
                                            for xi in 17..<21 {
                                                let xt = xTaps[xi]
                                                let p = rowBase &+ xt.coord
                                                let o = ang8[p]
                                                let b0 = Int(o) & 7
                                                let b1 = (b0 &+ 1) & 7
                                                let t = o - Float(b0)
                                                let mw = len[p] * xt.weight0
                                                rh[24 &+ b0] += mw * (1 - t)
                                                rh[24 &+ b1] += mw * t
                                            }
                                            foldRow(yt)
                                        }
                                    } else {
                                        let a = cos(angle), b = sin(angle)
                                        let fcx = Float(centerX), fcy = Float(centerY)
                                        let rawOff = angle * (4 / Float.pi)
                                        let angleOff = rawOff - 8 * floor(rawOff * 0.125)
                                        for yi in 0..<21 {
                                            zeroRow()
                                            let yt = yTaps[yi]
                                            let v = yt.fcoord
                                            let bx = fcx - b * v, by = fcy + a * v
                                            for xi in 0..<4 {
                                                let xt = xTaps[xi]
                                                let u = xt.fcoord
                                                let p = Int((by + b * u).rounded()) &* w &+ Int((bx + a * u).rounded())
                                                var o = ang8[p] - angleOff
                                                if o < 0 { o += 8 }
                                                if o >= 8 { o -= 8 }
                                                let b0 = Int(o) & 7
                                                let b1 = (b0 &+ 1) & 7
                                                let t = o - Float(b0)
                                                let mw = len[p] * xt.weight0
                                                rh[b0] += mw * (1 - t)
                                                rh[b1] += mw * t
                                            }
                                            for xi in 4..<17 {
                                                let xt = xTaps[xi]
                                                let u = xt.fcoord
                                                let p = Int((by + b * u).rounded()) &* w &+ Int((bx + a * u).rounded())
                                                var o = ang8[p] - angleOff
                                                if o < 0 { o += 8 }
                                                if o >= 8 { o -= 8 }
                                                let b0 = Int(o) & 7
                                                let b1 = (b0 &+ 1) & 7
                                                let t = o - Float(b0)
                                                let mag = len[p]
                                                let m0 = mag * (1 - t), m1 = mag * t
                                                let c0 = xt.base0
                                                rh[c0 &+ b0] += m0 * xt.weight0
                                                rh[c0 &+ b1] += m1 * xt.weight0
                                                let c1 = xt.base1
                                                rh[c1 &+ b0] += m0 * xt.weight1
                                                rh[c1 &+ b1] += m1 * xt.weight1
                                            }
                                            for xi in 17..<21 {
                                                let xt = xTaps[xi]
                                                let u = xt.fcoord
                                                let p = Int((by + b * u).rounded()) &* w &+ Int((bx + a * u).rounded())
                                                var o = ang8[p] - angleOff
                                                if o < 0 { o += 8 }
                                                if o >= 8 { o -= 8 }
                                                let b0 = Int(o) & 7
                                                let b1 = (b0 &+ 1) & 7
                                                let t = o - Float(b0)
                                                let mw = len[p] * xt.weight0
                                                rh[24 &+ b0] += mw * (1 - t)
                                                rh[24 &+ b1] += mw * t
                                            }
                                            foldRow(yt)
                                        }
                                    }
                                    var totalVec = SIMD4<Float>.zero
                                    for v in 0..<32 {
                                        totalVec += UnsafeRawPointer(out + v &* 4).loadUnaligned(as: SIMD4<Float>.self)
                                    }
                                    let total = totalVec.sum()
                                    guard total > 0 else { return false }
                                    let invTotal = SIMD4<Float>(repeating: 1 / total)
                                    for v in 0..<32 {
                                        let off = v &* 4
                                        let val = UnsafeRawPointer(out + off).loadUnaligned(as: SIMD4<Float>.self)
                                        UnsafeMutableRawPointer(out + off).storeBytes(of: (val * invTotal).squareRoot(), as: SIMD4<Float>.self)
                                    }
                                    return true
                                }
                            }
                        }
                    }
                }
            }
        }
    }
}

struct SequenceRaster {
    let width: Int
    let height: Int
    let light: [Float]
    var size: SIMD2<Double> { SIMD2(Double(width), Double(height)) }

    private static let grayLogLUT: [Float] = (0...255).map { log2(max(Float($0) / 255, 1.0 / 255)) }

    init?(width: Int, height: Int, light: [Float]) {
        guard min(width, height) >= 38, max(width, height) <= 240,
              light.count == width * height, light.allSatisfy(\.isFinite) else { return nil }
        self.width = width
        self.height = height
        self.light = light
    }

    private init(validatedWidth width: Int, height: Int, light: [Float]) {
        self.width = width
        self.height = height
        self.light = light
    }

    static func preview(_ frame: Frame) -> Self? {
        guard let range = frame.info.preview, range.length <= 8 * 1024 * 1024,
              let image = try? EmbeddedJPEG.image(at: range, in: frame.baseURL, maxPixelSize: 240, orientation: frame.info.orientation)
        else { return nil }
        let w = image.width, h = image.height
        guard min(w, h) >= 38, max(w, h) <= 240 else { return nil }
        // Zeroed, as the context's pixels are drawn over: a preview with alpha leaves what is beneath where it is clear.
        var gray = [UInt8](repeating: 0, count: w * h)
        let drawn = gray.withUnsafeMutableBytes { bytes -> Bool in
            guard let context = CGContext(data: bytes.baseAddress, width: w, height: h, bitsPerComponent: 8,
                                          bytesPerRow: w, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard drawn else { return nil }
        // Quartz bitmap rows start at the visual top; RAW descriptor rows start at the bottom.
        let light = [Float](unsafeUninitializedCapacity: w * h) { dst, initCount in
            gray.withUnsafeBufferPointer { gBuf in
                Self.grayLogLUT.withUnsafeBufferPointer { lutBuf in
                    let gPtr = gBuf.baseAddress!, lut = lutBuf.baseAddress!, out = dst.baseAddress!
                    for dstY in 0..<h {
                        let srcRow = (h &- 1 &- dstY) &* w
                        let dstRow = dstY &* w
                        for x in 0..<w {
                            out[dstRow &+ x] = lut[Int(gPtr[srcRow &+ x])]
                        }
                    }
                }
            }
            initCount = w * h
        }
        return Self(validatedWidth: w, height: h, light: light)
    }

    func projected(width w: Int, height h: Int, map: (SIMD2<Double>) -> SIMD2<Double>) -> Self? {
        guard min(w, h) >= 38, max(w, h) <= 240 else { return nil }
        let maxX = Double(width - 1), maxY = Double(height - 1)
        let maxI = width - 2, maxJ = height - 2
        let srcW = width
        var valid = true
        let values = [Float](unsafeUninitializedCapacity: w * h) { outBuf, initCount in
            light.withUnsafeBufferPointer { lBuf in
                let src = lBuf.baseAddress!, dst = outBuf.baseAddress!
                outer: for y in 0..<h {
                    let row = y &* w
                    let dy = Double(y)
                    for x in 0..<w {
                        let p = map(SIMD2(Double(x), dy))
                        guard p.x.isFinite, p.y.isFinite else { valid = false; break outer }
                        let px = min(max(p.x, 0), maxX), py = min(max(p.y, 0), maxY)
                        let i = min(Int(px), maxI), j = min(Int(py), maxJ)
                        let u = Float(px - Double(i)), v = Float(py - Double(j)), k = j &* srcW &+ i
                        let oneU = 1 - u, oneV = 1 - v
                        dst[row &+ x] = oneU * oneV * src[k] + u * oneV * src[k &+ 1]
                            + oneU * v * src[k &+ srcW] + u * v * src[k &+ srcW &+ 1]
                    }
                }
            }
            initCount = valid ? w * h : 0
        }
        guard valid else { return nil }
        return Self(validatedWidth: w, height: h, light: values)
    }
}

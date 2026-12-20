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
        let count = pixels.count / 4
        guard width > 0, height > 0, pixels.count.isMultiple(of: 4), count <= Int32.max,
              count.isMultiple(of: width), count / width == height else {
            self.pixels = []
            light = []
            return
        }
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
        let maxW = base.width, maxH = base.height
        guard min(maxW, maxH) >= minimumSide else { return }
        let (maxN, overflow) = maxW.multipliedReportingOverflow(by: maxH)
        guard !overflow, maxN <= Int32.max, base.light.count == maxN else { return }
        let totalLimit = limits.reduce(0, +)
        let halfCap = max(2 * maxN, maxN + 12 * maxW)
        let floatCount = 2 * halfCap + 2 * maxN + 188
        let byteCount = floatCount * MemoryLayout<Float>.stride + 2 * maxN + maxW + maxH
        let raw = UnsafeMutableRawPointer.allocate(byteCount: byteCount, alignment: 16)
        defer { raw.deallocate() }
        let gxBuf = raw.assumingMemoryBound(to: Float.self)
        let gyBuf = gxBuf + maxN
        let polarBuf = UnsafeMutableRawPointer(gxBuf).assumingMemoryBound(to: SIMD2<Float>.self)
        let angBuf = gxBuf + halfCap
        let lenBuf = angBuf + maxN
        let mag01Base = angBuf + halfCap
        let mag01Buf = UnsafeMutableRawPointer(mag01Base).assumingMemoryBound(to: SIMD2<Float>.self)
        let orientScratch = mag01Base + 2 * maxN
        let rowHist = orientScratch + 108
        let u8Base = UnsafeMutableRawPointer(rowHist + 80).assumingMemoryBound(to: UInt8.self)
        let orientBinBuf = u8Base
        let bin0Buf = orientBinBuf + maxN
        let xCellBuf = bin0Buf + maxN
        let yCellBuf = xCellBuf + maxW

        var outPoints: [Point] = []
        outPoints.reserveCapacity(totalLimit)
        var outOriented: [Float] = []
        var outUpright: [Float] = []
        var written = 0
        outOriented = [Float](unsafeUninitializedCapacity: totalLimit * Self.bins) { oriArr, oriCount in
            outUpright = [Float](unsafeUninitializedCapacity: totalLimit * Self.bins) { upArr, upCount in
                let oriBase = oriArr.baseAddress!
                let upBase = upArr.baseAddress!
                var level = base
                var candidateKeys: [UInt64] = []
                candidateKeys.reserveCapacity(1024)
                var cornersOut: [Int] = []
                cornersOut.reserveCapacity(limits.max() ?? 128)
                Self.orientationWeights.withUnsafeBufferPointer { weightBuf in
                    Self.descriptorYTaps.withUnsafeBufferPointer { yTapBuf in
                        let wts = weightBuf.baseAddress!
                        let yTaps = yTapBuf.baseAddress!
                        outer: for (index, limit) in limits.enumerated() {
                            if stopped() { break }
                            if index > 0 {
                                guard let next = level.smaller(by: shrink, smoothScratch: gxBuf) else { break }
                                level = next
                            }
                            guard min(level.width, level.height) >= minimumSide else { break }
                            let w = level.width, h = level.height
                            let pixelScale = SIMD2(Float(base.width) / Float(w), Float(base.height) / Float(h))
                            level.computeGradients(gx: gxBuf, gy: gyBuf)
                            cornersOut.removeAll(keepingCapacity: true)
                            level.computeCorners(gx: gxBuf, gy: gyBuf, limit: limit, gridLimit: gridLimit,
                                                 res: angBuf, occ: orientBinBuf,
                                                 xCell: xCellBuf, yCell: yCellBuf,
                                                 candidateKeys: &candidateKeys, out: &cornersOut)
                            guard !cornersOut.isEmpty else { continue }
                            Self.computePolar(width: w, height: h, gx: gxBuf, gy: gyBuf,
                                              ang: angBuf, len: lenBuf, polar: polarBuf,
                                              mag01: mag01Buf, orientBin: orientBinBuf, bin0: bin0Buf)
                            for corner in cornersOut {
                                if stopped() { break outer }
                                guard let angle = Level.computeOrientation(corner, width: w, orientBin: orientBinBuf,
                                                                           len: lenBuf, weights: wts, scratch: orientScratch)
                                else { continue }
                                let dstOri = oriBase + written &* Self.bins
                                let dstUp = upBase + written &* Self.bins
                                guard Level.computeDescriptorRotated(corner, width: w, polar: polarBuf, angle: angle,
                                                                     yTaps: yTaps, rowHist: rowHist, out: dstOri),
                                      Level.computeDescriptorUpright(corner, width: w, bin0: bin0Buf, mag01: mag01Buf,
                                                                     yTaps: yTaps, rowHist: rowHist, out: dstUp)
                                else { continue }
                                outPoints.append(Point(position: (SIMD2(Float(corner % w), Float(corner / w))
                                    + SIMD2(repeating: 0.5)) * pixelScale - SIMD2(repeating: 0.5)))
                                written &+= 1
                            }
                        }
                    }
                }
                upCount = written * Self.bins
            }
            oriCount = written * Self.bins
        }
        points = outPoints
        oriented = outOriented
        upright = outUpright
    }

    private init(levels base: Level, minimumSide: Int, limits: [Int], shrink: Float, gridLimit: Int) {
        var built: [(level: Level, limit: Int)] = []
        var level = base
        for (index, limit) in limits.enumerated() {
            if index > 0 {
                guard let next = level.smaller(by: shrink) else { break }
                level = next
            }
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

    func matches(_ other: Self, ratio: Float = 0.78, parallel: Bool = true) -> [Match] {
        guard points.count >= 2, other.points.count >= 2 else { return [] }
        let matchesByAppearance = mutualMatches(other, ratio: ratio, parallel: parallel).sorted {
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

    private func mutualMatches(_ other: Self, ratio: Float, parallel: Bool) -> [(a: Int, b: Int, distance: Float)] {
        let m = points.count, n = other.points.count
        if !parallel || m * n < 4096 {
            return mutualMatchesSerial(other, ratio: ratio)
        }
        let sets = [(oriented, other.oriented), (upright, other.upright)]
        let points = points, targets = other.points
        var scores = [[Float]](repeating: [], count: 2)
        var nearest = [[Nearest]](repeating: [], count: 4)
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
        return (0..<2).flatMap { set in
            let forward = nearest[2 * set], backward = nearest[2 * set + 1]
            return forward.indices.compactMap { i -> (a: Int, b: Int, distance: Float)? in
                let best = forward[i]
                guard best.distinct(ratio), backward[best.index].distinct(ratio), backward[best.index].index == i else { return nil }
                return (i, best.index, best.distance)
            }
        }
    }

    private func mutualMatchesSerial(_ other: Self, ratio: Float) -> [(a: Int, b: Int, distance: Float)] {
        let m = points.count, n = other.points.count, k = Self.bins
        let ratioSq = ratio * ratio
        var result: [(a: Int, b: Int, distance: Float)] = []
        result.reserveCapacity(min(m, n))
        withUnsafeTemporaryAllocation(of: Float.self, capacity: m * n + n * k + n) { fBuf in
            let scoresPtr = fBuf.baseAddress!
            let transPtr = scoresPtr + m * n
            let secondsPtr = transPtr + n * k
            withUnsafeTemporaryAllocation(of: Nearest.self, capacity: m + n) { nBuf in
                let fwdPtr = nBuf.baseAddress!
                let bwdPtr = fwdPtr + m
                points.withUnsafeBufferPointer { ptsBuf in
                    other.points.withUnsafeBufferPointer { tgtBuf in
                        @inline(__always) func runSet(_ aDesc: [Float], _ bDesc: [Float]) {
                            aDesc.withUnsafeBufferPointer { aBuf in
                                bDesc.withUnsafeBufferPointer { bBuf in
                                    vDSP_mtrans(bBuf.baseAddress!, 1, transPtr, 1, vDSP_Length(k), vDSP_Length(n))
                                    vDSP_mmul(aBuf.baseAddress!, 1, transPtr, 1, scoresPtr, 1, vDSP_Length(m), vDSP_Length(n), vDSP_Length(k))
                                }
                            }
                            for j in 0..<n {
                                bwdPtr[j] = Nearest()
                                secondsPtr[j] = .infinity
                            }
                            for i in 0..<m {
                                var fwd = Nearest()
                                let row = scoresPtr + i &* n
                                var j = 0
                                while j + 8 <= n {
                                    let distance = Self.distances(row + j)
                                    var ahead = Self.bits(distance .< fwd.second)
                                    while ahead != 0 {
                                        let lane = Int(ahead.trailingZeroBitCount)
                                        ahead &= ahead &- 1
                                        fwd.offer(j &+ lane, distance[lane], points: tgtBuf)
                                    }
                                    var behind = Self.bits(distance .< UnsafeRawPointer(secondsPtr + j).loadUnaligned(as: SIMD8<Float>.self))
                                    while behind != 0 {
                                        let lane = Int(behind.trailingZeroBitCount)
                                        behind &= behind &- 1
                                        bwdPtr[j &+ lane].offer(i, distance[lane], points: ptsBuf)
                                        secondsPtr[j &+ lane] = bwdPtr[j &+ lane].second
                                    }
                                    j &+= 8
                                }
                                while j < n {
                                    let d = max(0, 1 - row[j])
                                    fwd.offer(j, d, points: tgtBuf)
                                    bwdPtr[j].offer(i, d, points: ptsBuf)
                                    secondsPtr[j] = bwdPtr[j].second
                                    j &+= 1
                                }
                                fwdPtr[i] = fwd
                            }
                            for i in 0..<m {
                                let best = fwdPtr[i]
                                guard best.second < .infinity, best.distance < ratioSq * best.second else { continue }
                                let back = bwdPtr[best.index]
                                guard back.index == i, back.second < .infinity, back.distance < ratioSq * back.second else { continue }
                                result.append((i, best.index, best.distance))
                            }
                        }
                        runSet(oriented, other.oriented)
                        runSet(upright, other.upright)
                    }
                }
            }
        }
        return result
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

    private static let xW0_0 = SIMD4<Float>(descriptorXTaps[0].weight0, descriptorXTaps[1].weight0,
                                            descriptorXTaps[2].weight0, descriptorXTaps[3].weight0)
    private static let xW0_1 = SIMD4<Float>(descriptorXTaps[4].weight0, descriptorXTaps[5].weight0,
                                            descriptorXTaps[6].weight0, descriptorXTaps[7].weight0)
    private static let xW1_1 = SIMD4<Float>(descriptorXTaps[4].weight1, descriptorXTaps[5].weight1,
                                            descriptorXTaps[6].weight1, descriptorXTaps[7].weight1)
    private static let xW0_2 = SIMD4<Float>(descriptorXTaps[8].weight0, descriptorXTaps[9].weight0,
                                            descriptorXTaps[10].weight0, descriptorXTaps[11].weight0)
    private static let xW1_2 = SIMD4<Float>(descriptorXTaps[8].weight1, descriptorXTaps[9].weight1,
                                            descriptorXTaps[10].weight1, descriptorXTaps[11].weight1)
    private static let xW0_12 = descriptorXTaps[12].weight0
    private static let xW1_12 = descriptorXTaps[12].weight1
    private static let xW0_3 = SIMD4<Float>(descriptorXTaps[13].weight0, descriptorXTaps[14].weight0,
                                            descriptorXTaps[15].weight0, descriptorXTaps[16].weight0)
    private static let xW1_3 = SIMD4<Float>(descriptorXTaps[13].weight1, descriptorXTaps[14].weight1,
                                            descriptorXTaps[15].weight1, descriptorXTaps[16].weight1)
    private static let xW0_4 = SIMD4<Float>(descriptorXTaps[17].weight0, descriptorXTaps[18].weight0,
                                            descriptorXTaps[19].weight0, descriptorXTaps[20].weight0)

    private static func computePolar(width w: Int, height h: Int,
                                     gx: UnsafePointer<Float>, gy: UnsafePointer<Float>,
                                     ang: UnsafeMutablePointer<Float>,
                                     len: UnsafeMutablePointer<Float>,
                                     polar: UnsafeMutablePointer<SIMD2<Float>>,
                                     mag01: UnsafeMutablePointer<SIMD2<Float>>,
                                     orientBin: UnsafeMutablePointer<UInt8>,
                                     bin0: UnsafeMutablePointer<UInt8>) {
        let start = 2 &* w
        let innerN = (h &- 4) &* w
        var count = Int32(innerN)
        vvatan2f(ang + start, gy + start, gx + start, &count)
        vDSP_vdist(gx + start, 1, gy + start, 1, len + start, 1, vDSP_Length(innerN))
        let twoPi = 2 * Float.pi
        let invBinSize = 36 / (2 * Float.pi)
        let scaleBin: Float = 4 / Float.pi
        let vTwoPi = SIMD4<Float>(repeating: twoPi)
        let vInvBin = SIMD4<Float>(repeating: invBinSize)
        let vScale8 = SIMD4<Float>(repeating: scaleBin)
        let vZero = SIMD4<Float>.zero
        let vOne = SIMD4<Float>(repeating: 1)
        let vEight = SIMD4<Float>(repeating: 8)
        let v36 = SIMD4<Int32>(repeating: 36)
        let vI0 = SIMD4<Int32>.zero
        let v7 = SIMD4<Int32>(repeating: 7)
        var i = start
        let end = start &+ innerN
        while i &+ 4 <= end {
            let a = UnsafeRawPointer(ang + i).loadUnaligned(as: SIMD4<Float>.self)
            let lv = UnsafeRawPointer(len + i).loadUnaligned(as: SIMD4<Float>.self)
            let ap = a.replacing(with: a + vTwoPi, where: a .< vZero)
            var b = simd_int(ap * vInvBin)
            b = b.replacing(with: vI0, where: b .>= v36)
            orientBin[i] = UInt8(truncatingIfNeeded: b[0])
            orientBin[i &+ 1] = UInt8(truncatingIfNeeded: b[1])
            orientBin[i &+ 2] = UInt8(truncatingIfNeeded: b[2])
            orientBin[i &+ 3] = UInt8(truncatingIfNeeded: b[3])
            var o8 = ap * vScale8
            o8 = o8.replacing(with: vZero, where: o8 .>= vEight)
            polar[i] = SIMD2(o8[0], lv[0])
            polar[i &+ 1] = SIMD2(o8[1], lv[1])
            polar[i &+ 2] = SIMD2(o8[2], lv[2])
            polar[i &+ 3] = SIMD2(o8[3], lv[3])
            let f8 = simd_int(o8)
            let b0v = f8 & v7
            bin0[i] = UInt8(truncatingIfNeeded: b0v[0])
            bin0[i &+ 1] = UInt8(truncatingIfNeeded: b0v[1])
            bin0[i &+ 2] = UInt8(truncatingIfNeeded: b0v[2])
            bin0[i &+ 3] = UInt8(truncatingIfNeeded: b0v[3])
            let t = o8 - simd_float(f8)
            let m0 = lv * (vOne - t)
            let m1 = lv * t
            mag01[i] = SIMD2(m0[0], m1[0])
            mag01[i &+ 1] = SIMD2(m0[1], m1[1])
            mag01[i &+ 2] = SIMD2(m0[2], m1[2])
            mag01[i &+ 3] = SIMD2(m0[3], m1[3])
            i &+= 4
        }
        while i < end {
            let a = ang[i]
            let lv = len[i]
            let ap = a < 0 ? a + twoPi : a
            var b = Int(ap * invBinSize)
            if b >= 36 { b = 0 }
            orientBin[i] = UInt8(b)
            var o8 = ap * scaleBin
            if o8 >= 8 { o8 = 0 }
            polar[i] = SIMD2(o8, lv)
            let b0 = Int(o8) & 7
            bin0[i] = UInt8(b0)
            let t = o8 - Float(b0)
            mag01[i] = SIMD2(lv * (1 - t), lv * t)
            i &+= 1
        }
    }

    private struct Level {
        let width: Int
        let height: Int
        let light: [Float]

        func smaller(by factor: Float, smoothScratch: UnsafeMutablePointer<Float>? = nil) -> Self? {
            let nw = Int(Float(width) * factor), nh = Int(Float(height) * factor)
            let w = width, h = height, n = w * h
            let output = [Float](unsafeUninitializedCapacity: nw * nh) { target, initCount in
                let status = light.withUnsafeBufferPointer { source in
                    @inline(__always) func run(_ smooth: UnsafeMutablePointer<Float>) -> vImage_Error {
                        let src = source.baseAddress!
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
                                    rFree = hRow0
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
                        return vImageScale_PlanarF(&smoothBuf, &dstBuf, nil, vImage_Flags(kvImageNoFlags))
                    }
                    if let smoothScratch {
                        return run(smoothScratch)
                    }
                    return withUnsafeTemporaryAllocation(of: Float.self, capacity: n + w * 3) { scratch in
                        run(scratch.baseAddress!)
                    }
                }
                initCount = status == kvImageNoError ? target.count : 0
            }
            guard !output.isEmpty else { return nil }
            return Self(width: nw, height: nh, light: output)
        }

        func computeGradients(gx ox: UnsafeMutablePointer<Float>, gy oy: UnsafeMutablePointer<Float>) {
            let w = width, h = height
            light.withUnsafeBufferPointer { lBuf in
                let l = lBuf.baseAddress!
                let simdEnd = w - 4
                for y in 1..<(h - 1) {
                    let row = y &* w
                    ox[row] = 0; oy[row] = 0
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
                    ox[row &+ w &- 1] = 0; oy[row &+ w &- 1] = 0
                }
            }
        }

        func computeCorners(gx: UnsafePointer<Float>, gy: UnsafePointer<Float>, limit: Int, gridLimit: Int,
                            res: UnsafeMutablePointer<Float>, occ: UnsafeMutablePointer<UInt8>,
                            xCell: UnsafeMutablePointer<UInt8>, yCell: UnsafeMutablePointer<UInt8>,
                            candidateKeys: inout [UInt64], out chosen: inout [Int]) {
            let w = width, h = height, n = light.count
            guard h > 36, w > 36 else { return }
            let innerCount = w - 32
            let hStart = 17, hEnd = w - 17
            candidateKeys.removeAll(keepingCapacity: true)
            let rawXX = res + n
            let rawYY = rawXX + w
            let rawXY = rawYY + w
            var prevXX = rawXY + w, prevYY = prevXX + w, prevXY = prevYY + w
            var curXX = prevXY + w, curYY = curXX + w, curXY = curYY + w
            var nxtXX = curXY + w, nxtYY = nxtXX + w, nxtXY = nxtYY + w
            let scale = SIMD4<Float>(repeating: 0.0625)
            let kHarris = SIMD4<Float>(repeating: 0.05)
            for y in 16..<(h - 16) {
                let row = y &* w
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
            guard !candidateKeys.isEmpty else { return }
            candidateKeys.sort(by: >)
            for x in 18..<(w - 18) { xCell[x] = UInt8(x &* 8 / w) }
            for y in 18..<(h - 18) { yCell[y] = UInt8((y &* 6 / h) &* 8) }
            memset(occ, 0, n)
            var grid = (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
                        0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
                        0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
            let ones8: UInt64 = 0x0101_0101_0101_0101
            withUnsafeMutableBytes(of: &grid) { gridBytes in
                let gridPtr = gridBytes.baseAddress!.assumingMemoryBound(to: Int.self)
                for key in candidateKeys {
                    let i = Int(UInt32(0xFFFF_FFFF) &- UInt32(truncatingIfNeeded: key))
                    guard occ[i] == 0 else { continue }
                    let y = i / w, x = i &- y &* w
                    let cell = Int(yCell[y]) &+ Int(xCell[x])
                    guard gridPtr[cell] < gridLimit else { continue }
                    gridPtr[cell] &+= 1
                    var rowPtr = occ + ((y &- 5) &* w &+ x &- 5)
                    for _ in 0..<11 {
                        UnsafeMutableRawPointer(rowPtr).storeBytes(of: ones8, as: UInt64.self)
                        UnsafeMutableRawPointer(rowPtr + 3).storeBytes(of: ones8, as: UInt64.self)
                        rowPtr += w
                    }
                    chosen.append(i)
                    if chosen.count == limit { break }
                }
            }
        }

        static func computeOrientation(_ index: Int, width w: Int,
                                       orientBin oBin: UnsafePointer<UInt8>,
                                       len: UnsafePointer<Float>,
                                       weights wts: UnsafePointer<Float>,
                                       scratch dirs: UnsafeMutablePointer<Float>) -> Float? {
            let binSize = 2 * Float.pi / 36
            let dirsB = dirs + 36
            let sm = dirs + 72
            let z8 = SIMD8<Float>.zero
            for v in 0..<9 { UnsafeMutableRawPointer(dirs + v &* 8).storeBytes(of: z8, as: SIMD8<Float>.self) }
            var k = 0
            for y in -8...8 {
                let row = index &+ y &* w &- 8
                for q in 0..<4 {
                    let p = row &+ (q &<< 2)
                    let lv = UnsafeRawPointer(len + p).loadUnaligned(as: SIMD4<Float>.self)
                    let wv = UnsafeRawPointer(wts + k).loadUnaligned(as: SIMD4<Float>.self)
                    let prod = lv * wv
                    dirs[Int(oBin[p])] += prod[0]
                    dirsB[Int(oBin[p &+ 1])] += prod[1]
                    dirs[Int(oBin[p &+ 2])] += prod[2]
                    dirsB[Int(oBin[p &+ 3])] += prod[3]
                    k &+= 4
                }
                let p16 = row &+ 16
                dirs[Int(oBin[p16])] += len[p16] * wts[k]
                k &+= 1
            }
            for v in 0..<9 {
                let off = v &* 4
                let a = UnsafeRawPointer(dirs + off).loadUnaligned(as: SIMD4<Float>.self)
                let b = UnsafeRawPointer(dirsB + off).loadUnaligned(as: SIMD4<Float>.self)
                UnsafeMutableRawPointer(dirs + off).storeBytes(of: a + b, as: SIMD4<Float>.self)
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

        @inline(__always)
        private static func add2(_ ptr: UnsafeMutablePointer<Float>, _ b: Int, _ v: SIMD2<Float>) {
            let p = UnsafeMutableRawPointer(ptr + b)
            p.storeBytes(of: p.loadUnaligned(as: SIMD2<Float>.self) + v, as: SIMD2<Float>.self)
        }

        @inline(__always)
        private static func fold9Single(rowHist rh: UnsafePointer<Float>,
                                        out: UnsafeMutablePointer<Float>,
                                        yt: SeparableTap) {
            let w0 = SIMD8<Float>(repeating: yt.weight0)
            let dst0 = out + yt.base0
            if yt.hasSecond {
                let w1 = SIMD8<Float>(repeating: yt.weight1)
                let dst1 = out + yt.base1
                for cell in 0..<4 {
                    let s = rh + cell &* 10
                    var r = UnsafeRawPointer(s).loadUnaligned(as: SIMD8<Float>.self)
                    r[0] += s[8]
                    let off = cell &* 8
                    let c0 = UnsafeRawPointer(dst0 + off).loadUnaligned(as: SIMD8<Float>.self)
                    let c1 = UnsafeRawPointer(dst1 + off).loadUnaligned(as: SIMD8<Float>.self)
                    UnsafeMutableRawPointer(dst0 + off).storeBytes(of: c0 + r * w0, as: SIMD8<Float>.self)
                    UnsafeMutableRawPointer(dst1 + off).storeBytes(of: c1 + r * w1, as: SIMD8<Float>.self)
                }
            } else {
                for cell in 0..<4 {
                    let s = rh + cell &* 10
                    var r = UnsafeRawPointer(s).loadUnaligned(as: SIMD8<Float>.self)
                    r[0] += s[8]
                    let off = cell &* 8
                    let c0 = UnsafeRawPointer(dst0 + off).loadUnaligned(as: SIMD8<Float>.self)
                    UnsafeMutableRawPointer(dst0 + off).storeBytes(of: c0 + r * w0, as: SIMD8<Float>.self)
                }
            }
        }

        @inline(__always)
        private static func fold9Dual(rowHistA rhA: UnsafePointer<Float>,
                                      rowHistB rhB: UnsafePointer<Float>,
                                      out: UnsafeMutablePointer<Float>,
                                      yt: SeparableTap) {
            let w0 = SIMD8<Float>(repeating: yt.weight0)
            let dst0 = out + yt.base0
            if yt.hasSecond {
                let w1 = SIMD8<Float>(repeating: yt.weight1)
                let dst1 = out + yt.base1
                for cell in 0..<4 {
                    let sA = rhA + cell &* 10, sB = rhB + cell &* 10
                    var r = UnsafeRawPointer(sA).loadUnaligned(as: SIMD8<Float>.self)
                        + UnsafeRawPointer(sB).loadUnaligned(as: SIMD8<Float>.self)
                    r[0] += sA[8] + sB[8]
                    let off = cell &* 8
                    let c0 = UnsafeRawPointer(dst0 + off).loadUnaligned(as: SIMD8<Float>.self)
                    let c1 = UnsafeRawPointer(dst1 + off).loadUnaligned(as: SIMD8<Float>.self)
                    UnsafeMutableRawPointer(dst0 + off).storeBytes(of: c0 + r * w0, as: SIMD8<Float>.self)
                    UnsafeMutableRawPointer(dst1 + off).storeBytes(of: c1 + r * w1, as: SIMD8<Float>.self)
                }
            } else {
                for cell in 0..<4 {
                    let sA = rhA + cell &* 10, sB = rhB + cell &* 10
                    var r = UnsafeRawPointer(sA).loadUnaligned(as: SIMD8<Float>.self)
                        + UnsafeRawPointer(sB).loadUnaligned(as: SIMD8<Float>.self)
                    r[0] += sA[8] + sB[8]
                    let off = cell &* 8
                    let c0 = UnsafeRawPointer(dst0 + off).loadUnaligned(as: SIMD8<Float>.self)
                    UnsafeMutableRawPointer(dst0 + off).storeBytes(of: c0 + r * w0, as: SIMD8<Float>.self)
                }
            }
        }

        @inline(__always)
        private static func normalizeDescriptor(_ out: UnsafeMutablePointer<Float>) -> Bool {
            var totalVec = SIMD8<Float>.zero
            for v in 0..<16 {
                totalVec += UnsafeRawPointer(out + v &* 8).loadUnaligned(as: SIMD8<Float>.self)
            }
            let total = totalVec.sum()
            guard total > 0 else { return false }
            let invTotal = SIMD8<Float>(repeating: 1 / total)
            for v in 0..<16 {
                let off = v &* 8
                let val = UnsafeRawPointer(out + off).loadUnaligned(as: SIMD8<Float>.self)
                UnsafeMutableRawPointer(out + off).storeBytes(of: (val * invTotal).squareRoot(), as: SIMD8<Float>.self)
            }
            return true
        }

        static func computeDescriptorUpright(_ index: Int, width w: Int,
                                             bin0: UnsafePointer<UInt8>,
                                             mag01: UnsafePointer<SIMD2<Float>>,
                                             yTaps: UnsafePointer<SeparableTap>,
                                             rowHist rhA: UnsafeMutablePointer<Float>,
                                             out: UnsafeMutablePointer<Float>) -> Bool {
            let z8 = SIMD8<Float>.zero
            for v in 0..<16 { UnsafeMutableRawPointer(out + v &* 8).storeBytes(of: z8, as: SIMD8<Float>.self) }
            let rhB = rhA + 40
            let centerY = index / w, centerX = index &- centerY &* w
            let w0_0 = SceneColorFeatures.xW0_0
            let w0_1 = SceneColorFeatures.xW0_1, w1_1 = SceneColorFeatures.xW1_1
            let w0_2 = SceneColorFeatures.xW0_2, w1_2 = SceneColorFeatures.xW1_2
            let w0_12 = SceneColorFeatures.xW0_12, w1_12 = SceneColorFeatures.xW1_12
            let w0_3 = SceneColorFeatures.xW0_3, w1_3 = SceneColorFeatures.xW1_3
            let w0_4 = SceneColorFeatures.xW0_4

            @inline(__always) func accumSingle(_ p: Int, _ w0v: SIMD4<Float>, _ off: Int) {
                add2(rhA + off, Int(bin0[p]), mag01[p] * w0v[0])
                add2(rhB + off, Int(bin0[p &+ 1]), mag01[p &+ 1] * w0v[1])
                add2(rhA + off, Int(bin0[p &+ 2]), mag01[p &+ 2] * w0v[2])
                add2(rhB + off, Int(bin0[p &+ 3]), mag01[p &+ 3] * w0v[3])
            }
            @inline(__always) func accumPair(_ p: Int, _ w0v: SIMD4<Float>, _ w1v: SIMD4<Float>,
                                             _ off0: Int, _ off1: Int) {
                let b0 = Int(bin0[p]), m0 = mag01[p]
                add2(rhA + off0, b0, m0 * w0v[0]); add2(rhA + off1, b0, m0 * w1v[0])
                let b1 = Int(bin0[p &+ 1]), m1 = mag01[p &+ 1]
                add2(rhB + off0, b1, m1 * w0v[1]); add2(rhB + off1, b1, m1 * w1v[1])
                let b2 = Int(bin0[p &+ 2]), m2 = mag01[p &+ 2]
                add2(rhA + off0, b2, m2 * w0v[2]); add2(rhA + off1, b2, m2 * w1v[2])
                let b3 = Int(bin0[p &+ 3]), m3 = mag01[p &+ 3]
                add2(rhB + off0, b3, m3 * w0v[3]); add2(rhB + off1, b3, m3 * w1v[3])
            }

            for yi in 0..<21 {
                for v in 0..<10 { UnsafeMutableRawPointer(rhA + v &* 8).storeBytes(of: z8, as: SIMD8<Float>.self) }
                let yt = yTaps[yi]
                let rowBase = (centerY &+ yt.coord) &* w &+ centerX
                accumSingle(rowBase &- 10, w0_0, 0)
                accumPair(rowBase &- 6, w0_1, w1_1, 0, 10)
                accumPair(rowBase &- 2, w0_2, w1_2, 10, 20)
                let p12 = rowBase &+ 2
                let b12 = Int(bin0[p12]), m12 = mag01[p12]
                add2(rhA + 10, b12, m12 * w0_12); add2(rhA + 20, b12, m12 * w1_12)
                accumPair(rowBase &+ 3, w0_3, w1_3, 20, 30)
                accumSingle(rowBase &+ 7, w0_4, 30)
                fold9Dual(rowHistA: rhA, rowHistB: rhB, out: out, yt: yt)
            }
            return normalizeDescriptor(out)
        }

        static func computeDescriptorRotated(_ index: Int, width w: Int,
                                             polar: UnsafePointer<SIMD2<Float>>,
                                             angle: Float,
                                             yTaps: UnsafePointer<SeparableTap>,
                                             rowHist rh: UnsafeMutablePointer<Float>,
                                             out: UnsafeMutablePointer<Float>) -> Bool {
            let z8 = SIMD8<Float>.zero
            for v in 0..<16 { UnsafeMutableRawPointer(out + v &* 8).storeBytes(of: z8, as: SIMD8<Float>.self) }
            let centerY = index / w, centerX = index &- centerY &* w
            let a = cos(angle), b = sin(angle)
            let fcx = Float(centerX), fcy = Float(centerY)
            let rawOff = angle * (4 / Float.pi)
            let angleOff = rawOff - 8 * floor(rawOff * 0.125)
            let shift8 = max(8.0 - angleOff, 0.0)
            let vA = SIMD4<Float>(repeating: a), vB = SIMD4<Float>(repeating: b)
            let vW = SIMD4<Int32>(repeating: Int32(w))
            let vShift = SIMD4<Float>(repeating: shift8)
            let v1 = SIMD4<Float>(repeating: 1)
            let v7 = SIMD4<Int32>(repeating: 7)
            let au0 = vA * SIMD4<Float>(-10, -9, -8, -7), bu0 = vB * SIMD4<Float>(-10, -9, -8, -7)
            let au1 = vA * SIMD4<Float>(-6, -5, -4, -3), bu1 = vB * SIMD4<Float>(-6, -5, -4, -3)
            let au2 = vA * SIMD4<Float>(-2, -1, 0, 1), bu2 = vB * SIMD4<Float>(-2, -1, 0, 1)
            let au3 = vA * SIMD4<Float>(3, 4, 5, 6), bu3 = vB * SIMD4<Float>(3, 4, 5, 6)
            let au4 = vA * SIMD4<Float>(7, 8, 9, 10), bu4 = vB * SIMD4<Float>(7, 8, 9, 10)
            let w0_0 = SceneColorFeatures.xW0_0
            let w0_1 = SceneColorFeatures.xW0_1, w1_1 = SceneColorFeatures.xW1_1
            let w0_2 = SceneColorFeatures.xW0_2, w1_2 = SceneColorFeatures.xW1_2
            let w0_12 = SceneColorFeatures.xW0_12, w1_12 = SceneColorFeatures.xW1_12
            let w0_3 = SceneColorFeatures.xW0_3, w1_3 = SceneColorFeatures.xW1_3
            let w0_4 = SceneColorFeatures.xW0_4

            for yi in 0..<21 {
                for v in 0..<5 { UnsafeMutableRawPointer(rh + v &* 8).storeBytes(of: z8, as: SIMD8<Float>.self) }
                let yt = yTaps[yi]
                let v = yt.fcoord
                let bx = fcx - b * v, by = fcy + a * v
                let vBx = SIMD4<Float>(repeating: bx), vBy = SIMD4<Float>(repeating: by)

                @inline(__always) func accumSingle(_ au: SIMD4<Float>, _ bu: SIMD4<Float>, _ w0v: SIMD4<Float>,
                                                   _ dst: UnsafeMutablePointer<Float>) {
                    let rx = simd_int((vBx + au).rounded(.toNearestOrAwayFromZero))
                    let ry = simd_int((vBy + bu).rounded(.toNearestOrAwayFromZero))
                    let idx = ry &* vW &+ rx
                    let p0 = polar[Int(idx[0])], p1 = polar[Int(idx[1])], p2 = polar[Int(idx[2])], p3 = polar[Int(idx[3])]
                    let o = SIMD4<Float>(p0.x, p1.x, p2.x, p3.x) + vShift
                    let fi = simd_int(o)
                    let b0v = fi & v7
                    let t = o - simd_float(fi)
                    let mw = SIMD4<Float>(p0.y, p1.y, p2.y, p3.y) * w0v
                    let m0 = mw * (v1 - t)
                    let m1 = mw * t
                    add2(dst, Int(b0v[0]), SIMD2(m0[0], m1[0]))
                    add2(dst, Int(b0v[1]), SIMD2(m0[1], m1[1]))
                    add2(dst, Int(b0v[2]), SIMD2(m0[2], m1[2]))
                    add2(dst, Int(b0v[3]), SIMD2(m0[3], m1[3]))
                }

                @inline(__always) func accumPair(_ au: SIMD4<Float>, _ bu: SIMD4<Float>,
                                                 _ w0v: SIMD4<Float>, _ w1v: SIMD4<Float>,
                                                 _ d0: UnsafeMutablePointer<Float>, _ d1: UnsafeMutablePointer<Float>) {
                    let rx = simd_int((vBx + au).rounded(.toNearestOrAwayFromZero))
                    let ry = simd_int((vBy + bu).rounded(.toNearestOrAwayFromZero))
                    let idx = ry &* vW &+ rx
                    let p0 = polar[Int(idx[0])], p1 = polar[Int(idx[1])], p2 = polar[Int(idx[2])], p3 = polar[Int(idx[3])]
                    let o = SIMD4<Float>(p0.x, p1.x, p2.x, p3.x) + vShift
                    let fi = simd_int(o)
                    let b0v = fi & v7
                    let t = o - simd_float(fi)
                    let mag = SIMD4<Float>(p0.y, p1.y, p2.y, p3.y)
                    let m0 = mag * (v1 - t)
                    let m1 = mag * t
                    let k0 = Int(b0v[0]), v00 = SIMD2(m0[0], m1[0]); add2(d0, k0, v00 * w0v[0]); add2(d1, k0, v00 * w1v[0])
                    let k1 = Int(b0v[1]), v01 = SIMD2(m0[1], m1[1]); add2(d0, k1, v01 * w0v[1]); add2(d1, k1, v01 * w1v[1])
                    let k2 = Int(b0v[2]), v02 = SIMD2(m0[2], m1[2]); add2(d0, k2, v02 * w0v[2]); add2(d1, k2, v02 * w1v[2])
                    let k3 = Int(b0v[3]), v03 = SIMD2(m0[3], m1[3]); add2(d0, k3, v03 * w0v[3]); add2(d1, k3, v03 * w1v[3])
                }

                accumSingle(au0, bu0, w0_0, rh)
                accumPair(au1, bu1, w0_1, w1_1, rh, rh + 10)
                accumPair(au2, bu2, w0_2, w1_2, rh + 10, rh + 20)
                let p12 = Int((by + b * 2).rounded()) &* w &+ Int((bx + a * 2).rounded())
                let pol12 = polar[p12]
                let o12 = pol12.x + shift8
                let f12 = Int(o12), b12 = f12 & 7
                let t12 = o12 - Float(f12)
                let m12 = SIMD2(pol12.y * (1 - t12), pol12.y * t12)
                add2(rh + 10, b12, m12 * w0_12); add2(rh + 20, b12, m12 * w1_12)
                accumPair(au3, bu3, w0_3, w1_3, rh + 20, rh + 30)
                accumSingle(au4, bu4, w0_4, rh + 30)
                fold9Single(rowHist: rh, out: out, yt: yt)
            }
            return normalizeDescriptor(out)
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

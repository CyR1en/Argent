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
        let angle: [Float]
        let length: [Float]

        init(_ gradients: Gradients) {
            let n = gradients.gx.count
            var angle = [Float](repeating: 0, count: n)
            var length = [Float](repeating: 0, count: n)
            var count = Int32(n)
            gradients.gx.withUnsafeBufferPointer { gx in
                gradients.gy.withUnsafeBufferPointer { gy in
                    angle.withUnsafeMutableBufferPointer { ang in
                        length.withUnsafeMutableBufferPointer { len in
                            vvatan2f(ang.baseAddress!, gy.baseAddress!, gx.baseAddress!, &count)
                            vDSP_vdist(gx.baseAddress!, 1, gy.baseAddress!, 1, len.baseAddress!, 1, vDSP_Length(n))
                        }
                    }
                }
            }
            self.angle = angle
            self.length = length
        }
    }

    private static let orientationWeights: [Float] = (-8...8).flatMap { y in (-8...8).map { x in exp(-Float(x * x + y * y) / 32) } }

    private struct DescriptorTap {
        struct Cell { var base: Int; var weight: Float }
        let x: Int, y: Int
        let u: Float, v: Float
        let count: Int
        let cells: (Cell, Cell, Cell, Cell)

        @inline(__always)
        func cell(_ c: Int) -> Cell {
            switch c {
            case 0: cells.0
            case 1: cells.1
            case 2: cells.2
            default: cells.3
            }
        }
    }

    private static let descriptorTaps: [DescriptorTap] = (-10...10).flatMap { y in
        (-10...10).map { x in
            let u = Float(x), v = Float(y)
            let gauss = exp(-Float(x * x + y * y) / 128)
            let cellX = u / 4.5 + 1.5, cellY = v / 4.5 + 1.5
            let x0 = Int(floor(cellX)), y0 = Int(floor(cellY))
            var cells: [DescriptorTap.Cell] = []
            for cy in y0...(y0 + 1) where (0..<4).contains(cy) {
                for cx in x0...(x0 + 1) where (0..<4).contains(cx) {
                    let wx = 1 - abs(Float(cx) - cellX), wy = 1 - abs(Float(cy) - cellY)
                    cells.append(.init(base: (cy * 4 + cx) * 8, weight: gauss * wx * wy))
                }
            }
            let count = cells.count
            while cells.count < 4 { cells.append(.init(base: 0, weight: 0)) }
            return DescriptorTap(x: x, y: y, u: u, v: v, count: count,
                                 cells: (cells[0], cells[1], cells[2], cells[3]))
        }
    }

    private struct Level {
        let width: Int
        let height: Int
        let light: [Float]

        func smaller(by factor: Float) -> Self {
            let w = Int(Float(width) * factor), h = Int(Float(height) * factor)
            var input = light
            var blurred = [Float](repeating: 0, count: light.count)
            var output = [Float](repeating: 0, count: w * h)
            input.withUnsafeMutableBufferPointer { source in
                blurred.withUnsafeMutableBufferPointer { intermediate in
                    output.withUnsafeMutableBufferPointer { target in
                        var src = vImage_Buffer(data: source.baseAddress, height: UInt(height), width: UInt(width), rowBytes: width * 4)
                        var smooth = vImage_Buffer(data: intermediate.baseAddress, height: UInt(height), width: UInt(width), rowBytes: width * 4)
                        var dst = vImage_Buffer(data: target.baseAddress, height: UInt(h), width: UInt(w), rowBytes: w * 4)
                        let kernel: [Float] = [
                            1 / 16, 2 / 16, 1 / 16,
                            2 / 16, 4 / 16, 2 / 16,
                            1 / 16, 2 / 16, 1 / 16,
                        ]
                        vImageConvolve_PlanarF(&src, &smooth, nil, 0, 0, kernel, 3, 3, 0, vImage_Flags(kvImageEdgeExtend))
                        vImageScale_PlanarF(&smooth, &dst, nil, vImage_Flags(kvImageNoFlags))
                    }
                }
            }
            return Self(width: w, height: h, light: output)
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
                        for y in 1..<(h - 1) {
                            let row = y &* w
                            for x in 1..<(w - 1) {
                                let i = row &+ x
                                ox[i] = l[i &+ 1] - l[i &- 1]
                                oy[i] = l[i &+ w] - l[i &- w]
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
            var responses = [Float](repeating: 0, count: n)
            var candidates: [Int] = []
            withUnsafeTemporaryAllocation(of: SIMD3<Float>.self, capacity: w * 2) { rowBuf in
                rowBuf.initialize(repeating: .zero)
                let previous = rowBuf.baseAddress!, current = previous + w
                gradients.gx.withUnsafeBufferPointer { gxBuf in
                    gradients.gy.withUnsafeBufferPointer { gyBuf in
                        responses.withUnsafeMutableBufferPointer { resBuf in
                            let gx = gxBuf.baseAddress!, gy = gyBuf.baseAddress!, res = resBuf.baseAddress!
                            @inline(__always) func t(_ idx: Int) -> SIMD3<Float> {
                                let x = gx[idx], y = gy[idx]
                                return SIMD3(x * x, y * y, x * y)
                            }
                            for y in 16..<(h - 16) {
                                let row = y &* w
                                let startX = 17
                                var l = t(row &+ startX &- 1), m = t(row &+ startX)
                                if y >= 18 {
                                    let outRow = row &- w
                                    for x in startX..<(w - 17) {
                                        let r = t(row &+ x &+ 1)
                                        let next = l + 2 * m + r
                                        let cov = (previous[x] + 2 * current[x] + next) * 0.0625
                                        let trace = cov.x + cov.y
                                        res[outRow &+ x] = cov.x * cov.y - cov.z * cov.z - 0.05 * trace * trace
                                        previous[x] = current[x]
                                        current[x] = next
                                        l = m; m = r
                                    }
                                } else {
                                    for x in startX..<(w - 17) {
                                        let r = t(row &+ x &+ 1)
                                        let next = l + 2 * m + r
                                        previous[x] = current[x]
                                        current[x] = next
                                        l = m; m = r
                                    }
                                }
                            }
                            for y in 18..<(h - 18) {
                                let row = y &* w
                                for x in 18..<(w - 18) {
                                    let i = row &+ x, response = res[i]
                                    if response > 0.00002,
                                       response > res[i &- 1], response > res[i &+ 1],
                                       response > res[i &- w], response > res[i &+ w],
                                       response > res[i &- w &- 1], response > res[i &- w &+ 1],
                                       response > res[i &+ w &- 1], response > res[i &+ w &+ 1] {
                                        candidates.append(i)
                                    }
                                }
                            }
                        }
                    }
                }
            }
            candidates.sort { responses[$0] > responses[$1] }
            var chosen: [Int] = []
            chosen.reserveCapacity(min(limit, candidates.count))
            withUnsafeTemporaryAllocation(of: UInt8.self, capacity: n) { occBuf in
                occBuf.initialize(repeating: 0)
                let occ = occBuf.baseAddress!
                withUnsafeTemporaryAllocation(of: Int.self, capacity: 48) { gridBuf in
                    gridBuf.initialize(repeating: 0)
                    let grid = gridBuf.baseAddress!
                    for i in candidates where occ[i] == 0 {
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
            let twoPi = 2 * Float.pi
            let w = width
            return withUnsafeTemporaryAllocation(of: Float.self, capacity: 36) { dirBuf in
                dirBuf.initialize(repeating: 0)
                let dirs = dirBuf.baseAddress!
                polar.angle.withUnsafeBufferPointer { angleBuf in
                    polar.length.withUnsafeBufferPointer { lengthBuf in
                        SceneColorFeatures.orientationWeights.withUnsafeBufferPointer { weightBuf in
                            let ang = angleBuf.baseAddress!, len = lengthBuf.baseAddress!, wts = weightBuf.baseAddress!
                            var k = 0
                            for y in -8...8 {
                                let row = index &+ y &* w
                                for x in -8...8 {
                                    let p = row &+ x
                                    var bin = Int((ang[p] + twoPi) / binSize)
                                    if bin >= 36 { bin %= 36 }
                                    dirs[bin] += len[p] * wts[k]
                                    k &+= 1
                                }
                            }
                        }
                    }
                }
                var bestPeak = 0
                var bestVal: Float = -Float.infinity
                var smoothPrev: Float = 0, smoothPeak: Float = 0, smoothNext: Float = 0
                return withUnsafeTemporaryAllocation(of: Float.self, capacity: 36) { smBuf in
                    let sm = smBuf.baseAddress!
                    for i in 0..<36 {
                        let prev = i == 0 ? 35 : i &- 1
                        let next = i == 35 ? 0 : i &+ 1
                        let v = dirs[prev] + 2 * dirs[i] + dirs[next]
                        sm[i] = v
                        if v > bestVal { bestVal = v; bestPeak = i }
                    }
                    guard bestVal > 0 else { return nil }
                    smoothPrev = sm[bestPeak == 0 ? 35 : bestPeak &- 1]
                    smoothPeak = bestVal
                    smoothNext = sm[bestPeak == 35 ? 0 : bestPeak &+ 1]
                    let curvature = smoothPrev - 2 * smoothPeak + smoothNext
                    let fraction = curvature == 0 ? 0 : 0.5 * (smoothPrev - smoothNext) / curvature
                    return (Float(bestPeak) + 0.5 + fraction) * binSize
                }
            }
        }

        func descriptor(_ index: Int, polar: Polar, angle: Float, into result: inout [Float]) -> Bool {
            let centerX = index % width, centerY = index / width
            let w = width
            let scaleBin: Float = 4 / Float.pi
            return polar.angle.withUnsafeBufferPointer { angleBuf in
                polar.length.withUnsafeBufferPointer { lengthBuf in
                    SceneColorFeatures.descriptorTaps.withUnsafeBufferPointer { tapBuf in
                        result.withUnsafeMutableBufferPointer { resBuf in
                            resBuf.update(repeating: 0)
                            let gradAngle = angleBuf.baseAddress!, len = lengthBuf.baseAddress!
                            let taps = tapBuf.baseAddress!, tapCount = tapBuf.count
                            let out = resBuf.baseAddress!
                            if angle == 0 {
                                for ti in 0..<tapCount {
                                    let tap = taps[ti]
                                    let p = (centerY &+ tap.y) &* w &+ centerX &+ tap.x
                                    var orientation = gradAngle[p] * scaleBin
                                    if orientation < 0 { orientation += 8 }
                                    if orientation >= 8 { orientation -= 8 }
                                    let orientationBin = Int(orientation) & 7
                                    let nextBin = (orientationBin &+ 1) & 7
                                    let t = orientation - Float(orientationBin)
                                    let oneT = 1 - t
                                    let mag = len[p]
                                    let c0 = tap.cells.0
                                    let v0 = mag * c0.weight
                                    out[c0.base &+ orientationBin] += v0 * oneT
                                    out[c0.base &+ nextBin] += v0 * t
                                    if tap.count > 1 {
                                        let c1 = tap.cells.1
                                        let v1 = mag * c1.weight
                                        out[c1.base &+ orientationBin] += v1 * oneT
                                        out[c1.base &+ nextBin] += v1 * t
                                        if tap.count > 2 {
                                            let c2 = tap.cells.2
                                            let v2 = mag * c2.weight
                                            out[c2.base &+ orientationBin] += v2 * oneT
                                            out[c2.base &+ nextBin] += v2 * t
                                            if tap.count > 3 {
                                                let c3 = tap.cells.3
                                                let v3 = mag * c3.weight
                                                out[c3.base &+ orientationBin] += v3 * oneT
                                                out[c3.base &+ nextBin] += v3 * t
                                            }
                                        }
                                    }
                                }
                            } else {
                                let a = cos(angle), b = sin(angle)
                                let fcx = Float(centerX), fcy = Float(centerY)
                                for ti in 0..<tapCount {
                                    let tap = taps[ti]
                                    let u = tap.u, v = tap.v
                                    let rx = fcx + a * u - b * v, ry = fcy + b * u + a * v
                                    let p = Int(ry.rounded()) &* w &+ Int(rx.rounded())
                                    var orientation = (gradAngle[p] - angle) * scaleBin
                                    orientation -= 8 * floor(orientation * 0.125)
                                    if orientation >= 8 { orientation -= 8 }
                                    let orientationBin = Int(orientation) & 7
                                    let nextBin = (orientationBin &+ 1) & 7
                                    let t = orientation - Float(orientationBin)
                                    let oneT = 1 - t
                                    let mag = len[p]
                                    let c0 = tap.cells.0
                                    let v0 = mag * c0.weight
                                    out[c0.base &+ orientationBin] += v0 * oneT
                                    out[c0.base &+ nextBin] += v0 * t
                                    if tap.count > 1 {
                                        let c1 = tap.cells.1
                                        let v1 = mag * c1.weight
                                        out[c1.base &+ orientationBin] += v1 * oneT
                                        out[c1.base &+ nextBin] += v1 * t
                                        if tap.count > 2 {
                                            let c2 = tap.cells.2
                                            let v2 = mag * c2.weight
                                            out[c2.base &+ orientationBin] += v2 * oneT
                                            out[c2.base &+ nextBin] += v2 * t
                                            if tap.count > 3 {
                                                let c3 = tap.cells.3
                                                let v3 = mag * c3.weight
                                                out[c3.base &+ orientationBin] += v3 * oneT
                                                out[c3.base &+ nextBin] += v3 * t
                                            }
                                        }
                                    }
                                }
                            }
                            var total: Float = 0
                            for i in 0..<resBuf.count { total += out[i] }
                            guard total > 0 else { return false }
                            for i in 0..<resBuf.count { out[i] = (out[i] / total).squareRoot() }
                            return true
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

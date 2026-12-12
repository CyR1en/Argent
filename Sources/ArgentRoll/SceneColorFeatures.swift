import Accelerate
import ArgentCore
import Foundation
import simd

/// Texture matching works on log luminance so that a change in exposure adds a constant.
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

/// Multi-scale Harris corners described by oriented, Hellinger-normalized gradient histograms.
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

    /// Sequence rescue shares the feature extractor with bracket registration. At 240 px the
    /// four octave-spaced levels cover 1…4×; their budgets sum to 256 points.
    init(sequence raster: SequenceRaster) {
        self.init(levels: Level(width: raster.width, height: raster.height, light: raster.light),
                  minimumSide: 38, limits: [128, 64, 40, 24], shrink: 0.63, gridLimit: 4)
    }

    var descriptorBytes: Int { (oriented.capacity + upright.capacity) * MemoryLayout<Float>.stride }

    private init(level base: Level, minimumSide: Int, limits: [Int], shrink: Float = 0.8, gridLimit: Int = 15, stopped: () -> Bool) {
        // A progressive pyramid keeps features attached to comparable image structure at a new zoom.
        var level = base
        var rotated = [Float](repeating: 0, count: Self.bins), fixed = rotated
        for (index, limit) in limits.enumerated() {
            if stopped() { return }
            if index > 0 { level = level.smaller(by: shrink) }
            guard min(level.width, level.height) >= minimumSide else { break }
            let pixelScale = SIMD2(Float(base.width) / Float(level.width), Float(base.height) / Float(level.height))
            let gradients = level.gradients()
            let corners = level.corners(gradients, limit: limit, gridLimit: gridLimit)
            guard !corners.isEmpty else { continue }
            // Every pixel's gradient direction and length, read by each corner's histograms around it.
            let polar = Polar(gradients)
            for corner in corners {
                if stopped() { return }
                guard let angle = level.orientation(corner, polar: polar),
                      level.descriptor(corner, polar: polar, angle: angle, into: &rotated),
                      level.descriptor(corner, polar: polar, angle: 0, into: &fixed) else { continue }
                points.append(Point(position: (SIMD2(Float(corner % level.width), Float(corner / level.width))
                    + SIMD2(repeating: 0.5)) * pixelScale - SIMD2(repeating: 0.5)))
                oriented += rotated
                upright += fixed
            }
        }
    }

    /// What `init(level:...)` makes, unstopped, the same points and descriptors in the same order, worked side by side:
    /// the pyramid first, then each level's corners and gradient directions at once, then every corner's orientation
    /// and descriptors, each corner on its own. They are appended as that loop appends them.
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

    /// The mutual matches of the oriented descriptors, then of the upright ones. Each set's scores are made once and read by
    /// both its scans, as one loop read them; the two products, then the four scans, each set's nearest both ways, are
    /// independent, so a large enough pair runs them at once; each scan takes its offers in the same order either way.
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

    /// Scan `job` of a set's `scores`: its descriptors' nearest targets when `job` is even, else its targets' nearest
    /// descriptors.
    private static func nearest(_ job: Int, scores: [Float], m: Int, n: Int, points: [Point], targets: [Point])
        -> [Nearest] {
        job % 2 == 0 ? forwardNearest(scores, m: m, n: n, targets: targets)
            : backwardNearest(scores, m: m, n: n, points: points)
    }

    /// Every descriptor's score against every target, row by row.
    private static func scores(_ descriptors: [Float], against targets: [Float], m: Int, n: Int) -> [Float] {
        let k = Self.bins
        var scores = [Float](repeating: 0, count: m * n)
        var transposed = [Float](repeating: 0, count: n * k)
        vDSP_mtrans(targets, 1, &transposed, 1, vDSP_Length(k), vDSP_Length(n))
        vDSP_mmul(descriptors, 1, transposed, 1, &scores, 1, vDSP_Length(m), vDSP_Length(n), vDSP_Length(k))
        return scores
    }

    /// The distance of a score, `max(0, 1 - score)`, eight at a time: `max(0, raw)` is `raw >= 0 ? raw : 0`.
    @inline(__always)
    private static func distances(_ scores: UnsafePointer<Float>) -> SIMD8<Float> {
        let raw = 1 - UnsafeRawPointer(scores).loadUnaligned(as: SIMD8<Float>.self)
        return SIMD8<Float>.zero.replacing(with: raw, where: raw .>= 0)
    }

    /// The lanes of `mask` as the bits of an integer, the first lane lowest.
    @inline(__always)
    private static func bits(_ mask: SIMDMask<SIMD8<Int32>>) -> Int32 {
        SIMD8<Int32>.zero.replacing(with: SIMD8<Int32>(1, 2, 4, 8, 16, 32, 64, 128), where: mask).wrappedSum()
    }

    // Each `Nearest` takes its offers in the order of the scan, and one at or past its `second` changes nothing, so
    // eight distances are compared with the seconds first and only those that can count are offered, in order. A
    // second only falls, so a distance at or past it when its eight are compared never counts later.

    /// Each descriptor's nearest targets, offered along its row.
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

    /// Each target's nearest descriptors, offered down its column, the rows taken in order.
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

        /// A value at or past `second` changes neither, as `distance` never passes `second`.
        @inline(__always)
        mutating func offer(_ next: Int, _ value: Float, points: UnsafeBufferPointer<Point>) {
            guard value < second else { return }
            // Other scales of the same physical corner are not independent alternatives.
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

    /// Each pixel's gradient direction, `atan2(g.y, g.x)`, and length.
    private struct Polar {
        let angle: [Float]
        let length: [Float]

        init(_ gradients: [SIMD2<Float>]) {
            angle = gradients.map { atan2($0.y, $0.x) }
            length = gradients.map { simd_length($0) }
        }
    }

    /// The orientation histogram's weight of each tap, rows from -8 to 8 and in each the columns.
    private static let orientationWeights: [Float] = (-8...8).flatMap { y in (-8...8).map { x in exp(-Float(x * x + y * y) / 32) } }

    /// A descriptor tap, rows from -10 to 10 and in each the columns: its offset, its weight, and the cells it votes
    /// in with each one's two shares, in the order the histogram adds them.
    private struct DescriptorTap {
        struct Cell { var base: Int; var x: Float; var y: Float }
        let x: Int, y: Int
        let u: Float, v: Float
        let gauss: Float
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
            let cellX = u / 4.5 + 1.5, cellY = v / 4.5 + 1.5
            let x0 = Int(floor(cellX)), y0 = Int(floor(cellY))
            var cells: [DescriptorTap.Cell] = []
            for cy in y0...(y0 + 1) where (0..<4).contains(cy) {
                for cx in x0...(x0 + 1) where (0..<4).contains(cx) {
                    cells.append(.init(base: (cy * 4 + cx) * 8, x: 1 - abs(Float(cx) - cellX), y: 1 - abs(Float(cy) - cellY)))
                }
            }
            let count = cells.count
            while cells.count < 4 { cells.append(.init(base: 0, x: 0, y: 0)) }
            return DescriptorTap(x: x, y: y, u: u, v: v, gauss: exp(-Float(x * x + y * y) / 128), count: count,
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
                            1, 2, 1,
                            2, 4, 2,
                            1, 2, 1,
                        ].map { $0 / 16 }
                        vImageConvolve_PlanarF(&src, &smooth, nil, 0, 0, kernel, 3, 3, 0, vImage_Flags(kvImageEdgeExtend))
                        vImageScale_PlanarF(&smooth, &dst, nil, vImage_Flags(kvImageNoFlags))
                    }
                }
            }
            return Self(width: w, height: h, light: output)
        }

        func gradients() -> [SIMD2<Float>] {
            var values = [SIMD2<Float>](repeating: .zero, count: light.count)
            for y in 1..<(height - 1) {
                for x in 1..<(width - 1) {
                    let i = y * width + x
                    values[i] = SIMD2(light[i + 1] - light[i - 1], light[i + width] - light[i - width])
                }
            }
            return values
        }

        func corners(_ gradients: [SIMD2<Float>], limit: Int, gridLimit: Int) -> [Int] {
            // Corners start 18 pixels in. Their neighbors need responses from 17 in, and
            // each response needs three tensor rows. Keep just the two preceding rows.
            var previous = [SIMD3<Float>](repeating: .zero, count: width)
            var current = previous
            var responses = [Float](repeating: 0, count: light.count)
            for y in 16..<(height - 16) {
                for x in 17..<(width - 17) {
                    let i = y * width + x
                    let l = tensor(gradients[i - 1]), m = tensor(gradients[i]), r = tensor(gradients[i + 1])
                    let next = l + 2 * m + r
                    if y >= 18 {
                        let cov = (previous[x] + 2 * current[x] + next) / 16
                        let trace = cov.x + cov.y
                        responses[i - width] = cov.x * cov.y - cov.z * cov.z - 0.05 * trace * trace
                    }
                    previous[x] = current[x]
                    current[x] = next
                }
            }
            var candidates: [Int] = []
            for y in 18..<(height - 18) {
                for x in 18..<(width - 18) {
                    let i = y * width + x, response = responses[i]
                    if response > 0.00002,
                       response > responses[i - 1], response > responses[i + 1],
                       response > responses[i - width], response > responses[i + width],
                       response > responses[i - width - 1], response > responses[i - width + 1],
                       response > responses[i + width - 1], response > responses[i + width + 1] {
                        candidates.append(i)
                    }
                }
            }
            candidates.sort { responses[$0] > responses[$1] }
            var occupied = [Bool](repeating: false, count: light.count)
            var grid = [Int](repeating: 0, count: 48)
            var chosen: [Int] = []
            for i in candidates where !occupied[i] {
                let x = i % width, y = i / width
                let cell = (y * 6 / height) * 8 + x * 8 / width
                guard grid[cell] < gridLimit else { continue }
                grid[cell] += 1
                for row in (y - 5)...(y + 5) {
                    for column in (x - 5)...(x + 5) { occupied[row * width + column] = true }
                }
                chosen.append(i)
                if chosen.count == limit { break }
            }
            return chosen
        }

        private func tensor(_ g: SIMD2<Float>) -> SIMD3<Float> { SIMD3(g.x * g.x, g.y * g.y, g.x * g.y) }

        func orientation(_ index: Int, polar: Polar) -> Float? {
            let binSize = 2 * Float.pi / 36
            var directions = [Float](repeating: 0, count: 36)
            polar.angle.withUnsafeBufferPointer { angle in
                polar.length.withUnsafeBufferPointer { length in
                    SceneColorFeatures.orientationWeights.withUnsafeBufferPointer { weights in
                        var k = 0
                        for y in -8...8 {
                            for x in -8...8 {
                                let p = index + y * width + x
                                let bin = Int((angle[p] + 2 * Float.pi) / binSize) % 36
                                directions[bin] += length[p] * weights[k]
                                k += 1
                            }
                        }
                    }
                }
            }
            let smooth = directions.indices.map { i in
                directions[(i + 35) % 36] + 2 * directions[i] + directions[(i + 1) % 36]
            }
            guard let peak = smooth.indices.max(by: { smooth[$0] < smooth[$1] }), smooth[peak] > 0 else { return nil }
            let left = smooth[(peak + 35) % 36], middle = smooth[peak], right = smooth[(peak + 1) % 36]
            let curvature = left - 2 * middle + right
            let fraction = curvature == 0 ? 0 : 0.5 * (left - right) / curvature
            return (Float(peak) + 0.5 + fraction) * binSize
        }

        /// The corner's histogram turned by `angle` into `result`, `false` where it is empty. Upright, each tap reads
        /// the pixel it lies on, as turning by 0 lands it there.
        func descriptor(_ index: Int, polar: Polar, angle: Float, into result: inout [Float]) -> Bool {
            let centerX = index % width, centerY = index / width
            let a = cos(angle), b = sin(angle)
            let upright = angle == 0
            return polar.angle.withUnsafeBufferPointer { gradientAngle in
                polar.length.withUnsafeBufferPointer { length in
                    SceneColorFeatures.descriptorTaps.withUnsafeBufferPointer { taps in
                        result.withUnsafeMutableBufferPointer { result in
                            result.update(repeating: 0)
                            for tap in taps {
                                let p: Int
                                if upright {
                                    p = (centerY + tap.y) * width + centerX + tap.x
                                } else {
                                    let u = tap.u, v = tap.v
                                    let rx = Float(centerX) + a * u - b * v, ry = Float(centerY) + b * u + a * v
                                    p = Int(ry.rounded()) * width + Int(rx.rounded())
                                }
                                var orientation = (gradientAngle[p] - angle) * (4 / Float.pi)
                                orientation.formTruncatingRemainder(dividingBy: 8)
                                if orientation < 0 { orientation += 8 }
                                let orientationBin = Int(orientation) % 8, nextBin = (orientationBin + 1) % 8
                                let t = orientation - floor(orientation)
                                let weight = length[p] * tap.gauss
                                for c in 0..<tap.count {
                                    let cell = tap.cell(c)
                                    let vote = weight * cell.x * cell.y
                                    result[cell.base + orientationBin] += vote * (1 - t)
                                    result[cell.base + nextBin] += vote * t
                                }
                            }
                            var total: Float = 0
                            for value in result { total += value }
                            guard total > 0 else { return false }
                            for i in result.indices { result[i] = sqrt(result[i] / total) }
                            return true
                        }
                    }
                }
            }
        }
    }
}

/// Geometry only. All illumination and color evidence comes from fixed-neutral linear RAW cells.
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

    /// Sample the wide view at the tighter one's angular scale before extracting
    /// descriptors. Pixel centers are integral in both feature and registration coordinates.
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

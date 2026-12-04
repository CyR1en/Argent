import ArgentCore
import Foundation
import simd

enum SceneColorRegistration {
    enum Layer: String, Encodable, Sendable {
        case person, background
    }

    struct Surface: Encodable, Sendable {
        let a: SIMD2<Float>
        let b: SIMD2<Float>
        let cellA: Int
        let cellB: Int
        let layer: Layer
        let correlation: Float
        let rgbA: SIMD3<Float>
        let rgbB: SIMD3<Float>
        let chromaA: SIMD2<Float>
        let chromaB: SIMD2<Float>
        let exposure: Float

        var change: SIMD2<Float> { chromaB - chromaA }

        var material: Int {
            let average = (chromaA + chromaB) * 0.5
            guard simd_length(average) >= 6 else { return 0 }
            return 1 + Int((atan2(average.y, average.x) + .pi) * (2 / .pi))
        }

        func isNear(_ other: Self, in a: SceneColorRaster, _ b: SceneColorRaster) -> Bool {
            simd_distance(a.normalized(self.a), a.normalized(other.a)) < 0.018
                || simd_distance(b.normalized(self.b), b.normalized(other.b)) < 0.018
        }
    }

    struct Evidence: Encodable, Sendable {
        let mutual: Int
        let geometric: Int
        let surfaces: [Surface]
        let confidence: Float
        let correlation: Float
        let exposureResidual: Float?
        let exposureSpread: Float?
        let chromaShift: Float?
        let chromaSpread: Float?
        let regionalChromaShift: Float?
        let regionalExposureShift: Float?
        let status: String
        var setting: Setting? = nil

        var verifiesScene: Bool { status == "verified" && confidence >= SceneColor.minimumConfidence }
        var authorizesMaterialPrint: Bool { verifiesScene && setting?.isVerified == true }
    }

    struct Setting: Encodable, Sendable {
        let anchors: Int
        var inliers = 0
        var comparableTiles = 0
        var matchingTiles = 0
        var span: Float = 0
        var cells = 0
        var comparablePerimeter = 0
        var matchingPerimeter = 0
        var requiresPerimeter = false
        var overlap: BackdropOverlap? = nil

        var isVerified: Bool {
            inliers >= 3 && matchingTiles >= 6 && matchingTiles * 2 >= comparableTiles
                && span >= 0.22 && cells >= 5
                && (!requiresPerimeter || (matchingPerimeter >= 5 && matchingPerimeter * 3 >= comparablePerimeter * 2))
        }
    }

    static func coarseSupport(_ a: SceneColorFeatures, _ b: SceneColorFeatures, side: Int,
                              stopped: () -> Bool) -> Int {
        let matches = a.matches(b, ratio: 0.88)
        return geometry(matches, radius: 0.23 * Float(side), stopped: stopped).count
    }

    static func match(_ a: SceneColorRaster, featuresA: SceneColorFeatures, _ b: SceneColorRaster,
                      featuresB: SceneColorFeatures, exposure: Float, checkBackdropOverlap: Bool = false,
                      stopped: () -> Bool) -> Evidence? {
        let matches = featuresA.matches(featuresB)
        let links = geometry(matches, radius: 0.13 * Float(max(a.width, a.height)), stopped: stopped)
        guard !stopped() else { return nil }
        // A corner often straddles two materials. Off-center windows let the
        // same local transform verify the surfaces on either side of it.
        let offsets: [SIMD2<Float>] = [
            .zero, .init(12, 0), .init(-12, 0), .init(0, 12), .init(0, -12),
            .init(24, 0), .init(-24, 0), .init(0, 24), .init(0, -24),
            .init(16, 16), .init(-16, 16), .init(16, -16), .init(-16, -16),
        ]
        var candidates: [Surface] = []
        for (match, model) in links {
            if stopped() { return nil }
            for offset in offsets {
                let point = match.a.position + offset
                if let surface = verify(a, b, at: point, match: match, model: model) {
                    candidates.append(surface)
                }
            }
        }
        candidates.sort { $0.correlation > $1.correlation }
        var surfaces: [Surface] = []
        var countsA: [Int: Int] = [:], countsB: [Int: Int] = [:]
        // Keep each occupied cell of each layer represented. A global cap sorted by
        // correlation can discard relit areas in favor of a more sharply matched background.
        for candidate in candidates {
            let layerOffset = candidate.layer == .person ? 30 : 0
            let keyA = layerOffset + candidate.cellA, keyB = layerOffset + candidate.cellB
            guard countsA[keyA, default: 0] < 3, countsB[keyB, default: 0] < 3,
                  !surfaces.contains(where: { candidate.isNear($0, in: a, b) }) else { continue }
            surfaces.append(candidate)
            countsA[keyA, default: 0] += 1
            countsB[keyB, default: 0] += 1
        }
        var evidence = assess(surfaces, mutual: matches.count, geometric: links.count, exposure: exposure,
                              personPresent: a.hasPerson || b.hasPerson, maskKnown: a.person != nil && b.person != nil)
        // The setting check can use structured highlights as geometric anchors even
        // when clipping excludes them from the light and color measurements.
        evidence.setting = verifySetting(a, b, matches: links.map(\.0), checkBackdropOverlap: checkBackdropOverlap,
                                         stopped: stopped)
        return stopped() ? nil : evidence
    }

    static func assess(_ surfaces: [Surface], mutual: Int, geometric: Int, exposure: Float,
                       personPresent: Bool, maskKnown: Bool) -> Evidence {
        let person = surfaces.filter { $0.layer == .person }
        let background = surfaces.filter { $0.layer == .background }
        let count = surfaces.count
        let cells = min(Set(surfaces.map(\.cellA)).count, Set(surfaces.map(\.cellB)).count)
        let correlation = count == 0 ? 0 : median(surfaces.map(\.correlation))
        let support = min(1, Float(count) / 12) * min(1, Float(cells) / 5)
        let confidence = support * correlation * min(1, Float(geometric) / 12)
        func result(_ status: String, _ metrics: LightMetrics? = nil) -> Evidence {
            Evidence(mutual: mutual, geometric: geometric, surfaces: surfaces,
                     confidence: confidence, correlation: correlation,
                     exposureResidual: metrics?.exposureResidual, exposureSpread: metrics?.exposureSpread,
                     chromaShift: metrics?.chromaShift, chromaSpread: metrics?.chromaSpread,
                     regionalChromaShift: metrics?.regionalChromaShift, regionalExposureShift: metrics?.regionalExposureShift,
                     status: status)
        }
        guard count >= 8, cells >= 4, Set(surfaces.map(\.material)).count >= 2,
              correlation >= SceneColor.minimumCorrelation, maskKnown,
              !personPresent || (Set(person.map(\.cellA)).count >= 2 && person.count >= 3 && background.count >= 3)
        else { return result("insufficient-local-correspondence") }

        let changes = surfaces.map(\.change)
        let chroma = center(changes)
        // Give foreground and background equal influence on the exposure estimate.
        // The number of corners on either plane depends on texture and on the crop.
        let light = personPresent ? (median(person.map(\.exposure)) + median(background.map(\.exposure))) * 0.5
            : median(surfaces.map(\.exposure))
        let groups: [[[Surface]]] = [
            [person, background],
            Array(Dictionary(grouping: surfaces, by: \.material).values),
            Array(Dictionary(grouping: surfaces) { $0.cellA / 18 * 2 + $0.cellA % 6 / 3 }.values),
            Array(Dictionary(grouping: surfaces) { $0.cellB / 18 * 2 + $0.cellB % 6 / 3 }.values),
            Array(Dictionary(grouping: person, by: \.cellA).values),
            Array(Dictionary(grouping: person, by: \.cellB).values),
            Array(Dictionary(grouping: background, by: \.cellA).values),
            Array(Dictionary(grouping: background, by: \.cellB).values),
        ]
        var regionalChroma: Float = 0, regionalLight: Float = 0
        for partition in groups {
            let comparable = partition.filter { $0.count >= 3 }
            let chromaCenters = comparable.map { center($0.map(\.change)) }
            for neighborhood in comparable {
                regionalLight = max(regionalLight, abs(median(neighborhood.map(\.exposure)) - light))
            }
            for i in comparable.indices {
                for j in (i + 1)..<comparable.count {
                    regionalChroma = max(regionalChroma, simd_distance(chromaCenters[i], chromaCenters[j]))
                }
            }
        }
        let metrics = LightMetrics(
            chromaShift: simd_length(chroma), chromaSpread: percentile(changes.map { simd_distance($0, chroma) }, at: 0.8) ?? .infinity,
            regionalChromaShift: regionalChroma, exposureResidual: light - exposure,
            exposureSpread: percentile(surfaces.map { abs($0.exposure - light) }, at: 0.8) ?? .infinity, regionalExposureShift: regionalLight)
        guard metrics.chromaShift <= 8, metrics.chromaSpread <= 5, metrics.regionalChromaShift <= 5 else {
            return result("inconsistent-scene-color", metrics)
        }
        guard abs(metrics.exposureResidual) <= 0.65, metrics.exposureSpread <= 0.65,
              metrics.regionalExposureShift <= 0.65 else { return result("inconsistent-scene-exposure", metrics) }
        return result(confidence >= SceneColor.minimumConfidence ? "verified" : "uncertain-alignment", metrics)
    }

    private struct LightMetrics {
        let chromaShift: Float
        let chromaSpread: Float
        let regionalChromaShift: Float
        let exposureResidual: Float
        let exposureSpread: Float
        let regionalExposureShift: Float
    }

    private struct Similarity {
        let rotation: SIMD2<Float>
        let translation: SIMD2<Float>

        var scale: Float { simd_length(rotation) }

        func vector(_ p: SIMD2<Float>) -> SIMD2<Float> {
            SIMD2(rotation.x * p.x - rotation.y * p.y, rotation.y * p.x + rotation.x * p.y)
        }

        func point(_ p: SIMD2<Float>) -> SIMD2<Float> { vector(p) + translation }

        init?(_ matches: [SceneColorFeatures.Match]) {
            let n = Float(matches.count)
            let a = matches.reduce(SIMD2<Float>.zero) { $0 + $1.a.position } / n
            let b = matches.reduce(SIMD2<Float>.zero) { $0 + $1.b.position } / n
            var dot: Float = 0, cross: Float = 0, energy: Float = 0
            for match in matches {
                let p = match.a.position - a, q = match.b.position - b
                dot += simd_dot(p, q)
                cross += p.x * q.y - p.y * q.x
                energy += simd_length_squared(p)
            }
            guard energy > 32 else { return nil }
            let r = SIMD2(dot, cross) / energy
            guard (0.48...2.15).contains(simd_length(r)) else { return nil }
            rotation = r
            translation = b - SIMD2(r.x * a.x - r.y * a.y, r.y * a.x + r.x * a.y)
        }
    }

    private static func verifySetting(_ a: SceneColorRaster, _ b: SceneColorRaster, matches: [SceneColorFeatures.Match],
                                      checkBackdropOverlap: Bool, stopped: () -> Bool) -> Setting? {
        guard let maskA = a.person, let maskB = b.person else { return nil }
        let sideA = Float(min(a.width, a.height)), sideB = Float(min(b.width, b.height))
        let seedRadiusA = max(13, 0.016 * sideA), seedRadiusB = max(13, 0.016 * sideB)
        var cells: [Int: Int] = [:]
        let anchors = matches.filter {
            let p = $0.a.position, q = $0.b.position
            let cell = a.cell(p)
            guard cells[cell, default: 0] < 3,
                  maskA.clears(p, radius: seedRadiusA, width: a.width, height: a.height),
                  maskB.clears(q, radius: seedRadiusB, width: b.width, height: b.height) else { return false }
            cells[cell, default: 0] += 1
            return true
        }
        var setting = Setting(anchors: anchors.count)
        guard anchors.count >= 3 else { return setting }
        let tolerance = max(4, sideB * 0.018)
        var best: [SceneColorFeatures.Match] = []
        for (i, first) in anchors.enumerated() {
            if stopped() { return nil }
            for second in anchors.dropFirst(i + 1) {
                guard simd_distance(first.a.position, second.a.position) >= sideA * 0.15,
                      let model = Similarity([first, second]) else { continue }
                let inliers = anchors.filter {
                    simd_distance_squared(model.point($0.a.position), $0.b.position) <= tolerance * tolerance
                }
                if inliers.count > best.count { best = inliers }
            }
        }
        setting.inliers = best.count
        guard best.count >= 3, let model = Similarity(best) else { return setting }

        // Test a regular grid under one backdrop transform. Local corner matches can
        // establish a subject or a copied tile without explaining the surrounding image.
        let radius = max(12, 0.020 * sideA)
        let clearanceA = max(radius + 2, 0.043 * sideA)
        let clearanceB = max(1.42 * radius * model.scale + 2, 0.043 * sideB)
        let offsets = (-4...4).flatMap { y in (-4...4).map { x in SIMD2(Float(x), Float(y)) * (radius / 4) } }
        let projected = offsets.map(model.vector)
        let search = min(radius * model.scale * 0.85, tolerance)
        let localOffsets: [SIMD2<Float>] = [
            .zero, .init(-1, 0), .init(1, 0), .init(0, -1), .init(0, 1),
            .init(-1, -1), .init(1, -1), .init(-1, 1), .init(1, 1),
            .init(-2, 0), .init(2, 0), .init(0, -2), .init(0, 2),
        ]
        let shifts = localOffsets.map { $0 * (search * 0.5) }
        let marginA = radius + 2, marginB = 1.42 * radius * model.scale + search + 2
        setting.requiresPerimeter = !a.hasPerson && !b.hasPerson
        var pointsA: [SIMD2<Float>] = [], pointsB: [SIMD2<Float>] = []
        for y in 0..<16 {
            if stopped() { return nil }
            for x in 0..<22 {
                let p = SIMD2((Float(x) + 0.5) * Float(a.width) / 22, (Float(y) + 0.5) * Float(a.height) / 16)
                let q = model.point(p)
                guard a.contains(p, margin: marginA), b.contains(q, margin: marginB),
                      maskA.clears(p, radius: clearanceA, width: a.width, height: a.height),
                      maskB.clears(q, radius: max(clearanceB, marginB), width: b.width, height: b.height) else { continue }
                let left = offsets.map { a.luminance(at: p + $0) }
                let right = projected.map { b.luminance(at: q + $0) }
                guard textured(left) || textured(right) else { continue }
                setting.comparableTiles += 1
                let perimeter = !a.contains(p, margin: 0.14 * sideA) || !b.contains(q, margin: 0.14 * sideB)
                if perimeter { setting.comparablePerimeter += 1 }
                let matching = shifts.contains { shift in
                    let shifted = shift == .zero ? right : projected.map { b.luminance(at: q + shift + $0) }
                    return correlation(left, shifted) >= 0.8 && gradientCorrelation(left, shifted) >= 0.55
                }
                if matching {
                    pointsA.append(p)
                    pointsB.append(q)
                    if perimeter { setting.matchingPerimeter += 1 }
                }
            }
        }
        setting.matchingTiles = pointsA.count
        setting.cells = min(Set(pointsA.map(a.cell)).count, Set(pointsB.map(b.cell)).count)
        func span(_ points: [SIMD2<Float>], side: Float) -> Float {
            guard let first = points.first else { return 0 }
            let lo = points.reduce(first) { simd_min($0, $1) }
            let hi = points.reduce(first) { simd_max($0, $1) }
            return (hi - lo).min() / side
        }
        setting.span = max(span(pointsA, side: sideA), span(pointsB, side: sideB))
        if checkBackdropOverlap, !setting.isVerified {
            setting.overlap = backdropOverlap(a, b, anchors: best, stopped: stopped)
        }
        return setting
    }

    struct BackdropOverlap: Encodable, Sendable {
        var comparable = 0
        var matching = 0
        var edgeComparable = 0
        var edgeMatching = 0
        var sides = SIMD4<Int>(repeating: 0)
        var spread = SIMD2<Float>.zero

        var isVerified: Bool {
            matching >= 12 && matching * 3 >= comparable * 2
                && edgeMatching * 2 >= edgeComparable
                && (min(sides.x, sides.y) >= 2 || min(sides.z, sides.w) >= 2)
                && spread.min() >= 0.30
        }
    }

    // An affine fit allows the small shear and anisotropy of a reframed view. The
    // mask-cleared feature points determine it before any verification tile is read.
    private struct BackdropTransform {
        let origin: SIMD2<Float>
        let center: SIMD2<Float>
        let x: SIMD2<Float>
        let y: SIMD2<Float>

        func vector(_ p: SIMD2<Float>) -> SIMD2<Float> { x * p.x + y * p.y }
        func point(_ p: SIMD2<Float>) -> SIMD2<Float> { center + vector(p - origin) }

        init?(_ anchors: [SceneColorFeatures.Match], side: Float) {
            let n = Float(anchors.count)
            origin = anchors.reduce(.zero) { $0 + $1.a.position } / n
            center = anchors.reduce(.zero) { $0 + $1.b.position } / n
            var covariance = SIMD3<Float>.zero
            var u = SIMD2<Float>.zero, v = SIMD2<Float>.zero
            for anchor in anchors {
                let p = anchor.a.position - origin, q = anchor.b.position - center
                covariance += SIMD3(p.x * p.x, p.y * p.y, p.x * p.y)
                u += q * p.x
                v += q * p.y
            }
            let (xx, yy, xy) = (covariance.x, covariance.y, covariance.z)
            let minorVariance = (xx + yy - hypot(xx - yy, 2 * xy)) / (2 * n)
            guard minorVariance >= pow(0.04 * side, 2) else { return nil }
            let determinant = xx * yy - xy * xy
            x = (u * yy - v * xy) / determinant
            y = (v * xx - u * xy) / determinant
            let sx = simd_length(x), sy = simd_length(y)
            guard (0.44...2.30).contains(sx), (0.44...2.30).contains(sy),
                  (0.80...1.25).contains(sx / sy), abs(simd_dot(x, y)) <= 0.20 * sx * sy,
                  x.x * y.y > x.y * y.x else { return nil }
        }
    }

    static func backdropOverlap(_ a: SceneColorRaster, _ b: SceneColorRaster, anchors: [SceneColorFeatures.Match],
                                stopped: () -> Bool) -> BackdropOverlap? {
        guard let maskA = a.person, let maskB = b.person, anchors.count >= 8 else { return nil }
        let sizeA = SIMD2(Float(a.width), Float(a.height)), sizeB = SIMD2(Float(b.width), Float(b.height))
        guard let transform = BackdropTransform(anchors, side: sizeA.min()) else { return nil }
        let scale = max(simd_length(transform.x), simd_length(transform.y))
        let useTarget = sizeA.min() * scale >= sizeB.min()
        let radius = max(7, 0.024 * min(sizeA.min(), sizeB.min() / scale))
        let pitch = 2.8 * radius, search = radius * scale * 0.45
        let offsets = (-4...4).flatMap { y in (-4...4).map { x in SIMD2(Float(x), Float(y)) * (radius / 4) } }
        let projected = offsets.map(transform.vector)
        let marginA = radius + 2
        let marginB = (projected.map { max(abs($0.x), abs($0.y)) }.max() ?? 0) + search + 2
        let shifts = [
            SIMD2<Float>.zero, SIMD2(-1, 0), SIMD2(1, 0), SIMD2(0, -1), SIMD2(0, 1),
            SIMD2(-0.7, -0.7), SIMD2(0.7, -0.7), SIMD2(-0.7, 0.7), SIMD2(0.7, 0.7),
        ].map { $0 * search }
        var lower = SIMD2<Float>(repeating: .infinity), upper = -lower
        var tiles: [(point: SIMD2<Float>, matching: Bool)] = []
        for row in 0..<Int(sizeA.y / pitch) {
            if stopped() { return nil }
            for column in 0..<Int(sizeA.x / pitch) {
                let p = (SIMD2(Float(column), Float(row)) + SIMD2(repeating: 0.5)) * pitch
                let q = transform.point(p)
                guard a.contains(p, margin: marginA), b.contains(q, margin: marginB) else { continue }
                let point = useTarget ? q : p
                lower = simd_min(lower, point)
                upper = simd_max(upper, point)
                guard maskA.clears(p, radius: marginA, width: a.width, height: a.height),
                      maskB.clears(q, radius: marginB, width: b.width, height: b.height),
                      !anchors.contains(where: {
                          abs($0.a.position.x - p.x) <= marginA && abs($0.a.position.y - p.y) <= marginA
                          || abs($0.b.position.x - q.x) <= marginB && abs($0.b.position.y - q.y) <= marginB
                      }) else { continue }
                let left = offsets.map { a.luminance(at: p + $0) }
                let right = projected.map { b.luminance(at: q + $0) }
                let leftTextured = hasBackdropTexture(left)
                guard leftTextured || hasBackdropTexture(right) else { continue }
                let matching = leftTextured && shifts.contains { shift in
                    let shifted = shift == .zero ? right : projected.map { b.luminance(at: q + shift + $0) }
                    return correlation(left, shifted) >= 0.82 && gradientCorrelation(left, shifted) >= 0.62
                        && hasBackdropTexture(shifted)
                }
                tiles.append((point, matching))
            }
        }
        let extent = upper - lower
        guard extent.min() >= 0.30 * (useTarget ? sizeB : sizeA).min() else { return nil }
        var overlap = BackdropOverlap(comparable: tiles.count)
        var matchingLower = upper, matchingUpper = lower
        for tile in tiles {
            let p = (tile.point - lower) / extent
            let edges = [p.x < 0.18, p.x > 0.82, p.y < 0.18, p.y > 0.82]
            if edges.contains(true) { overlap.edgeComparable += 1 }
            guard tile.matching else { continue }
            overlap.matching += 1
            if edges.contains(true) { overlap.edgeMatching += 1 }
            for i in edges.indices where edges[i] { overlap.sides[i] += 1 }
            matchingLower = simd_min(matchingLower, tile.point)
            matchingUpper = simd_max(matchingUpper, tile.point)
        }
        overlap.spread = simd_max(.zero, matchingUpper - matchingLower) / (useTarget ? sizeB : sizeA)
        return overlap
    }

    private static func hasBackdropTexture(_ samples: [Float]) -> Bool {
        guard textured(samples) else { return false }
        // Contrast along one straight edge does not establish a patch of scene texture.
        var xx: Float = 0, yy: Float = 0, xy: Float = 0
        for y in 1..<8 {
            for x in 1..<8 {
                let i = y * 9 + x
                let dx = samples[i + 1] - samples[i - 1], dy = samples[i + 9] - samples[i - 9]
                xx += dx * dx
                yy += dy * dy
                xy += dx * dy
            }
        }
        let minorEnergy = (xx + yy - hypot(xx - yy, 2 * xy)) * 0.5
        return minorEnergy >= max(0.035, (xx + yy) * 0.07)
    }

    private static func textured(_ samples: [Float]) -> Bool {
        let mean = samples.reduce(0, +) / Float(samples.count)
        return samples.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } >= 0.0036 * Float(samples.count)
    }

    private static func geometry(_ matches: [SceneColorFeatures.Match], radius: Float,
                                 stopped: () -> Bool) -> [(SceneColorFeatures.Match, Similarity)] {
        guard matches.count >= 5 else { return [] }
        let tolerance: Float = 3
        var assignments: [Int: (Similarity, Float)] = [:]

        func assign(_ model: Similarity, support: [Int], near seed: SIMD2<Float>? = nil) {
            for index in support {
                let location = matches[index].a.position
                if let seed, simd_distance_squared(location, seed) > radius * radius * 0.29 { continue }
                let error = simd_distance(model.point(location), matches[index].b.position)
                let cost = error + 1.4 / Float(support.count)
                if error <= tolerance, cost < (assignments[index]?.1 ?? .infinity) {
                    assignments[index] = (model, cost)
                }
            }
        }

        func consensus(_ indices: [Int], minimum: Int, seed: Int? = nil) -> (Similarity, [Int])? {
            var best: [Int] = []
            let starting = seed.map { [$0] } ?? Array(indices.prefix(32))
            for index in starting {
                let first = matches[index]
                for next in indices.prefix(48) {
                    let second = matches[next]
                    guard simd_distance_squared(first.a.position, second.a.position) > 12 * 12,
                          let hypothesis = Similarity([first, second]) else { continue }
                    let agreeing = indices.filter {
                        simd_distance_squared(hypothesis.point(matches[$0].a.position), matches[$0].b.position) <= tolerance * tolerance
                    }
                    if agreeing.count > best.count { best = agreeing }
                }
            }
            let inliers = best.map { matches[$0] }
            guard best.count >= minimum, minorSpan(inliers) >= 4.5, let model = Similarity(inliers) else { return nil }
            let refined = indices.filter {
                simd_distance_squared(model.point(matches[$0].a.position), matches[$0].b.position) <= tolerance * tolerance
            }
            guard refined.count >= minimum, seed.map(refined.contains) ?? true else { return nil }
            return (model, refined)
        }

        var remaining = Array(matches.indices)
        for _ in 0..<3 {
            if stopped() { return [] }
            guard let (model, inliers) = consensus(remaining, minimum: 9) else { break }
            assign(model, support: inliers)
            let accepted = Set(inliers)
            remaining.removeAll { accepted.contains($0) }
        }

        for index in matches.indices.prefix(240) {
            if stopped() { return [] }
            let seed = matches[index].a.position
            let local = matches.indices.filter { simd_distance_squared(matches[$0].a.position, seed) < radius * radius }
            if let (model, inliers) = consensus(local, minimum: 5, seed: index) {
                assign(model, support: inliers, near: seed)
            }
        }
        let result = assignments.keys.sorted().compactMap { index in assignments[index].map { (matches[index], $0.0) } }
        return result
    }

    private static func minorSpan(_ matches: [SceneColorFeatures.Match]) -> Float {
        let mean = matches.reduce(SIMD2<Float>.zero) { $0 + $1.a.position } / Float(matches.count)
        let cov = matches.reduce(SIMD3<Float>.zero) { sum, match in
            let p = match.a.position - mean
            return sum + SIMD3(p.x * p.x, p.y * p.y, p.x * p.y)
        } / Float(matches.count)
        return sqrt(max(0, (cov.x + cov.y - hypot(cov.x - cov.y, 2 * cov.z)) * 0.5))
    }

    private static func verify(_ a: SceneColorRaster, _ b: SceneColorRaster, at p: SIMD2<Float>,
                               match: SceneColorFeatures.Match, model: Similarity) -> Surface? {
        let projected = model.point(p)
        guard a.contains(p, margin: 16), b.contains(projected, margin: 17 * model.scale + 4) else { return nil }
        var reference: [Float] = [], samples: [SIMD2<Float>] = []
        for y in stride(from: -12, through: 12, by: 3) {
            for x in stride(from: -12, through: 12, by: 3) {
                let offset = SIMD2(Float(x), Float(y))
                reference.append(a.luminance(at: p + offset))
                samples.append(model.vector(offset))
            }
        }
        guard let hi = percentile(reference, at: 0.90), let lo = percentile(reference, at: 0.10), hi - lo >= 0.12 else { return nil }
        var scores: [(offset: SIMD2<Float>, luma: Float, gradients: Float)] = []
        for y in -3...3 {
            for x in -3...3 {
                let shift = SIMD2(Float(x), Float(y))
                let target = samples.map { b.luminance(at: projected + shift + $0) }
                let score = correlation(reference, target)
                scores.append((shift, score, gradientCorrelation(reference, target)))
            }
        }
        guard let peak = scores.max(by: { $0.luma < $1.luma }),
              peak.luma >= 0.77, peak.gradients >= 0.49,
              peak.offset.max() < 3, peak.offset.min() > -3 else { return nil }
        let competing = scores.filter { simd_distance_squared($0.offset, peak.offset) >= 9 }.map(\.luma).max() ?? -1
        guard peak.luma - competing >= 0.035 else { return nil }
        let q = projected + peak.offset
        guard simd_distance(q, match.b.position) <= simd_distance(p, match.a.position) * 2.15 + 6,
              let layer = layer(a, b, at: p, q: q, model: model),
              let raw = patch(a, b, at: p, q: q, model: model) else { return nil }
        return Surface(a: p, b: q, cellA: a.cell(p), cellB: b.cell(q), layer: layer, correlation: peak.luma,
                       rgbA: raw.a, rgbB: raw.b, chromaA: raw.chromaA, chromaB: raw.chromaB, exposure: raw.exposure)
    }

    private static func layer(_ a: SceneColorRaster, _ b: SceneColorRaster, at p: SIMD2<Float>,
                              q: SIMD2<Float>, model: Similarity) -> Layer? {
        guard let maskA = a.person, let maskB = b.person else { return nil }
        var foreground = 0, background = 0
        for offset in [SIMD2<Float>(0, 0), SIMD2(5, 5), SIMD2(5, -5), SIMD2(-5, 5), SIMD2(-5, -5)] {
            let x = maskA.value(at: p + offset, width: a.width, height: a.height)
            let y = maskB.value(at: q + model.vector(offset), width: b.width, height: b.height)
            if min(x, y) >= 180 { foreground += 1 }
            if max(x, y) <= 70 { background += 1 }
        }
        if foreground == 5 { return .person }
        if background == 5 { return .background }
        return nil
    }

    private static func patch(_ a: SceneColorRaster, _ b: SceneColorRaster, at p: SIMD2<Float>,
                              q: SIMD2<Float>, model: Similarity)
        -> (a: SIMD3<Float>, b: SIMD3<Float>, chromaA: SIMD2<Float>, chromaB: SIMD2<Float>, exposure: Float)? {
        var pa: [SIMD3<Float>] = [], pb: [SIMD3<Float>] = []
        for y in stride(from: -7, through: 7, by: 2) {
            for x in stride(from: -7, through: 7, by: 2) {
                let d = SIMD2(Float(x), Float(y))
                let u = a.rgb(at: p + d), v = b.rgb(at: q + model.vector(d))
                if min(u.min(), v.min()) >= 0.003, max(u.max(), v.max()) <= 1.83 {
                    pa.append(u)
                    pb.append(v)
                }
            }
        }
        guard pa.count >= 52 else { return nil }
        let ra = rgbCenter(pa), rb = rgbCenter(pb)
        let ya = simd_dot(ra, Rec2020.luma), yb = simd_dot(rb, Rec2020.luma)
        guard (0.022...1.30).contains(ya), (0.022...1.30).contains(yb) else { return nil }
        let ca = chroma(ra, atY: 0.184), cb = chroma(rb, atY: 0.184)
        let deviationsA = pa.map { simd_distance(chroma($0, atY: 0.184), ca) }
        let deviationsB = pb.map { simd_distance(chroma($0, atY: 0.184), cb) }
        guard let devA = percentile(deviationsA, at: 0.85), let devB = percentile(deviationsB, at: 0.85),
              max(devA, devB) <= 7 else { return nil }
        for pixels in [pa, pb] {
            let stops = pixels.map { log2(simd_dot($0, Rec2020.luma)) }
            guard let q75 = percentile(stops, at: 0.75), let q25 = percentile(stops, at: 0.25),
                  q75 - q25 <= 0.78 else { return nil }
        }
        return (ra, rb, ca, cb, log2(yb / ya))
    }

    static func chroma(_ rgb: SIMD3<Float>, atY reference: Float) -> SIMD2<Float> {
        let p = rgb * (reference / simd_dot(rgb, Rec2020.luma))
        let x = simd_dot(p, SIMD3(0.636958, 0.144617, 0.168881)) / 0.950456
        let z = simd_dot(p, SIMD3(0, 0.028073, 1.060985)) / 1.089058
        func curve(_ v: Float) -> Float { v > 0.008856 ? cbrt(v) : (841 / 108) * v + 4 / 29 }
        let y = curve(reference)
        return SIMD2(500 * (curve(x) - y), 200 * (y - curve(z)))
    }

    private static func correlation(_ a: [Float], _ b: [Float]) -> Float {
        let n = Float(a.count), x = a.reduce(0, +) / n, y = b.reduce(0, +) / n
        var covariance: Float = 0, xx: Float = 0, yy: Float = 0
        for i in a.indices {
            let p = a[i] - x, q = b[i] - y
            covariance += p * q
            xx += p * p
            yy += q * q
        }
        return covariance / max(0.00001, sqrt(xx * yy))
    }

    private static func gradientCorrelation(_ a: [Float], _ b: [Float]) -> Float {
        var dot: Float = 0, xx: Float = 0, yy: Float = 0
        for y in 1..<8 {
            for x in 1..<8 {
                let i = y * 9 + x
                let p = SIMD2(a[i + 1] - a[i - 1], a[i + 9] - a[i - 9])
                let q = SIMD2(b[i + 1] - b[i - 1], b[i + 9] - b[i - 9])
                dot += simd_dot(p, q)
                xx += simd_length_squared(p)
                yy += simd_length_squared(q)
            }
        }
        return dot / max(0.00001, sqrt(xx * yy))
    }

    static func median(_ values: [Float]) -> Float { RollSmoothing.median(values) }

    static func percentile(_ values: [Float], at fraction: Float) -> Float? {
        guard !values.isEmpty else { return nil }
        let sorted = values.sorted()
        let clamped = min(max(fraction, 0), 1)
        return sorted[Int(Float(sorted.count - 1) * clamped)]
    }

    private static func center(_ values: [SIMD2<Float>]) -> SIMD2<Float> {
        SIMD2(median(values.map(\.x)), median(values.map(\.y)))
    }

    private static func rgbCenter(_ values: [SIMD3<Float>]) -> SIMD3<Float> {
        SIMD3(median(values.map(\.x)), median(values.map(\.y)), median(values.map(\.z)))
    }
}

extension SceneColorRaster {
    var hasPerson: Bool {
        guard let person else { return false }
        return person.values.lazy.filter { $0 >= 180 }.prefix(person.values.count / 50).count >= person.values.count / 50
    }

    func cell(_ point: SIMD2<Float>) -> Int { Int(point.y) * 5 / height * 6 + Int(point.x) * 6 / width }

    func normalized(_ point: SIMD2<Float>) -> SIMD2<Float> { point / SIMD2(Float(width), Float(height)) }
}

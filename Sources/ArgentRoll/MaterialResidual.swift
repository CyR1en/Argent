import ArgentCore
import Foundation
import simd

/// Fits and validates a target-only print adjustment after stock-independent registration.
enum MaterialResidual {
    struct Audit: Encodable, Sendable {
        var status: String
        var inliers: [Int] = []
        var refinedFraction: Float = 0
        var routeFraction: Float?
        var routeMedianPixels: Float?
        var rawTiles: Int = 0
        var rawMedianStops: Float?
        var rawP85Stops: Float?
        var support: [LayerAudit] = []
        var editedFraction: Float?
    }

    struct LayerAudit: Encodable, Sendable {
        let layer: String
        var knots: Int
        var auditPixels: Int
        var medianApplied: SIMD3<Float>?
        var errorBefore: Float?
        var errorAfter: Float?
    }

    struct Observation {
        let index: Int
        let p: SIMD2<Float>
        let lab: SIMD3<Float>
        let delta: SIMD3<Float>
        let rawShift: SIMD3<Float>
        let rawColor: SIMD2<Float>
        let layer: MaterialView.Layer
        let confidence: Float
    }

    struct Knot {
        let p: SIMD2<Float>
        let lab: SIMD3<Float>
        let delta: SIMD3<Float>
        let weight: Float
    }

    static func lab(_ rec: SIMD3<Float>) -> SIMD3<Float> {
        let rgb = simd_clamp(SIMD3(simd_dot(rec, SIMD3(1.660491, -0.587641, -0.072850)),
                                   simd_dot(rec, SIMD3(-0.124550, 1.132900, -0.008349)),
                                   simd_dot(rec, SIMD3(-0.018151, -0.100579, 1.118730))), .zero, SIMD3(repeating: 1))
        let x = simd_dot(rgb, SIMD3(0.4360747, 0.3850649, 0.1430804)) / 0.96422
        let y = simd_dot(rgb, SIMD3(0.2225045, 0.7168786, 0.0606169))
        let z = simd_dot(rgb, SIMD3(0.0139322, 0.0971045, 0.7141733)) / 0.82521
        func f(_ v: Float) -> Float { v > 0.008856452 ? cbrt(v) : v * 7.787037 + 4 / 29 }
        return SIMD3(116 * f(y) - 16, 500 * (f(x) - f(y)), 200 * (f(y) - f(z)))
    }

    static func fit(_ a: MaterialView, _ b: MaterialView, printA: [SIMD3<Float>], printB: [SIMD3<Float>],
                    direct: MaterialRegistration.Link, via: (MaterialRegistration.Link, MaterialRegistration.Link)?,
                    expected: Float, camera: Float?, lensDigest: String, stopped: () -> Bool) -> (MaterialPrint?, Audit) {
        let grid = b.grid, pitch = grid.size.max() / 720
        var audit = Audit(status: "insufficient-photometry", inliers: direct.inliers, refinedFraction: direct.refinedFraction)
        var rows: [Observation] = [], supported = [SIMD2<Float>](repeating: .zero, count: grid.count)
        var route: [Float] = []
        let layers = MaterialView.Layer.allCases
        for i in 0..<grid.count {
            if i.isMultiple(of: grid.width), stopped() { return (nil, audit) }
            let p = grid.point(i), bLayers = b.layers[i]
            var q = direct.coords[i], trust = direct.detail[i].x
            let bRaw = b.raw[i]
            let layer = layers.max(by: { bLayers[$0.rawValue] < bLayers[$1.rawValue] }) ?? .background
            if let (am, mb) = via {
                let midpoint = mb.coords[i]
                if mb.detail[i].x > 0.25 && am.grid.contains(midpoint, margin: 2)
                    && am.grid.sample(am.detail, midpoint).x > 0.25 && trust > 0.24 {
                    let through = am.grid.sample(am.coords, midpoint)
                    let distance = simd_distance(through, q)
                    route.append(distance)
                    trust *= 1 - MaterialGrid.smooth(1.3 * pitch, 6 * pitch, distance)
                } else {
                    trust *= 0.45
                }
                let coarse = direct.coarse[i], middleCoarse = mb.coarse[i]
                if layer == .background && bLayers.x > 0.91 && am.grid.contains(middleCoarse, margin: 5)
                    && a.grid.contains(coarse, margin: 8) && a.grid.sample(a.layers, coarse).x > 0.91 {
                    let shift = bRaw - a.grid.sample(a.raw, coarse)
                    let coarseCycle = simd_distance(coarse, am.grid.sample(am.coarse, middleCoarse))
                    let color = simd_length(SIMD2(shift.y, shift.z))
                    let fallback = 0.62 * (1 - MaterialGrid.smooth(6 * pitch, 16 * pitch, coarseCycle))
                        * (1 - MaterialGrid.smooth(0.045, 0.12, color))
                        * (1 - MaterialGrid.smooth(0.16, 0.42, abs(shift.x - expected)))
                    if fallback > trust { q = coarse; trust = fallback }
                }
            }
            guard trust > 0.24, bLayers[layer.rawValue] > 0.81, a.grid.contains(q, margin: 7),
                  a.grid.sample(a.layers, q)[layer.rawValue] > 0.81 else { continue }
            let aRaw = a.grid.sample(a.raw, q)
            guard min(aRaw.x, bRaw.x) > -8.35, max(aRaw.x, bRaw.x) < 0.8 else { continue }
            let shift = bRaw - aRaw
            let aLab = a.grid.sample(printA, q), bLab = printB[i]
            guard min(aLab.x, bLab.x) > 6, max(aLab.x, bLab.x) < 94 else { continue }
            let deviation = shift.x - expected
            let shade = copysign(max(abs(deviation) - 0.13, 0), deviation)
            let slope = min(17, max(7, log(2) / 3 * (bLab.x + 16)))
            let delta = aLab - bLab + SIMD3(slope * shade, 0, 0)
            rows.append(Observation(index: i, p: p, lab: bLab, delta: delta, rawShift: shift,
                                    rawColor: SIMD2(bRaw.y, bRaw.z), layer: layer, confidence: trust))
        }
        if via != nil {
            audit.routeFraction = Float(route.count) / Float(grid.count)
            audit.routeMedianPixels = route.isEmpty ? nil : median(route)
            guard let routeMedian = audit.routeMedianPixels, routeMedian < 4 * pitch,
                  route.count >= grid.count / 24 else {
                audit.status = "registration-cycle"
                return (nil, audit)
            }
        }

        let span = max(grid.width, grid.height) / 7
        let tiles = Dictionary(grouping: rows.filter { $0.confidence >= 0.40 }) { row in
            row.index % grid.width / span + 12 * (row.index / grid.width / span)
        }
        let lighting = tiles.keys.sorted().compactMap { key -> SIMD3<Float>? in
            guard let tile = tiles[key], tile.count >= span * span / 17 else { return nil }
            return center(tile.map(\.rawShift))
        }
        audit.rawTiles = lighting.count
        guard lighting.count >= 4, rows.count >= grid.count / 35 else { return (nil, audit) }
        let rawMedian = center(lighting)
        audit.rawMedianStops = rawMedian.x
        audit.rawP85Stops = percentile(lighting.map { abs($0.x - expected) }, 0.85)
        let explained = abs(rawMedian.x - expected) <= 0.24 || camera.map { abs(rawMedian.x - $0) <= 0.18 } == true
        guard explained, simd_length(SIMD2(rawMedian.y, rawMedian.z)) < 0.15,
              (audit.rawP85Stops ?? .infinity) <= 0.56,
              (percentile(lighting.map { simd_length(SIMD2($0.y, $0.z)) }, 0.85) ?? .infinity) <= 0.20 else {
            audit.status = "illumination-conflict"
            return (nil, audit)
        }

        var samples: [Observation] = []
        for row in rows {
            let shift = row.rawShift
            let light = 1 - MaterialGrid.smooth(0.17, 0.51, abs(shift.x - expected))
            let color = 1 - MaterialGrid.smooth(0.055, 0.18, simd_length(SIMD2(shift.y, shift.z)))
            let confidence = row.confidence * light * color
            if confidence > 0.24 { supported[row.index] = SIMD2(1, 0) }
            if confidence > 0.29 {
                samples.append(Observation(index: row.index, p: row.p, lab: row.lab, delta: row.delta,
                                           rawShift: shift, rawColor: row.rawColor, layer: row.layer,
                                           confidence: confidence))
            }
        }
        let tileSize = max(12, Int(27 * pitch))
        let fieldGrid = MaterialGrid(width: max(2, grid.width / 2), height: max(2, grid.height / 2))
        let support = grid.blur(supported, radius: max(2, Int(9 * pitch)))
        var offsets = [SIMD3<Float>](repeating: .zero, count: fieldGrid.count)
        let spacing = max(22, 43 * pitch)
        for layer in layers {
            if stopped() { return (nil, audit) }
            let local = samples.filter { $0.layer == layer }
            let knots = fitKnots(local, grid: grid, tileSize: tileSize)
            if knots.count >= 2 {
                for i in offsets.indices {
                    let p = (fieldGrid.point(i) + 0.5) * grid.size / fieldGrid.size - 0.5
                    let mask = b.grid.sample(b.layers, p)[layer.rawValue]
                    let spatial = MaterialGrid.smooth(0.02, 0.20, grid.sample(support, p).x)
                    guard mask > 0.045, spatial > 0 else { continue }
                    let print = grid.sample(printB, p)
                    offsets[i] += interpolate(at: p, lab: print, knots: knots, spacing: spacing) * (mask * spatial)
                }
            }
            let control = local.filter { fold($0.index, grid: grid) == 3 }
            let observed = control.compactMap { row -> (SIMD3<Float>, Float, Float)? in
                let q = (row.p + 0.5) * fieldGrid.size / grid.size - 0.5
                let delta = fieldGrid.sample(offsets, q)
                guard simd_length(delta) > 0.5 else { return nil }
                return (delta, simd_length(row.delta), simd_length(row.delta - delta))
            }
            audit.support.append(LayerAudit(layer: String(describing: layer), knots: knots.count, auditPixels: observed.count,
                medianApplied: observed.isEmpty ? nil : center(observed.map { $0.0 }),
                errorBefore: observed.isEmpty ? nil : median(observed.map { $0.1 }),
                errorAfter: observed.isEmpty ? nil : median(observed.map { $0.2 })))
        }
        offsets = fieldGrid.blur(offsets, radius: 1)
        let fraction = Float(offsets.lazy.filter { simd_length($0) >= 0.55 }.count) / Float(offsets.count)
        audit.editedFraction = fraction
        guard fraction >= 0.003, let field = MaterialPrint(width: fieldGrid.width, height: fieldGrid.height,
                                                         lensDigest: lensDigest, values: offsets) else {
            audit.status = "insufficient-print-residual"
            return (nil, audit)
        }
        audit.status = "applied"
        return (field, audit)
    }

    private struct Tile: Hashable, Comparable {
        let x: Int, y: Int, u: Int, v: Int
        static func < (lhs: Self, rhs: Self) -> Bool { (lhs.y, lhs.x, lhs.u, lhs.v) < (rhs.y, rhs.x, rhs.u, rhs.v) }
    }

    private static func fitKnots(_ samples: [Observation], grid: MaterialGrid, tileSize: Int) -> [Knot] {
        let tiles = Dictionary(grouping: samples) { row in
            Tile(x: Int(row.p.x) / tileSize, y: Int(row.p.y) / tileSize,
                 u: Int((row.rawColor.x / 0.16).rounded()), v: Int((row.rawColor.y / 0.16).rounded()))
        }
        var knots: [Knot] = []
        for key in tiles.keys.sorted() {
            guard let tile = tiles[key], tile.count >= 24 else { continue }
            let train = tile.filter { let f = fold($0.index, grid: grid); return f != 1 && f != 3 }
            let validation = tile.filter { fold($0.index, grid: grid) == 1 }
            guard train.count >= 16, validation.count >= 4 else { continue }
            let lights = train.map { $0.lab.x }.sorted()
            let split = train.count >= 54 && lights.last! - lights.first! > 2.5
            let low = split ? lights[lights.count / 3] : -.infinity
            let high = split ? lights[2 * lights.count / 3] : .infinity
            let bins: [Range<Float>] = split ? [-.infinity..<low, low..<high, high..<Float.infinity] : [low..<high]
            for band in bins {
                let a = train.filter { band.contains($0.lab.x) }, b = validation.filter { band.contains($0.lab.x) }
                guard a.count >= 12, b.count >= 4 else { continue }
                let delta = center(a.map(\.delta)), magnitude = simd_length(delta)
                let held = center(b.map(\.delta)), before = simd_length(held)
                let spread = simd_length(center(a.map { let d = $0.delta - delta; return SIMD3(abs(d.x), abs(d.y), abs(d.z)) }))
                guard magnitude >= 0.58, before >= 0.45, simd_length(held - delta) < max(0.55, 0.76 * before),
                      spread < min(4, 0.70 * magnitude + 0.45) else { continue }
                let weight = min(1, Float(a.count) / 36) * a.map(\.confidence).reduce(0, +) / Float(a.count) / (1 + 0.22 * spread)
                let limit = SIMD3<Float>(repeating: MaterialPrint.limit)
                knots.append(Knot(p: SIMD2(median(a.map { $0.p.x }), median(a.map { $0.p.y })),
                                  lab: center(a.map(\.lab)), delta: simd_clamp(delta, -limit, limit), weight: weight))
            }
        }
        return knots
    }

    private static func interpolate(at p: SIMD2<Float>, lab: SIMD3<Float>, knots: [Knot], spacing: Float) -> SIMD3<Float> {
        var total: Float = 0, value = SIMD3<Float>.zero
        let color = SIMD3<Float>(8, 7, 7)
        for knot in knots {
            let spatial = simd_distance_squared(p, knot.p) / (spacing * spacing)
            guard spatial < 11.56 else { continue }
            let distance = spatial + simd_length_squared((lab - knot.lab) / color)
            guard distance < 11.56 else { continue }
            let weight = exp(-0.5 * distance) * knot.weight * (1 - MaterialGrid.smooth(2.4, 3.4, sqrt(distance)))
            value += knot.delta * weight
            total += weight
        }
        return value * (MaterialGrid.smooth(0.10, 0.54, total) / max(total, 0.001))
    }

    private static func fold(_ index: Int, grid: MaterialGrid) -> Int {
        (index % grid.width / 5 * 17 + index / grid.width / 5 * 13) % 7
    }

    private static func median(_ values: [Float]) -> Float { RollSmoothing.median(values) }
    private static func percentile(_ values: [Float], _ p: Float) -> Float? { SceneColorRegistration.percentile(values, at: p) }
    private static func center(_ values: [SIMD3<Float>]) -> SIMD3<Float> {
        SIMD3(median(values.map(\.x)), median(values.map(\.y)), median(values.map(\.z)))
    }
}

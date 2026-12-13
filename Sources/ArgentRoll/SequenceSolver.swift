import ArgentCore
import Foundation

/// The candidates' rules (docs/research/auto/sequence-consistency.md, section 3), on a roll's own
/// levels and the links between its frames. Frames are indices into `Input.frames`, in capture
/// order; a frame's own level is `nil` before it is measured. The rules take links as
/// `usableLinks` gives them, so a link to a frame not measured never reaches them. Every function
/// here is deterministic: links are put in one order first, and each frame is visited in capture
/// order.
extension SequenceAims {
    /// The level a candidate starts a frame from: `AutoPrint.levelStops`, or with
    /// `Parameters.faceReliability` the level of the frame with each face counted by its
    /// reliability (`reliablyWeighted`).
    static func ownLevel(_ analysis: ExposureAnalysis, parameters: Parameters) -> Float {
        AutoPrint.levelStops(parameters.faceReliability ? reliablyWeighted(analysis) : analysis)
    }

    /// The links that count, in one order whatever order they came in: both frames measured, the
    /// earlier before the later, a finite shift, and a confidence above zero and at least
    /// `Parameters.minimumConfidence`.
    static func usableLinks(_ links: [Link], own: [Float?], parameters: Parameters) -> [Link] {
        links.filter { link in
            own.indices.contains(link.earlier) && own.indices.contains(link.later) && link.earlier < link.later
                && own[link.earlier] != nil && own[link.later] != nil && link.shift.isFinite
                && link.confidence.isFinite && link.confidence > 0 && link.confidence >= parameters.minimumConfidence
        }.sorted(by: precedes)
    }

    /// A total order on links: by frames, then by every value they carry.
    static func precedes(_ a: Link, _ b: Link) -> Bool {
        if a.earlier != b.earlier { return a.earlier < b.earlier }
        if a.later != b.later { return a.later < b.later }
        func order(_ x: [Float], _ y: [Float]) -> Bool? {
            if x.count != y.count { return x.count < y.count }
            for (u, v) in zip(x, y) where u.bitPattern != v.bitPattern {
                return u.isTotallyOrdered(belowOrEqualTo: v)
            }
            return nil
        }
        func flat(_ v: [SIMD3<Float>]) -> [Float] { v.flatMap { [$0.x, $0.y, $0.z] } }
        let scalars = { (l: Link) in
            [l.shift, l.confidence, l.overlap, l.correlation, l.lightChange == nil ? 0 : 1, l.lightChange ?? 0,
             l.castChange.x, l.castChange.y]
        }
        return order(scalars(a), scalars(b)) ?? order(a.weights, b.weights)
            ?? order(a.earlierBaseStops, b.earlierBaseStops) ?? order(a.laterBaseStops, b.laterBaseStops)
            ?? (a.regions != b.regions ? a.regions.lexicographicallyPrecedes(b.regions) : nil)
            ?? order(flat(a.earlierSamples), flat(b.earlierSamples)) ?? order(flat(a.laterSamples), flat(b.laterSamples)) ?? false
    }

    /// The frames `links` join, each group in capture order and the groups by their earliest frame;
    /// frames no link touches are in none.
    static func groups(_ links: [Link], count: Int) -> [[Int]] {
        groups(links.map { ($0.earlier, $0.later) }, count: count)
    }

    /// `groups` of the links joining each pair of frames.
    static func groups(_ pairs: [(earlier: Int, later: Int)], count: Int) -> [[Int]] {
        var parent = Array(0..<count)
        func root(_ i: Int) -> Int {
            var i = i
            while parent[i] != i {
                parent[i] = parent[parent[i]]
                i = parent[i]
            }
            return i
        }
        var linked = [Bool](repeating: false, count: count)
        for (earlier, later) in pairs {
            linked[earlier] = true
            linked[later] = true
            let a = root(earlier), b = root(later)
            if a != b { parent[max(a, b)] = min(a, b) }
        }
        // A group's root is its earliest frame, so the groups meet in their roots' order.
        var slot = [Int](repeating: -1, count: count)
        var members: [[Int]] = []
        for i in 0..<count where linked[i] {
            let r = root(i)
            if slot[r] < 0 {
                slot[r] = members.count
                members.append([])
            }
            members[slot[r]].append(i)
        }
        return members
    }

    // MARK: Candidate A

    /// Candidate A's levels. In each group the frames' own levels are expressed at the exposure of
    /// the group's earliest frame (`exposureOffsets`), roll smoothing's pull and cap act there
    /// about their median, as `RollSmoothing.aims` does in a cluster, and the offsets are put back
    /// within `AutoPrint`'s bounds. A frame in no group keeps its own level.
    static func smoothedLevels(_ own: [Float?], links: [Link]) -> [Float?] {
        var levels = own
        for group in groups(links, count: own.count) {
            let offsets = exposureOffsets(group, links: links)
            let expressed = zip(group, offsets).map { own[$0]! - $1 }
            let median = RollSmoothing.median(expressed)
            for (k, i) in group.enumerated() {
                let pulled = median + min(max(RollSmoothing.pull * (expressed[k] - median), -RollSmoothing.maximumDeviation),
                                          RollSmoothing.maximumDeviation)
                levels[i] = min(max(pulled + offsets[k], -AutoPrint.bound), AutoPrint.darkenLimit)
            }
        }
        return levels
    }

    /// How many stops each frame of `group` (in capture order) was given more light than its
    /// earliest, 0, by the confidence-weighted least squares fit of every link inside it, each
    /// saying the later's offset less the earlier's is its shift. A chain or tree of links is
    /// followed exactly; a loop whose shifts disagree is shared out by confidence.
    ///
    /// The normal equations are a weighted graph Laplacian with the first frame held, positive
    /// definite for a group, and banded since links join nearby frames: solved by a banded Cholesky
    /// factorisation in double precision.
    static func exposureOffsets(_ group: [Int], links: [Link]) -> [Float] {
        let n = group.count
        guard n > 1 else { return [Float](repeating: 0, count: n) }
        let position = Dictionary(uniqueKeysWithValues: group.enumerated().map { ($1, $0) })
        let inside = links.compactMap { link -> (p: Int, q: Int, c: Double, s: Double)? in
            guard let p = position[link.earlier], let q = position[link.later] else { return nil }
            return (p, q, Double(link.confidence), Double(link.shift))
        }
        // Unknowns are the offsets of positions 1..<n; row i of the band holds columns i - width...i.
        let m = n - 1, width = max(1, inside.map { $0.q - $0.p }.max() ?? 1), row = width + 1
        var band = [Double](repeating: 0, count: m * row)
        var rhs = [Double](repeating: 0, count: m)
        for (p, q, c, s) in inside {
            if q > 0 {
                band[(q - 1) * row] += c
                rhs[q - 1] += c * s
            }
            if p > 0 {
                band[(p - 1) * row] += c
                rhs[p - 1] -= c * s
                band[(q - 1) * row + (q - p)] -= c
            }
        }
        for i in 0..<m {
            for j in max(0, i - width)...i {
                var sum = band[i * row + (i - j)]
                for k in max(0, i - width)..<j { sum -= band[i * row + (i - k)] * band[j * row + (j - k)] }
                band[i * row + (i - j)] = i == j ? sum.squareRoot() : sum / band[j * row]
            }
        }
        var x = rhs
        for i in 0..<m {
            for k in max(0, i - width)..<i { x[i] -= band[i * row + (i - k)] * x[k] }
            x[i] /= band[i * row]
        }
        for i in stride(from: m - 1, through: 0, by: -1) {
            for k in (i + 1)..<min(m, i + width + 1) { x[i] -= band[k * row + (k - i)] * x[k] }
            x[i] /= band[i * row]
        }
        return [0] + x.map { Float($0) }
    }

    // MARK: Candidate B

    /// The finest step of candidate B's search, in stops, and the coarse grid's in those steps (1/64).
    static let searchStep: Float = 1.0 / 1024
    static let coarseSteps = 16
    /// The solve stops after a sweep in which no level moved further than this, in stops, or after
    /// `maximumSweeps`.
    static let settled: Float = 1e-4
    static let maximumSweeps = 100

    /// Candidate B's levels and each linked frame's residual, the mean |ΔL*| over its links at the
    /// solution. Over each group's levels `a` it minimises
    ///
    ///     Σ_i (a_i - a0_i)² + matchWeight · Σ_links c · ρ(ΔL* / lightnessScale)
    ///                      + clipWeight · Σ_links c · (newly clipped share in either frame)
    ///
    /// with `a0` the frames' own levels, `c` a link's confidence, ΔL* the later frame's response at its
    /// level less the earlier's (`Response`, interpolated), ρ(x) = log(1 + x²), a Cauchy loss whose
    /// pull fades for a link that disagrees by far more than `lightnessScale`, and a frame's newly
    /// clipped share its response's clipped share (its matched points whose Print LUT input leaves
    /// 0...1 in any channel, `Response`) at its level less at its own level, where more, never
    /// less than none. Each level stays within `maximumMove` of its own and within
    /// `-AutoPrint.bound...AutoPrint.darkenLimit`. The objective is read straight off the responses,
    /// so a stretch of them that is flat or turns back offers nothing to gain by moving there.
    ///
    /// The solve is coordinate descent in capture order: each level in turn takes the lowest cost
    /// of every 1/64 stop from its own level within its bounds, then of every 1/1024 stop within a
    /// 64th of the best, and of where it stands; a tie keeps the level nearer its own, then where it
    /// stands. Sweeps repeat until no level moves more than `settled` or `maximumSweeps` have run.
    /// Every candidate is its own level plus a whole number of 1/1024 stops, so a level that has no
    /// reason to move keeps its own value exactly. Groups are solved apart, so a frame's removal
    /// cannot change how long another group is solved.
    static func renderedLevels(_ own: [Float?], links: [RenderedLink], parameters: Parameters) -> (levels: [Float?], residual: [Float?]) {
        var levels = own
        // The responses as flat tables, two rows a link (its earlier frame's, then its later's), so
        // the search reads numbers and nothing it has to retain.
        let stride = Response.levels.count
        let tableCount = links.count * 2 * stride
        let lightness = [Float](unsafeUninitializedCapacity: tableCount) { buf, initCount in
            let dst = buf.baseAddress!
            for (k, link) in links.enumerated() {
                let base = k * 2 * stride
                link.earlier.lightness.withUnsafeBufferPointer { dst.advanced(by: base).initialize(from: $0.baseAddress!, count: stride) }
                link.later.lightness.withUnsafeBufferPointer { dst.advanced(by: base + stride).initialize(from: $0.baseAddress!, count: stride) }
            }
            initCount = tableCount
        }
        let clipped = [Float](unsafeUninitializedCapacity: tableCount) { buf, initCount in
            let dst = buf.baseAddress!
            for (k, link) in links.enumerated() {
                let base = k * 2 * stride
                link.earlier.clipped.withUnsafeBufferPointer { dst.advanced(by: base).initialize(from: $0.baseAddress!, count: stride) }
                link.later.clipped.withUnsafeBufferPointer { dst.advanced(by: base + stride).initialize(from: $0.baseAddress!, count: stride) }
            }
            initCount = tableCount
        }
        let earlier = links.map { $0.link.earlier }, later = links.map { $0.link.later }
        let confidence = links.map { Double($0.link.confidence) }
        var touching = [[Int]](repeating: [], count: own.count)
        for k in links.indices {
            touching[earlier[k]].append(k)
            touching[later[k]].append(k)
        }
        let bound = AutoPrint.bound
        let darken = AutoPrint.darkenLimit
        let step = Response.step
        let maxIndex = stride - 2
        let match = Double(parameters.matchWeight), clip = Double(parameters.clipWeight)
        let scale = Double(parameters.lightnessScale), move = max(parameters.maximumMove, 0)
        let prunes = match >= 0 && clip >= 0 && confidence.allSatisfy { $0 >= 0 }

        var residual = [Float?](repeating: nil, count: own.count)
        lightness.withUnsafeBufferPointer { lBuf in
            clipped.withUnsafeBufferPointer { cBuf in
                let lPtr = lBuf.baseAddress!
                let cPtr = cBuf.baseAddress!
                @inline(__always)
                func interp(_ ptr: UnsafePointer<Float>, rowBase: Int, at level: Float) -> Float {
                    let t = (min(max(level, -bound), darken) + bound) / step
                    let index = min(Int(t), maxIndex)
                    let f = t - Float(index)
                    let pos = rowBase &+ index
                    return ptr[pos] + f * (ptr[pos &+ 1] - ptr[pos])
                }

                // Each link's clipped share in each of its frames at their own levels.
                let startingClip = [Float](unsafeUninitializedCapacity: links.count * 2) { buf, initCount in
                    for k in links.indices {
                        buf[2 &* k] = interp(cPtr, rowBase: (2 &* k) &* stride, at: own[earlier[k]]!)
                        buf[2 &* k &+ 1] = interp(cPtr, rowBase: (2 &* k &+ 1) &* stride, at: own[later[k]]!)
                    }
                    initCount = links.count * 2
                }

                struct IncidentEdge {
                    let myRowBase: Int
                    let otherL: Float
                    let isEarlier: Bool
                    let startClip: Float
                    let conf: Double
                }
                var incident: [IncidentEdge] = []

                var steps = [Int](repeating: 0, count: own.count)
                for group in groups(links.map { ($0.link.earlier, $0.link.later) }, count: own.count) {
                    for _ in 0..<maximumSweeps {
                        var largest: Float = 0
                        for i in group {
                            let a0 = own[i]!
                            let lo = max(a0 - move, -bound), hi = min(a0 + move, darken)
                            guard lo <= a0, a0 <= hi else { continue }
                            let lowest = Int(((lo - a0) / searchStep).rounded(.up)), highest = Int(((hi - a0) / searchStep).rounded(.down))

                            // Hoist neighbor lightness and per-link constants invariant across candidate x values.
                            incident.removeAll(keepingCapacity: true)
                            for k in touching[i] {
                                let isEarlier = earlier[k] == i
                                let myRow = 2 &* k &+ (isEarlier ? 0 : 1)
                                let otherRow = 2 &* k &+ (isEarlier ? 1 : 0)
                                let otherLevel = isEarlier ? levels[later[k]]! : levels[earlier[k]]!
                                incident.append(IncidentEdge(
                                    myRowBase: myRow &* stride,
                                    otherL: interp(lPtr, rowBase: otherRow &* stride, at: otherLevel),
                                    isEarlier: isEarlier,
                                    startClip: startingClip[myRow],
                                    conf: confidence[k]
                                ))
                            }

                            @inline(__always)
                            func level(_ j: Int) -> Float { j == 0 ? a0 : min(max(a0 + Float(j) * searchStep, lo), hi) }

                            // Past `limit` a sum stops: every term is at least zero, or NaN, when `prunes`, and adding
                            // one never lowers a sum, so a candidate's cost past the best's cannot replace it. Equal
                            // costs go on to the tie.
                            @inline(__always)
                            func cost(_ x: Float, past limit: Double = .nan) -> Double {
                                let departure = Double(x - a0)
                                var total = departure * departure
                                if total > limit { return total }
                                let t = (min(max(x, -bound), darken) + bound) / step
                                let idx = min(Int(t), maxIndex)
                                let f = t - Float(idx)
                                for e in incident {
                                    let pos = e.myRowBase &+ idx
                                    let myL = lPtr[pos] + f * (lPtr[pos &+ 1] - lPtr[pos])
                                    let delta = Double(e.isEarlier ? (e.otherL - myL) : (myL - e.otherL)) / scale
                                    let myC = cPtr[pos] + f * (cPtr[pos &+ 1] - cPtr[pos])
                                    let newly = myC - e.startClip
                                    total += e.conf * (match * log1p(delta * delta) + clip * Double(max(newly, 0)))
                                    if total > limit { return total }
                                }
                                return total
                            }

                            var best = steps[i], bestCost = cost(level(best))
                            @inline(__always)
                            func consider(_ j: Int) {
                                guard j >= lowest, j <= highest, j != best else { return }
                                let c = cost(level(j), past: prunes ? bestCost : .nan)
                                if c < bestCost || (c == bestCost && abs(j) < abs(best)) { (best, bestCost) = (j, c) }
                            }
                            for k in (lowest / coarseSteps)...(highest / coarseSteps) { consider(k * coarseSteps) }
                            let centre = best
                            for j in (centre - coarseSteps)...(centre + coarseSteps) { consider(j) }
                            let bestLevel = level(best)
                            largest = max(largest, abs(bestLevel - levels[i]!))
                            steps[i] = best
                            levels[i] = bestLevel
                        }
                        if largest <= settled { break }
                    }
                }
                for i in own.indices where !touching[i].isEmpty {
                    var sum: Float = 0
                    let edges = touching[i]
                    for k in edges {
                        let lVal = interp(lPtr, rowBase: (2 &* k &+ 1) &* stride, at: levels[later[k]]!)
                        let eVal = interp(lPtr, rowBase: (2 &* k) &* stride, at: levels[earlier[k]]!)
                        sum += abs(lVal - eVal)
                    }
                    residual[i] = sum / Float(edges.count)
                }
            }
        }
        return (levels, residual)
    }

    // MARK: The ablation

    /// How far a face's own measurement is trusted, 0 to 1: Vision's confidence from 0.5 (none) to
    /// 0.9 (full), full without one; its skin share against half the inset, half without skin (the
    /// level then came from the whole inset); and the share of its inset not clipped.
    static func reliability(_ face: FaceMeasure) -> Float {
        let confidence = face.confidence.flatMap { $0.isFinite ? min(max(($0 - 0.5) / 0.4, 0), 1) : nil } ?? 1
        let skin: Float
        if face.skin == nil {
            skin = 0.5
        } else if let skinArea = face.skinArea, face.area > 0, skinArea.isFinite {
            skin = min(max(skinArea / face.area / 0.5, 0), 1)
        } else {
            skin = 1
        }
        let clipped = face.clipped.flatMap { $0.isFinite ? min(max($0, 0), 1) : nil } ?? 0
        return confidence * skin * (1 - clipped)
    }

    /// `analysis` with each face's area scaled by its `reliability`, so `FittedPlacement`'s own
    /// face weight and area-weighted face level count a doubtful face less. The ablation R of the
    /// pre-registration, `Parameters.faceReliability`: it changes the FiveK-fitted placement, so it
    /// is reported and never ships from it.
    static func reliablyWeighted(_ analysis: ExposureAnalysis) -> ExposureAnalysis {
        var weighted = analysis
        for k in weighted.faces.indices { weighted.faces[k].area *= reliability(weighted.faces[k]) }
        return weighted
    }
}

extension SequenceAims {
    /// The lightness coefficient equalizes its local curvature with (ΔA / 0.25)².
    /// A plateau or reversal in either reachable response invalidates this edge.
    struct BalancedEdge {
        let rendered: RenderedLink
        let exposureDifference: Double
        let lightnessWeight: Double
        var weight: Double
        var i: Int { rendered.link.earlier }
        var j: Int { rendered.link.later }

        init?(_ edge: RenderedLink, exposure: [Double?], prior: [Float?], move: Float) {
            let i = edge.link.earlier, j = edge.link.later
            guard let ei = exposure[i], let ej = exposure[j], ei.isFinite, ej.isFinite,
                  let pi = prior[i], let pj = prior[j] else { return nil }
            func slope(_ response: Response, _ p: Float) -> Double? {
                let lo = max(-AutoPrint.bound, p - move), hi = min(AutoPrint.darkenLimit, p + move)
                let grid = Response.levels
                for k in 1..<grid.count where grid[k] > lo && grid[k - 1] < hi {
                    guard response.lightness[k - 1] - response.lightness[k] > 1e-5 else { return nil }
                }
                let a = max(lo, p - Response.step), b = min(hi, p + Response.step)
                guard b > a else { return nil }
                return Double((response.lightness(at: a) - response.lightness(at: b)) / (b - a))
            }
            guard let a = slope(edge.earlier, pi), let b = slope(edge.later, pj) else { return nil }
            rendered = edge
            exposureDifference = Self.exposureDifference(ej - ei, verifiedBy: edge.link)
            let ratio = 40 / max(10, (a + b) / 2)
            lightnessWeight = min(16, max(0.5, ratio * ratio))
            weight = Double(edge.link.confidence)
        }

        /// EXIF reports nominal times. For example, doubling ISO and changing 1/6 to
        /// 1/13 s appears to move exposure by 0.115 stops even on identical RAW patches.
        /// Within half a third-stop step, let the verified overlap reduce that difference.
        /// Fade to the header by one full step. Never reverse or enlarge a camera move,
        /// and never infer a move when the camera stayed still.
        static func exposureDifference(_ header: Double, verifiedBy link: Link) -> Double {
            let measured = -Double(link.shift)
            let extent = max(abs(header), abs(measured))
            guard header != 0, extent < 1.0 / 3, measured.isFinite,
                  let change = link.lightChange, change.isFinite else { return header }
            let supported = min(max(0, header), max(min(0, header), measured))
            let coverage = min(1, max(0, Double(link.confidence * link.overlap)))
            let weight = coverage * min(1, 2 - 6 * extent)
            return header + weight * (supported - header)
        }

        func loss(_ p: Double, _ q: Double) -> Double {
            let ev = (exposureDifference + (q - p)) / 0.25
            func light(_ r: Response, _ x: Double) -> Double {
                let t = (x + Double(AutoPrint.bound)) / Double(Response.step)
                let k = min(max(0, Int(t)), r.lightness.count - 2)
                return Double(r.lightness[k]) + (t - Double(k)) * Double(r.lightness[k + 1] - r.lightness[k])
            }
            let l = (light(rendered.later, q) - light(rendered.earlier, p)) / 10
            return weight * (log1p(ev * ev) + lightnessWeight * log1p(l * l))
        }
    }

    static func balancedLevels(prior: [Float?], original: [Float?], edges: [BalancedEdge],
                               keys: [String], move: Float) -> [Float?] {
        var degree = [Double](repeating: 0, count: prior.count)
        var touching = [[Int]](repeating: [], count: prior.count)
        for (k, edge) in edges.enumerated() {
            degree[edge.i] += edge.weight
            degree[edge.j] += edge.weight
            touching[edge.i].append(k)
            touching[edge.j].append(k)
        }
        // Each edge's terms as plain values and its two lightness curves in one table, read by `loss` as
        // `BalancedEdge.loss` reads them, so a search never copies an edge.
        var curves: [Float] = []
        curves.reserveCapacity(edges.reduce(0) { $0 + $1.rendered.earlier.lightness.count + $1.rendered.later.lightness.count })
        let terms = edges.map { edge -> BalancedTerm in
            let earlier = curves.count
            curves += edge.rendered.earlier.lightness
            let later = curves.count
            curves += edge.rendered.later.lightness
            return BalancedTerm(i: edge.i, j: edge.j, weight: edge.weight / max(1, degree[edge.i], degree[edge.j]),
                                exposureDifference: edge.exposureDifference, lightnessWeight: edge.lightnessWeight,
                                earlier: earlier, earlierCount: edge.rendered.earlier.lightness.count,
                                later: later, laterCount: edge.rendered.later.lightness.count)
        }
        let p0 = prior.map { Double($0 ?? 0) }
        let bounds = original.map { value -> ClosedRange<Double> in
            let p = Double(value ?? 0), cap = Double(min(max(0, move), 0.75))
            return max(-1.5, p - cap)...min(1.5, p + cap)
        }
        // Dividing by a power of two and multiplying by its inverse give the same double, both exact.
        let step = Double(Response.step)
        return step.significandBitPattern == 0
            ? balancedSolve(BalancedMultiplying.self, step: step, curves: curves, terms: terms, touching: touching, p0: p0,
                            bounds: bounds, original: original, frames: prior.count, keys: keys)
            : balancedSolve(BalancedDividing.self, step: step, curves: curves, terms: terms, touching: touching, p0: p0,
                            bounds: bounds, original: original, frames: prior.count, keys: keys)
    }

    /// `balancedLevels` from its tables, reading the curves by `Placing`.
    static func balancedSolve<Placing: BalancedPlacing>(_: Placing.Type, step: Double, curves: [Float], terms: [BalancedTerm],
                                                        touching: [[Int]], p0: [Double], bounds: [ClosedRange<Double>],
                                                        original: [Float?], frames: Int, keys: [String]) -> [Float?] {
        var result = original
        return curves.withUnsafeBufferPointer { curves in
            let reader = BalancedReader<Placing>(curve: curves.baseAddress!, step: step)
            // Every term of a cost is at least zero, or NaN, when no edge weighs less than zero, and adding one never
            // lowers a sum, so a candidate whose cost has reached the best so far cannot replace it: its sum stops
            // there. Before any logarithm, the terms' lower bounds are summed: a candidate whose bound, or any part of
            // it, passes the best by far more than every rounding in either sum (`BalancedLoss.margin`) cannot
            // replace it either. The cost a search starts from, and every total compared, is summed whole (`.nan`
            // stops nothing).
            let prunes = terms.allSatisfy { $0.weight >= 0 && $0.lightnessWeight >= 0 }
            let most = touching.reduce(0) { max($0, $1.count) }
            let scratch = UnsafeMutablePointer<Double>.allocate(capacity: 2 * max(most, terms.count))
            defer { scratch.deallocate() }
            // A frame's edges as its search reads them: the neighbour's level and lightness hold still through it.
            let sides = UnsafeMutablePointer<BalancedSide>.allocate(capacity: max(1, most))
            defer { sides.deallocate() }
            var counted = [Bool](repeating: false, count: terms.count)
            var levels = original.map { Double($0 ?? 0) }
            // Each frame's last search: the levels it read, its own first, and the level it found.
            var searched = [Double?](repeating: nil, count: frames)
            var readStart = [Int](repeating: 0, count: frames + 1)
            for i in 0..<frames { readStart[i + 1] = readStart[i] + 1 + touching[i].count }
            let reads = UnsafeMutablePointer<UInt64>.allocate(capacity: max(1, readStart[frames]))
            defer { reads.deallocate() }
            return terms.withUnsafeBufferPointer { terms in
                p0.withUnsafeBufferPointer { p0 in
                    levels.withUnsafeMutableBufferPointer { p in
                        for members in groups(terms.map { ($0.i, $0.j) }, count: frames) {
                            // Stable identities also resolve ties when a roll is supplied in reverse order.
                            let group = members.sorted { keys[$0] < keys[$1] }
                            // The group's edges, each once, in order; an edge's frames share its group.
                            var indices: [Int] = []
                            for i in group {
                                for k in touching[i] where !counted[k] {
                                    counted[k] = true
                                    indices.append(k)
                                }
                            }
                            indices.sort()
                            for i in group { p[i] = min(bounds[i].upperBound, max(bounds[i].lowerBound, p0[i])) }
                            group.withUnsafeBufferPointer { group in
                                indices.withUnsafeBufferPointer { indices in
                                    @inline(__always)
                                    func total() -> Double {
                                        balancedTotal(0, below: .nan, group: group, indices: indices, levels: p, prior: p0,
                                                      terms: terms, reader: reader, scratch: scratch)
                                    }
                                    // The total that ends a round is the next round's first, of the same levels.
                                    var before = total()
                                    for _ in 0..<100 {
                                        // A sweep in the group's order, then one back. A frame's search reads only
                                        // its own level and its neighbours' levels, so where none has changed since
                                        // its last search, to the bit, that search's answer stands.
                                        for pass in 0..<2 {
                                            for position in group.indices {
                                                let i = group[pass == 0 ? position : group.count - 1 - position]
                                                let read = reads + readStart[i]
                                                var same = searched[i] != nil && read[0] == p[i].bitPattern
                                                read[0] = p[i].bitPattern
                                                for (n, k) in touching[i].enumerated() {
                                                    let level = (terms[k].i == i ? p[terms[k].j] : p[terms[k].i]).bitPattern
                                                    same = same && read[n + 1] == level
                                                    read[n + 1] = level
                                                }
                                                if same, let level = searched[i] { p[i] = level; continue }
                                                for (n, k) in touching[i].enumerated() {
                                                    let e = terms[k]
                                                    // `differences(e, x, other)` for the earlier frame,
                                                    // `differences(e, other, x)` for the later: each difference the
                                                    // later's less the earlier's, the same but for its sign (and a
                                                    // zero's), which squaring drops.
                                                    sides[n] = e.i == i
                                                        ? BalancedSide(weight: e.weight, lightnessWeight: e.lightnessWeight,
                                                                       exposureDifference: e.exposureDifference, sign: -1, other: p[e.j],
                                                                       otherLight: reader.light(e.later, e.laterCount, p[e.j]),
                                                                       start: e.earlier, count: e.earlierCount)
                                                        : BalancedSide(weight: e.weight, lightnessWeight: e.lightnessWeight,
                                                                       exposureDifference: e.exposureDifference, sign: 1, other: p[e.i],
                                                                       otherLight: reader.light(e.earlier, e.earlierCount, p[e.i]),
                                                                       start: e.later, count: e.laterCount)
                                                }
                                                p[i] = balancedFrame(p[i], bounds[i], own: p0[i], sides: sides, count: touching[i].count,
                                                                     reader: reader, scratch: scratch, prunes: prunes)
                                                searched[i] = p[i]
                                            }
                                        }
                                        // Coordinate descent is slow along the common exposure direction on stiff edges.
                                        // `max()` and `min()` of the frames' room below and above, in their order.
                                        var lo = bounds[group[0]].lowerBound - p[group[0]], hi = bounds[group[0]].upperBound - p[group[0]]
                                        for i in group.dropFirst() {
                                            let below = bounds[i].lowerBound - p[i], above = bounds[i].upperBound - p[i]
                                            if lo < below { lo = below }
                                            if above < hi { hi = above }
                                        }
                                        let offset = balancedOffset(lo...hi, group: group, indices: indices, levels: p, prior: p0,
                                                                    terms: terms, reader: reader, scratch: scratch, prunes: prunes)
                                        for i in group { p[i] += offset }
                                        let after = total()
                                        if before - after < 1e-10 { break }
                                        before = after
                                    }
                                }
                            }
                            for i in group { result[i] = Float(p[i]) }
                        }
                        return result
                    }
                }
            }
        }
    }

    /// Search the whole interval first, then refine the best basin. Include both bounds and the incumbent exactly,
    /// including at a response knot. `loss` is told the cost to beat, `.nan` when `prunes` is false.
    @inline(__always)
    static func balancedMinimum(_ current: Double, _ limits: ClosedRange<Double>, prunes: Bool,
                                _ loss: (_ x: Double, _ below: Double) -> Double) -> Double {
        var best = current, cost = loss(current, .nan)
        var step = (limits.upperBound - limits.lowerBound) / 12
        for k in 0...12 {
            let x = min(limits.upperBound, limits.lowerBound + Double(k) * step)
            let c = loss(x, prunes ? cost : .nan)
            if c < cost { best = x; cost = c }
        }
        while step > 1.0 / 65536 {
            step /= 4
            let center = best
            for k in -3...3 where k != 0 {
                let x = center + Double(k) * step
                if limits.contains(x) {
                    let c = loss(x, prunes ? cost : .nan)
                    if c < cost { best = x; cost = c }
                }
            }
        }
        return best
    }

    /// `balancedMinimum`, the same candidates tried in the same order, for a `loss` with a cheap `screen` below it
    /// (the lower bounds of `BalancedLoss`) when `prunes`: a candidate whose screen passes the cost to beat by
    /// `BalancedLoss.margin` cannot beat it, so it is not tried. The screens of a batch of candidates, the first 13
    /// and then each 6 about the best, are worked out together and without a branch before any is tried, against the
    /// cost before the batch: never below the cost when each is tried.
    @inline(__always)
    static func balancedScreenedMinimum(_ current: Double, _ limits: ClosedRange<Double>, prunes: Bool,
                                        screen: (_ x: Double) -> Double,
                                        _ loss: (_ x: Double, _ below: Double) -> Double) -> Double {
        var best = current, cost = loss(current, .nan)
        var step = (limits.upperBound - limits.lowerBound) / 12
        return withUnsafeTemporaryAllocation(of: Double.self, capacity: 26) { buffer -> Double in
            let xs = buffer.baseAddress!, screens = xs + 13
            @inline(__always)
            func tryValue(_ n: Int, past limit: Double) {
                guard !(screens[n] >= limit) else { return }
                let c = loss(xs[n], prunes ? cost : .nan)
                if c < cost { best = xs[n]; cost = c }
            }
            for k in 0...12 {
                xs[k] = min(limits.upperBound, limits.lowerBound + Double(k) * step)
                screens[k] = screen(xs[k])
            }
            var limit = prunes ? cost * BalancedLoss.margin : .nan
            for k in 0...12 { tryValue(k, past: limit) }
            while step > 1.0 / 65536 {
                step /= 4
                let center = best
                for n in 0..<6 {
                    xs[n] = center + Double(n < 3 ? n - 3 : n - 2) * step
                    screens[n] = screen(xs[n])
                }
                limit = prunes ? cost * BalancedLoss.margin : .nan
                for n in 0..<6 where limits.contains(xs[n]) { tryValue(n, past: limit) }
            }
            return best
        }
    }

    /// One frame's level in `balancedLevels`, from `current` within `limits`, its edges (`sides`) read with their
    /// other frames' levels held.
    @inline(never)
    static func balancedFrame<Placing>(_ current: Double, _ limits: ClosedRange<Double>, own: Double, sides: UnsafePointer<BalancedSide>,
                                       count: Int, reader: BalancedReader<Placing>, scratch: UnsafeMutablePointer<Double>,
                                       prunes: Bool) -> Double {
        if count == 1 {
            // The loop below with one edge, its terms held in registers.
            let side = sides[0]
            // Both stops in one test, which a candidate passes or fails unpredictably: `lower` is past `bound` too
            // where `cost` is.
            return balancedScreenedMinimum(current, limits, prunes: prunes, screen: { x in
                let d = x - own
                let ev = (side.exposureDifference + side.sign * (x - side.other)) / 0.25
                let difference = side.sign * (reader.light(side.start, side.count, x) - side.otherLight)
                return d * d + BalancedLoss.lowerTerm(side.weight, side.lightnessWeight, ev, difference)
            }) { x, bound in
                let d = x - own
                let cost = d * d
                let ev = (side.exposureDifference + side.sign * (x - side.other)) / 0.25
                let difference = side.sign * (reader.light(side.start, side.count, x) - side.otherLight)
                let lower = cost + BalancedLoss.lowerTerm(side.weight, side.lightnessWeight, ev, difference)
                if cost >= bound || lower >= bound * BalancedLoss.margin { return lower }
                return cost + BalancedLoss.term(side.weight, side.lightnessWeight, ev, difference)
            }
        }
        return balancedMinimum(current, limits, prunes: prunes) { x, bound in
            let d = x - own
            var cost = d * d
            if cost >= bound { return cost }
            let limit = bound * BalancedLoss.margin
            var lower = cost
            for n in 0..<count {
                let side = sides[n]
                let ev = (side.exposureDifference + side.sign * (x - side.other)) / 0.25
                let difference = side.sign * (reader.light(side.start, side.count, x) - side.otherLight)
                scratch[2 &* n] = ev; scratch[2 &* n &+ 1] = difference
                lower += BalancedLoss.lowerTerm(side.weight, side.lightnessWeight, ev, difference)
                if lower >= limit { return lower }
            }
            for n in 0..<count {
                cost += BalancedLoss.term(sides[n].weight, sides[n].lightnessWeight, scratch[2 &* n], scratch[2 &* n &+ 1])
                if cost >= bound { return cost }
            }
            return cost
        }
    }

    /// The offset `balancedLevels` moves a group's levels by together, within `limits`.
    @inline(never)
    static func balancedOffset<Placing>(_ limits: ClosedRange<Double>, group: UnsafeBufferPointer<Int>, indices: UnsafeBufferPointer<Int>,
                                        levels p: UnsafeMutableBufferPointer<Double>, prior p0: UnsafeBufferPointer<Double>,
                                        terms: UnsafeBufferPointer<BalancedTerm>, reader: BalancedReader<Placing>,
                               scratch: UnsafeMutablePointer<Double>, prunes: Bool) -> Double {
        // A group of two frames and one edge, a pair alone, screens its candidates.
        if group.count == 2, indices.count == 1 {
            let e = terms[indices[0]], a = group[0], b = group[1]
            return balancedScreenedMinimum(0, limits, prunes: prunes, screen: { offset in
                let da = p[a] + offset - p0[a], db = p[b] + offset - p0[b]
                let (ev, difference) = reader.differences(e, p[e.i] + offset, p[e.j] + offset)
                return da * da + db * db + BalancedLoss.lowerTerm(e.weight, e.lightnessWeight, ev, difference)
            }) { offset, bound in
                balancedTotal(offset, below: bound, group: group, indices: indices, levels: p, prior: p0, terms: terms,
                              reader: reader, scratch: scratch)
            }
        }
        return balancedMinimum(0, limits, prunes: prunes) { offset, bound in
            balancedTotal(offset, below: bound, group: group, indices: indices, levels: p, prior: p0, terms: terms,
                          reader: reader, scratch: scratch)
        }
    }

    /// A group's whole cost in `balancedLevels` with every level moved by `offset`, which stops past `bound` as a
    /// frame's does.
    @inline(__always)
    static func balancedTotal<Placing>(_ offset: Double, below bound: Double, group: UnsafeBufferPointer<Int>,
                                       indices: UnsafeBufferPointer<Int>, levels p: UnsafeMutableBufferPointer<Double>,
                                       prior p0: UnsafeBufferPointer<Double>, terms: UnsafeBufferPointer<BalancedTerm>,
                                       reader: BalancedReader<Placing>,
                              scratch: UnsafeMutablePointer<Double>) -> Double {
        var sum = 0.0
        for i in group {
            let d = p[i] + offset - p0[i]; sum += d * d
        }
        if sum >= bound { return sum }
        var lower = sum
        for (n, k) in indices.enumerated() {
            let e = terms[k]
            let (ev, difference) = reader.differences(e, p[e.i] + offset, p[e.j] + offset)
            scratch[2 &* n] = ev; scratch[2 &* n &+ 1] = difference
            lower += BalancedLoss.lowerTerm(e.weight, e.lightnessWeight, ev, difference)
            if lower >= bound * BalancedLoss.margin { return lower }
        }
        for (n, k) in indices.enumerated() {
            sum += BalancedLoss.term(terms[k].weight, terms[k].lightnessWeight, scratch[2 &* n], scratch[2 &* n &+ 1])
            if sum >= bound { return sum }
        }
        return sum
    }

    /// A `BalancedEdge` as `balancedLevels` reads it: its frames, its weight shared by their degrees, its terms,
    /// and where its earlier and later lightness curves start in the curve table and how long they are.
    struct BalancedTerm {
        let i: Int, j: Int
        let weight: Double
        let exposureDifference: Double
        let lightnessWeight: Double
        let earlier: Int, earlierCount: Int
        let later: Int, laterCount: Int
    }

    /// A `BalancedTerm` as a search of one of its frames reads it: its weights and exposure difference, -1 when that
    /// frame is the earlier and 1 when the later, the other frame's level and lightness there, and where the searched
    /// frame's lightness curve starts and how long it is.
    struct BalancedSide {
        let weight: Double, lightnessWeight: Double
        let exposureDifference: Double
        let sign: Double
        let other: Double, otherLight: Double
        let start: Int, count: Int
    }

    /// Where a level falls on the response grid, `x / step`: `BalancedMultiplying` where multiplying by the step's
    /// inverse gives the same double, a power of two, `BalancedDividing` otherwise.
    protocol BalancedPlacing {
        static func place(_ x: Double, step: Double, perStep: Double) -> Double
    }

    enum BalancedMultiplying: BalancedPlacing {
        @inline(__always)
        static func place(_ x: Double, step: Double, perStep: Double) -> Double { x * perStep }
    }

    enum BalancedDividing: BalancedPlacing {
        @inline(__always)
        static func place(_ x: Double, step: Double, perStep: Double) -> Double { x / step }
    }

    /// `balancedLevels`' curve table read as `BalancedEdge.loss` reads a response.
    struct BalancedReader<Placing: BalancedPlacing> {
        let curve: UnsafePointer<Float>
        let step: Double
        let perStep: Double

        init(curve: UnsafePointer<Float>, step: Double) {
            self.curve = curve
            self.step = step
            perStep = 1 / step
        }

        /// The lightness curve starting at `start`, `count` long, at `x`.
        @inline(__always)
        func light(_ start: Int, _ count: Int, _ x: Double) -> Double {
            let t = Placing.place(x + Double(AutoPrint.bound), step: step, perStep: perStep)
            let k = min(max(0, Int(t)), count - 2)
            return Double(curve[start &+ k]) + (t - Double(k)) * Double(curve[start &+ k &+ 1] - curve[start &+ k])
        }

        /// The edge's exposure difference at `p` and `q`, and its lightness difference before the division by 10.
        @inline(__always)
        func differences(_ e: BalancedTerm, _ p: Double, _ q: Double) -> (ev: Double, difference: Double) {
            let ev = (e.exposureDifference + (q - p)) / 0.25
            return (ev, light(e.later, e.laterCount, q) - light(e.earlier, e.earlierCount, p))
        }
    }

    /// `BalancedEdge.loss`'s terms, and a bound below them.
    enum BalancedLoss {
        /// How far past the best a lower bound must reach to stop a sum: far more than every rounding in either.
        static let margin = 1 + 1e-6

        /// `BalancedEdge.loss` from its differences.
        @inline(__always)
        static func term(_ weight: Double, _ lightnessWeight: Double, _ ev: Double, _ difference: Double) -> Double {
            let l = difference / 10
            return weight * (log1p(ev * ev) + lightnessWeight * log1p(l * l))
        }

        /// Below `term`: `log1p(y)` is at least `2y / (2 + y)` for `y >= 0`, the two over one denominator. It takes the
        /// lightness difference before its division by 10, multiplied by 0.1 instead: within an ulp or two of it,
        /// which `margin` covers.
        @inline(__always)
        static func lowerTerm(_ weight: Double, _ lightnessWeight: Double, _ ev: Double, _ difference: Double) -> Double {
            let l = difference * 0.1
            let a = ev * ev, b = l * l
            return weight * (2 * (a * (2 + b) + lightnessWeight * b * (2 + a)) / ((2 + a) * (2 + b)))
        }
    }
}

import ArgentCore
import Foundation

extension SequenceAims {
    static func ownLevel(_ analysis: ExposureAnalysis, parameters: Parameters) -> Float {
        AutoPrint.levelStops(parameters.faceReliability ? reliablyWeighted(analysis) : analysis)
    }

    static func usableLinks(_ links: [Link], own: [Float?], parameters: Parameters) -> [Link] {
        links.filter { link in
            own.indices.contains(link.earlier) && own.indices.contains(link.later) && link.earlier < link.later
                && own[link.earlier] != nil && own[link.later] != nil && link.shift.isFinite
                && link.confidence.isFinite && link.confidence > 0 && link.confidence >= parameters.minimumConfidence
        }.sorted(by: precedes)
    }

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

    static func groups(_ links: [Link], count: Int) -> [[Int]] {
        groups(links.map { ($0.earlier, $0.later) }, count: count)
    }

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

    static func exposureOffsets(_ group: [Int], links: [Link]) -> [Float] {
        let n = group.count
        guard n > 1 else { return [Float](repeating: 0, count: n) }
        let position = Dictionary(uniqueKeysWithValues: group.enumerated().map { ($1, $0) })
        let inside = links.compactMap { link -> (p: Int, q: Int, c: Double, s: Double)? in
            guard let p = position[link.earlier], let q = position[link.later] else { return nil }
            return (p, q, Double(link.confidence), Double(link.shift))
        }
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

    static let searchStep: Float = 1.0 / 1024
    static let coarseSteps = 16
    static let settled: Float = 1e-4
    static let maximumSweeps = 100

    static func renderedLevels(_ own: [Float?], links: [RenderedLink], parameters: Parameters) -> (levels: [Float?], residual: [Float?]) {
        var levels = own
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

    static func reliablyWeighted(_ analysis: ExposureAnalysis) -> ExposureAnalysis {
        var weighted = analysis
        for k in weighted.faces.indices { weighted.faces[k].area *= reliability(weighted.faces[k]) }
        return weighted
    }
}

extension SequenceAims {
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
        let step = Double(Response.step)
        return step.significandBitPattern == 0
            ? balancedSolve(BalancedMultiplying.self, step: step, curves: curves, terms: terms, touching: touching, p0: p0,
                            bounds: bounds, original: original, frames: prior.count, keys: keys)
            : balancedSolve(BalancedDividing.self, step: step, curves: curves, terms: terms, touching: touching, p0: p0,
                            bounds: bounds, original: original, frames: prior.count, keys: keys)
    }

    private struct SolverRead<Value>: @unchecked Sendable {
        let value: Value
    }

    private struct SolverWrite<Element>: @unchecked Sendable {
        let ptr: UnsafeMutablePointer<Element>
        @inline(__always) func store(_ value: Element, at index: Int) { ptr[index] = value }
    }

    private struct BalancedGroupTask: Sendable {
        let globalMembers: [Int]
        let localP0: [Double]
        let localBounds: [ClosedRange<Double>]
        let localTerms: [BalancedTerm]
        let touchStart: [Int]
        let touchIdx: [Int]
    }

    private static func solveBalancedGroup<Placing: BalancedPlacing>(
        _: Placing.Type, _ task: BalancedGroupTask, step: Double, prunes: Bool,
        curvePtr: UnsafePointer<Float>
    ) -> [Float] {
        let m = task.globalMembers.count
        let edgeCount = task.localTerms.count
        let reader = BalancedReader<Placing>(curve: curvePtr, step: step)
        var most = 0
        for i in 0..<m {
            let c = task.touchStart[i &+ 1] &- task.touchStart[i]
            if c > most { most = c }
        }
        let maxTouch = max(1, most)
        let scratchCap = max(4 &* maxTouch, edgeCount &+ m &* 2)
        let totalReads = m &+ task.touchIdx.count

        @inline(__always) func align16(_ n: Int) -> Int { (n &+ 15) & ~15 }
        let dblOff = 0
        let dblCount = scratchCap &+ m &* 2
        let sideOff = align16(dblCount &* MemoryLayout<Double>.stride)
        let u64Off = align16(sideOff &+ maxTouch &* MemoryLayout<BalancedSide>.stride)
        let i32Off = align16(u64Off &+ max(1, totalReads) &* MemoryLayout<UInt64>.stride)
        let totalBytes = i32Off &+ (m &* 2 &+ 1) &* MemoryLayout<Int32>.stride

        var localLevels = [Double](unsafeUninitializedCapacity: m) { buf, initCount in
            for i in 0..<m {
                buf[i] = min(task.localBounds[i].upperBound, max(task.localBounds[i].lowerBound, task.localP0[i]))
            }
            initCount = m
        }

        withUnsafeTemporaryAllocation(byteCount: totalBytes, alignment: 16) { slab in
            let base = slab.baseAddress!
            let scratch = base.advanced(by: dblOff).assumingMemoryBound(to: Double.self)
            let searchedVal = scratch + scratchCap
            let frameFrac = searchedVal + m
            let sides = base.advanced(by: sideOff).assumingMemoryBound(to: BalancedSide.self)
            let reads = base.advanced(by: u64Off).assumingMemoryBound(to: UInt64.self)
            let searchedFlag = base.advanced(by: i32Off).assumingMemoryBound(to: Int32.self)
            let frameK = searchedFlag + m
            for i in 0..<m { searchedFlag[i] = 0 }

            task.localTerms.withUnsafeBufferPointer { localTerms in
                task.localP0.withUnsafeBufferPointer { localP0 in
                    task.touchStart.withUnsafeBufferPointer { tStartBuf in
                        task.touchIdx.withUnsafeBufferPointer { tIdxBuf in
                            localLevels.withUnsafeMutableBufferPointer { p in
                                let termsPtr = localTerms.baseAddress!
                                let p0Ptr = localP0.baseAddress!
                                let pPtr = p.baseAddress!
                                let tStart = tStartBuf.baseAddress!
                                let tIdx = tIdxBuf.baseAddress!

                                @inline(__always)
                                func total() -> Double {
                                    balancedTotal(0, below: .nan, frameCount: m, edgeCount: edgeCount, levels: pPtr, prior: p0Ptr,
                                                  terms: termsPtr, reader: reader, scratch: scratch)
                                }
                                var before = total()
                                for _ in 0..<100 {
                                    for pass in 0..<2 {
                                        for position in 0..<m {
                                            let i = pass == 0 ? position : (m &- 1 &- position)
                                            let beg = tStart[i], end = tStart[i &+ 1]
                                            let cnt = end &- beg
                                            let read = reads + (i &+ beg)
                                            let piBits = pPtr[i].bitPattern
                                            var same = searchedFlag[i] != 0 && read[0] == piBits
                                            read[0] = piBits
                                            for n in 0..<cnt {
                                                let e = termsPtr[tIdx[beg &+ n]]
                                                let level = (e.i == i ? pPtr[e.j] : pPtr[e.i]).bitPattern
                                                same = same && read[n &+ 1] == level
                                                read[n &+ 1] = level
                                            }
                                            if same { pPtr[i] = searchedVal[i]; continue }
                                            for n in 0..<cnt {
                                                let e = termsPtr[tIdx[beg &+ n]]
                                                if e.i == i {
                                                    let pj = pPtr[e.j]
                                                    sides[n] = BalancedSide(
                                                        weight: e.weight, wLW: e.weight * e.lightnessWeight,
                                                        evBase: (e.exposureDifference + pj) * 4.0, evSlope: -4.0,
                                                        sign: -1.0, otherLight: reader.light(e.later, e.laterCount, pj),
                                                        curveBase: curvePtr + e.earlier, count: e.earlierCount
                                                    )
                                                } else {
                                                    let pi = pPtr[e.i]
                                                    sides[n] = BalancedSide(
                                                        weight: e.weight, wLW: e.weight * e.lightnessWeight,
                                                        evBase: (e.exposureDifference - pi) * 4.0, evSlope: 4.0,
                                                        sign: 1.0, otherLight: reader.light(e.earlier, e.earlierCount, pi),
                                                        curveBase: curvePtr + e.later, count: e.laterCount
                                                    )
                                                }
                                            }
                                            let solved = balancedFrame(pPtr[i], task.localBounds[i], own: p0Ptr[i],
                                                                       sides: sides, count: cnt,
                                                                       reader: reader, scratch: scratch, prunes: prunes)
                                            pPtr[i] = solved
                                            searchedVal[i] = solved
                                            searchedFlag[i] = 1
                                        }
                                    }
                                    var lo = task.localBounds[0].lowerBound - pPtr[0], hi = task.localBounds[0].upperBound - pPtr[0]
                                    for i in 1..<m {
                                        let below = task.localBounds[i].lowerBound - pPtr[i], above = task.localBounds[i].upperBound - pPtr[i]
                                        if lo < below { lo = below }
                                        if above < hi { hi = above }
                                    }
                                    let (offset, after) = balancedOffset(lo...hi, frameCount: m, edgeCount: edgeCount,
                                                                         levels: pPtr, prior: p0Ptr, terms: termsPtr,
                                                                         reader: reader, scratch: scratch,
                                                                         frameK: frameK, frameFrac: frameFrac, prunes: prunes)
                                    if offset != 0 {
                                        for i in 0..<m { pPtr[i] += offset }
                                    }
                                    if before - after < 1e-10 { break }
                                    before = after
                                }
                            }
                        }
                    }
                }
            }
        }
        return [Float](unsafeUninitializedCapacity: m) { buf, initCount in
            for i in 0..<m { buf[i] = Float(localLevels[i]) }
            initCount = m
        }
    }

    static func balancedSolve<Placing: BalancedPlacing>(_: Placing.Type, step: Double, curves: [Float], terms: [BalancedTerm],
                                                        touching: [[Int]], p0: [Double], bounds: [ClosedRange<Double>],
                                                        original: [Float?], frames: Int, keys: [String]) -> [Float?] {
        var result = original
        let rawGroups = groups(terms.map { ($0.i, $0.j) }, count: frames)
        guard !rawGroups.isEmpty else { return result }

        var counted = [Bool](repeating: false, count: terms.count)
        var globalToLocal = [Int](repeating: -1, count: frames)
        var edgeToLocal = [Int](repeating: -1, count: terms.count)
        var tasks: [BalancedGroupTask] = []
        tasks.reserveCapacity(rawGroups.count)

        for members in rawGroups {
            let group = members.sorted { keys[$0] < keys[$1] }
            for (pos, g) in group.enumerated() { globalToLocal[g] = pos }
            var indices: [Int] = []
            for i in group {
                for k in touching[i] where !counted[k] {
                    counted[k] = true
                    indices.append(k)
                }
            }
            indices.sort()
            var localTerms: [BalancedTerm] = []
            localTerms.reserveCapacity(indices.count)
            for (lk, k) in indices.enumerated() {
                edgeToLocal[k] = lk
                let t = terms[k]
                localTerms.append(BalancedTerm(
                    i: globalToLocal[t.i], j: globalToLocal[t.j],
                    weight: t.weight, exposureDifference: t.exposureDifference,
                    lightnessWeight: t.lightnessWeight,
                    earlier: t.earlier, earlierCount: t.earlierCount,
                    later: t.later, laterCount: t.laterCount
                ))
            }
            var touchStart: [Int] = []
            touchStart.reserveCapacity(group.count &+ 1)
            var touchIdx: [Int] = []
            touchIdx.reserveCapacity(indices.count &* 2)
            var localP0: [Double] = []
            localP0.reserveCapacity(group.count)
            var localBounds: [ClosedRange<Double>] = []
            localBounds.reserveCapacity(group.count)
            touchStart.append(0)
            for g in group {
                localP0.append(p0[g])
                localBounds.append(bounds[g])
                for k in touching[g] { touchIdx.append(edgeToLocal[k]) }
                touchStart.append(touchIdx.count)
            }
            tasks.append(BalancedGroupTask(globalMembers: group, localP0: localP0, localBounds: localBounds,
                                           localTerms: localTerms, touchStart: touchStart, touchIdx: touchIdx))
        }

        let prunes = terms.allSatisfy { $0.weight >= 0 && $0.lightnessWeight >= 0 }

        curves.withUnsafeBufferPointer { curveBuf in
            let curvePtr = curveBuf.baseAddress!
            if tasks.count == 1 {
                let solved = solveBalancedGroup(Placing.self, tasks[0], step: step, prunes: prunes, curvePtr: curvePtr)
                for (pos, g) in tasks[0].globalMembers.enumerated() { result[g] = solved[pos] }
            } else {
                var outputs = [[Float]](repeating: [], count: tasks.count)
                let readCurve = SolverRead(value: curvePtr)
                let readTasks = SolverRead(value: tasks)
                outputs.withUnsafeMutableBufferPointer { outBuf in
                    let out = SolverWrite(ptr: outBuf.baseAddress!)
                    DispatchQueue.concurrentPerform(iterations: tasks.count) { t in
                        out.store(solveBalancedGroup(Placing.self, readTasks.value[t], step: step, prunes: prunes, curvePtr: readCurve.value), at: t)
                    }
                }
                for (t, task) in tasks.enumerated() {
                    let solved = outputs[t]
                    for (pos, g) in task.globalMembers.enumerated() { result[g] = solved[pos] }
                }
            }
        }
        return result
    }

    @inline(__always)
    static func balancedMinimumWithCost(_ current: Double, _ limits: ClosedRange<Double>, prunes: Bool,
                                        _ loss: (_ x: Double, _ below: Double) -> Double) -> (Double, Double) {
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
        return (best, cost)
    }

    @inline(__always)
    static func balancedMinimum(_ current: Double, _ limits: ClosedRange<Double>, prunes: Bool,
                                _ loss: (_ x: Double, _ below: Double) -> Double) -> Double {
        balancedMinimumWithCost(current, limits, prunes: prunes, loss).0
    }

    @inline(__always)
    static func balancedScreenedMinimum(_ current: Double, _ limits: ClosedRange<Double>, prunes: Bool,
                                        screen: (_ x: Double) -> Double,
                                        _ loss: (_ x: Double, _ below: Double) -> Double) -> (Double, Double) {
        var best = current, cost = loss(current, .nan)
        var step = (limits.upperBound - limits.lowerBound) / 12
        return withUnsafeTemporaryAllocation(of: Double.self, capacity: 26) { buffer -> (Double, Double) in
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
            return (best, cost)
        }
    }

    @inline(never)
    static func balancedFrame<Placing>(_ current: Double, _ limits: ClosedRange<Double>, own: Double, sides: UnsafePointer<BalancedSide>,
                                       count: Int, reader: BalancedReader<Placing>, scratch: UnsafeMutablePointer<Double>,
                                       prunes: Bool) -> Double {
        let boundShift = Double(AutoPrint.bound)
        let perStep = reader.perStep
        let lo = limits.lowerBound, hi = limits.upperBound

        if count == 1 {
            let side = sides[0]
            let cBase = side.curveBase
            let maxK = side.count &- 2
            let scale01 = side.sign * 0.1
            let w2 = 2.0 * side.weight, v2 = 2.0 * side.wLW
            let slE = side.evSlope

            @inline(__always)
            func evalLoss1(_ x: Double, _ bound: Double) -> Double {
                let d = x - own
                let cost = d * d
                if cost >= bound { return cost }
                let ev = side.evBase + slE * x
                let t = Placing.place(x + boundShift, step: reader.step, perStep: perStep)
                let k = min(max(0, Int(t)), maxK)
                let light = Double(cBase[k]) + (t - Double(k)) * Double(cBase[k &+ 1] - cBase[k])
                let l = (light - side.otherLight) * scale01
                let a = ev * ev, b = l * l
                let lower = cost + BalancedLoss.lowerTermAB(side.weight, side.wLW, a, b)
                if lower >= bound * BalancedLoss.margin { return lower }
                return cost + side.weight * log1p(a) + side.wLW * log1p(b)
            }

            @inline(__always)
            func newton1(_ start: Double, _ wLo: Double, _ wHi: Double) -> (Double, Bool) {
                var x = min(wHi, max(wLo, start))
                for _ in 0..<8 {
                    let t = Placing.place(x + boundShift, step: reader.step, perStep: perStep)
                    let k = min(max(0, Int(t)), maxK)
                    let c0 = cBase[k]
                    let dy = Double(cBase[k &+ 1] - c0) * scale01
                    let l = (Double(c0) - side.otherLight) * scale01 + (t - Double(k)) * dy
                    let slL = dy * perStep
                    let ev = side.evBase + slE * x
                    let ev2 = ev * ev, invE = 1.0 / (1.0 + ev2)
                    let l2 = l * l, invL = 1.0 / (1.0 + l2)
                    let g = 2.0 * (x - own) + w2 * slE * ev * invE + v2 * slL * l * invL
                    if abs(g) <= 1e-11 { return (x, true) }
                    let h = 2.0 + w2 * slE * slE * (1.0 - ev2) * (invE * invE) + v2 * slL * slL * (1.0 - l2) * (invL * invL)
                    if h <= 1e-9 { return (x, false) }
                    let next = min(wHi, max(wLo, x - g / h))
                    let dx = abs(next - x)
                    x = next
                    if dx <= 1e-8 { return (x, true) }
                }
                return (x, false)
            }

            var best = current
            var cost = evalLoss1(current, .nan)
            if cost == 0 { return best }
            var (xN, conv) = newton1(current, lo, hi)
            if xN != current {
                let cN = evalLoss1(xN, prunes ? cost : .nan)
                if cN < cost { best = xN; cost = cN }
            }
            let coarseStep = (hi - lo) / 12.0
            var coarseBeat = false
            for idx in 0...12 {
                let x = min(hi, lo + Double(idx) * coarseStep)
                let c = evalLoss1(x, prunes ? cost : .nan)
                if c < cost { best = x; cost = c; coarseBeat = true }
            }
            if coarseBeat {
                let wLo = max(lo, best - coarseStep), wHi = min(hi, best + coarseStep)
                (xN, conv) = newton1(best, wLo, wHi)
                if xN != best {
                    let cN = evalLoss1(xN, prunes ? cost : .nan)
                    if cN < cost { best = xN; cost = cN }
                }
            }
            if !conv {
                var st = coarseStep
                while st > 1.0 / 65536 {
                    st /= 4
                    let center = best
                    for k in -3...3 where k != 0 {
                        let x = center + Double(k) * st
                        if limits.contains(x) {
                            let c = evalLoss1(x, prunes ? cost : .nan)
                            if c < cost { best = x; cost = c }
                        }
                    }
                }
            }
            return best
        }

        var uniformCount = sides[0].count
        for n in 1..<count {
            if sides[n].count != uniformCount { uniformCount = -1; break }
        }
        if uniformCount >= 2 {
            let maxK = uniformCount &- 2
            let aBuf = scratch
            let bBuf = scratch + count
            let y0Buf = bBuf + count
            let dyBuf = y0Buf + count
            var cachedK = -1

            @inline(__always)
            func loadSeg(_ k: Int) {
                if k != cachedK {
                    cachedK = k
                    for n in 0..<count {
                        let s = sides[n]
                        let cBase = s.curveBase
                        let c0 = cBase[k]
                        let sc = s.sign * 0.1
                        y0Buf[n] = (Double(c0) - s.otherLight) * sc
                        dyBuf[n] = Double(cBase[k &+ 1] - c0) * sc
                    }
                }
            }

            @inline(__always)
            func evalLoss(_ x: Double, _ bound: Double) -> Double {
                let d = x - own
                var cost = d * d
                if cost >= bound { return cost }
                let t = Placing.place(x + boundShift, step: reader.step, perStep: perStep)
                let k = min(max(0, Int(t)), maxK)
                let frac = t - Double(k)
                loadSeg(k)
                let limit = bound * BalancedLoss.margin
                var lower = cost
                for n in 0..<count {
                    let s = sides[n]
                    let ev = s.evBase + s.evSlope * x
                    let l = y0Buf[n] + frac * dyBuf[n]
                    let a = ev * ev, b = l * l
                    aBuf[n] = a; bBuf[n] = b
                    lower += BalancedLoss.lowerTermAB(s.weight, s.wLW, a, b)
                    if lower >= limit { return lower }
                }
                for n in 0..<count {
                    let s = sides[n]
                    cost += s.weight * log1p(aBuf[n]) + s.wLW * log1p(bBuf[n])
                    if cost >= bound { return cost }
                }
                return cost
            }

            @inline(__always)
            func newtonU(_ start: Double, _ wLo: Double, _ wHi: Double) -> (Double, Bool) {
                var x = min(wHi, max(wLo, start))
                for _ in 0..<8 {
                    let t = Placing.place(x + boundShift, step: reader.step, perStep: perStep)
                    let k = min(max(0, Int(t)), maxK)
                    let frac = t - Double(k)
                    loadSeg(k)
                    var g = 2.0 * (x - own)
                    var h = 2.0
                    for n in 0..<count {
                        let s = sides[n]
                        let ev = s.evBase + s.evSlope * x
                        let ev2 = ev * ev
                        let invE = 1.0 / (1.0 + ev2)
                        let slE = s.evSlope
                        let w2 = 2.0 * s.weight
                        g += w2 * slE * ev * invE
                        h += w2 * slE * slE * (1.0 - ev2) * (invE * invE)

                        let l = y0Buf[n] + frac * dyBuf[n]
                        let slL = dyBuf[n] * perStep
                        let l2 = l * l
                        let invL = 1.0 / (1.0 + l2)
                        let v2 = 2.0 * s.wLW
                        g += v2 * slL * l * invL
                        h += v2 * slL * slL * (1.0 - l2) * (invL * invL)
                    }
                    if abs(g) <= 1e-11 { return (x, true) }
                    if h <= 1e-9 { return (x, false) }
                    let next = min(wHi, max(wLo, x - g / h))
                    let dx = abs(next - x)
                    x = next
                    if dx <= 1e-8 { return (x, true) }
                }
                return (x, false)
            }

            var best = current
            var cost = evalLoss(current, .nan)
            if cost == 0 { return best }
            var (xN, conv) = newtonU(current, lo, hi)
            if xN != current {
                let cN = evalLoss(xN, prunes ? cost : .nan)
                if cN < cost { best = xN; cost = cN }
            }
            let coarseStep = (hi - lo) / 12.0
            var coarseBeat = false
            for idx in 0...12 {
                let x = min(hi, lo + Double(idx) * coarseStep)
                let c = evalLoss(x, prunes ? cost : .nan)
                if c < cost { best = x; cost = c; coarseBeat = true }
            }
            if coarseBeat {
                let wLo = max(lo, best - coarseStep), wHi = min(hi, best + coarseStep)
                (xN, conv) = newtonU(best, wLo, wHi)
                if xN != best {
                    let cN = evalLoss(xN, prunes ? cost : .nan)
                    if cN < cost { best = xN; cost = cN }
                }
            }
            if !conv {
                var st = coarseStep
                while st > 1.0 / 65536 {
                    st /= 4
                    let center = best
                    for k in -3...3 where k != 0 {
                        let x = center + Double(k) * st
                        if limits.contains(x) {
                            let c = evalLoss(x, prunes ? cost : .nan)
                            if c < cost { best = x; cost = c }
                        }
                    }
                }
            }
            return best
        }
        return balancedMinimum(current, limits, prunes: prunes) { x, bound in
            let d = x - own
            var cost = d * d
            if cost >= bound { return cost }
            let limit = bound * BalancedLoss.margin
            var lower = cost
            for n in 0..<count {
                let s = sides[n]
                let ev = s.evBase + s.evSlope * x
                let t = Placing.place(x + boundShift, step: reader.step, perStep: reader.perStep)
                let k = min(max(0, Int(t)), s.count &- 2)
                let light = Double(s.curveBase[k]) + (t - Double(k)) * Double(s.curveBase[k &+ 1] - s.curveBase[k])
                let l = s.sign * (light - s.otherLight) * 0.1
                let a = ev * ev, b = l * l
                scratch[2 &* n] = a; scratch[2 &* n &+ 1] = b
                lower += BalancedLoss.lowerTermAB(s.weight, s.wLW, a, b)
                if lower >= limit { return lower }
            }
            for n in 0..<count {
                let s = sides[n]
                cost += s.weight * log1p(scratch[2 &* n]) + s.wLW * log1p(scratch[2 &* n &+ 1])
                if cost >= bound { return cost }
            }
            return cost
        }
    }

    @inline(never)
    static func balancedOffset<Placing>(_ limits: ClosedRange<Double>, frameCount m: Int, edgeCount: Int,
                                        levels p: UnsafePointer<Double>, prior p0: UnsafePointer<Double>,
                                        terms: UnsafePointer<BalancedTerm>, reader: BalancedReader<Placing>,
                                        scratch: UnsafeMutablePointer<Double>,
                                        frameK: UnsafeMutablePointer<Int32>, frameFrac: UnsafeMutablePointer<Double>,
                                        prunes: Bool) -> (Double, Double) {
        var priorA = 0.0, priorB = 0.0
        for i in 0..<m {
            let d = p[i] - p0[i]
            priorA += d * d
            priorB += d
        }
        priorB *= 2.0
        let priorC = Double(m)

        // (p[j] + offset) - (p[i] + offset) == p[j] - p[i], so the EV term is constant across all offset probes!
        var evCostSum = 0.0
        var uniformCount = edgeCount > 0 ? terms[0].earlierCount : 0
        for n in 0..<edgeCount {
            let e = terms[n]
            let ev = (e.exposureDifference + (p[e.j] - p[e.i])) * 4.0
            evCostSum += e.weight * log1p(ev * ev)
            if e.earlierCount != uniformCount || e.laterCount != uniformCount { uniformCount = -1 }
        }
        let boundShift = Double(AutoPrint.bound)
        let curve = reader.curve

        if m == 2 && edgeCount == 1 {
            let e = terms[0]
            let wLW = e.weight * e.lightnessWeight
            return balancedScreenedMinimum(0, limits, prunes: prunes, screen: { offset in
                let base = priorA + offset * (priorB + offset * priorC) + evCostSum
                let l = (reader.light(e.later, e.laterCount, p[e.j] + offset) - reader.light(e.earlier, e.earlierCount, p[e.i] + offset)) * 0.1
                return base + BalancedLoss.lowerTermSingle(wLW, l * l)
            }) { offset, bound in
                let base = priorA + offset * (priorB + offset * priorC) + evCostSum
                if base >= bound { return base }
                let l = (reader.light(e.later, e.laterCount, p[e.j] + offset) - reader.light(e.earlier, e.earlierCount, p[e.i] + offset)) * 0.1
                let b = l * l
                let lower = base + BalancedLoss.lowerTermSingle(wLW, b)
                if lower >= bound * BalancedLoss.margin { return lower }
                return base + wLW * log1p(b)
            }
        }

        if uniformCount >= 2 {
            let maxK = uniformCount &- 2
            let lo = limits.lowerBound, hi = limits.upperBound
            let perStep = reader.perStep

            @inline(__always)
            func evalOffset(_ offset: Double, _ bound: Double) -> Double {
                var sum = priorA + offset * (priorB + offset * priorC) + evCostSum
                if sum >= bound { return sum }
                for i in 0..<m {
                    let t = Placing.place(p[i] + offset + boundShift, step: reader.step, perStep: perStep)
                    let k = min(max(0, Int(t)), maxK)
                    frameK[i] = Int32(k)
                    frameFrac[i] = t - Double(k)
                }
                let limit = bound * BalancedLoss.margin
                var lower = sum
                for n in 0..<edgeCount {
                    let e = terms[n]
                    let kj = Int(frameK[e.j]), fj = frameFrac[e.j]
                    let ki = Int(frameK[e.i]), fi = frameFrac[e.i]
                    let lj = Double(curve[e.later &+ kj]) + fj * Double(curve[e.later &+ kj &+ 1] - curve[e.later &+ kj])
                    let li = Double(curve[e.earlier &+ ki]) + fi * Double(curve[e.earlier &+ ki &+ 1] - curve[e.earlier &+ ki])
                    let l = (lj - li) * 0.1
                    let b = l * l
                    scratch[n] = b
                    lower += BalancedLoss.lowerTermSingle(e.weight * e.lightnessWeight, b)
                    if lower >= limit { return lower }
                }
                for n in 0..<edgeCount {
                    let e = terms[n]
                    sum += e.weight * e.lightnessWeight * log1p(scratch[n])
                    if sum >= bound { return sum }
                }
                return sum
            }

            @inline(__always)
            func newtonOffset(_ start: Double, _ wLo: Double, _ wHi: Double) -> (Double, Bool) {
                var x = min(wHi, max(wLo, start))
                for _ in 0..<8 {
                    for i in 0..<m {
                        let t = Placing.place(p[i] + x + boundShift, step: reader.step, perStep: perStep)
                        let k = min(max(0, Int(t)), maxK)
                        frameK[i] = Int32(k)
                        frameFrac[i] = t - Double(k)
                    }
                    var g = priorB + 2.0 * priorC * x
                    var h = 2.0 * priorC
                    for n in 0..<edgeCount {
                        let e = terms[n]
                        let kj = Int(frameK[e.j]), fj = frameFrac[e.j]
                        let ki = Int(frameK[e.i]), fi = frameFrac[e.i]
                        let cj0 = curve[e.later &+ kj], dlj = Double(curve[e.later &+ kj &+ 1] - cj0)
                        let ci0 = curve[e.earlier &+ ki], dli = Double(curve[e.earlier &+ ki &+ 1] - ci0)
                        let l = ((Double(cj0) + fj * dlj) - (Double(ci0) + fi * dli)) * 0.1
                        let sl = (dlj - dli) * (0.1 * perStep)
                        let l2 = l * l
                        let inv = 1.0 / (1.0 + l2)
                        let v2 = 2.0 * e.weight * e.lightnessWeight
                        g += v2 * sl * l * inv
                        h += v2 * sl * sl * (1.0 - l2) * (inv * inv)
                    }
                    if abs(g) <= 1e-11 { return (x, true) }
                    if h <= 1e-9 { return (x, false) }
                    let next = min(wHi, max(wLo, x - g / h))
                    let dx = abs(next - x)
                    x = next
                    if dx <= 1e-8 { return (x, true) }
                }
                return (x, false)
            }

            var best = 0.0
            var cost = evalOffset(0.0, .nan)
            var (xN, conv) = newtonOffset(0.0, lo, hi)
            if xN != 0.0 {
                let cN = evalOffset(xN, prunes ? cost : .nan)
                if cN < cost { best = xN; cost = cN }
            }
            let coarseStep = (hi - lo) / 12.0
            var coarseBeat = false
            for idx in 0...12 {
                let x = min(hi, lo + Double(idx) * coarseStep)
                let c = evalOffset(x, prunes ? cost : .nan)
                if c < cost { best = x; cost = c; coarseBeat = true }
            }
            if coarseBeat {
                let wLo = max(lo, best - coarseStep), wHi = min(hi, best + coarseStep)
                (xN, conv) = newtonOffset(best, wLo, wHi)
                if xN != best {
                    let cN = evalOffset(xN, prunes ? cost : .nan)
                    if cN < cost { best = xN; cost = cN }
                }
            }
            if !conv {
                var st = coarseStep
                while st > 1.0 / 65536 {
                    st /= 4
                    let center = best
                    for k in -3...3 where k != 0 {
                        let x = center + Double(k) * st
                        if limits.contains(x) {
                            let c = evalOffset(x, prunes ? cost : .nan)
                            if c < cost { best = x; cost = c }
                        }
                    }
                }
            }
            return (best, cost)
        }

        return balancedMinimumWithCost(0, limits, prunes: prunes) { offset, bound in
            var sum = priorA + offset * (priorB + offset * priorC) + evCostSum
            if sum >= bound { return sum }
            let limit = bound * BalancedLoss.margin
            var lower = sum
            for n in 0..<edgeCount {
                let e = terms[n]
                let l = (reader.light(e.later, e.laterCount, p[e.j] + offset) - reader.light(e.earlier, e.earlierCount, p[e.i] + offset)) * 0.1
                let b = l * l
                scratch[n] = b
                lower += BalancedLoss.lowerTermSingle(e.weight * e.lightnessWeight, b)
                if lower >= limit { return lower }
            }
            for n in 0..<edgeCount {
                let e = terms[n]
                sum += e.weight * e.lightnessWeight * log1p(scratch[n])
                if sum >= bound { return sum }
            }
            return sum
        }
    }

    @inline(__always)
    static func balancedTotal<Placing>(_ offset: Double, below bound: Double, frameCount m: Int, edgeCount: Int,
                                       levels p: UnsafePointer<Double>, prior p0: UnsafePointer<Double>,
                                       terms: UnsafePointer<BalancedTerm>, reader: BalancedReader<Placing>,
                                       scratch: UnsafeMutablePointer<Double>) -> Double {
        var sum = 0.0
        for i in 0..<m {
            let d = p[i] + offset - p0[i]; sum += d * d
        }
        if sum >= bound { return sum }
        var lower = sum
        let limit = bound * BalancedLoss.margin
        for n in 0..<edgeCount {
            let e = terms[n]
            let (ev, difference) = reader.differences(e, p[e.i] + offset, p[e.j] + offset)
            let l = difference * 0.1
            let a = ev * ev, b = l * l
            scratch[2 &* n] = a; scratch[2 &* n &+ 1] = b
            lower += BalancedLoss.lowerTermAB(e.weight, e.weight * e.lightnessWeight, a, b)
            if lower >= limit { return lower }
        }
        for n in 0..<edgeCount {
            let e = terms[n]
            sum += e.weight * (log1p(scratch[2 &* n]) + e.lightnessWeight * log1p(scratch[2 &* n &+ 1]))
            if sum >= bound { return sum }
        }
        return sum
    }

    struct BalancedTerm {
        let i: Int, j: Int
        let weight: Double
        let exposureDifference: Double
        let lightnessWeight: Double
        let earlier: Int, earlierCount: Int
        let later: Int, laterCount: Int
    }

    struct BalancedSide {
        let weight: Double, wLW: Double
        let evBase: Double, evSlope: Double
        let sign: Double, otherLight: Double
        let curveBase: UnsafePointer<Float>
        let count: Int
    }

    protocol BalancedPlacing: Sendable {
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

    struct BalancedReader<Placing: BalancedPlacing> {
        let curve: UnsafePointer<Float>
        let step: Double
        let perStep: Double

        init(curve: UnsafePointer<Float>, step: Double) {
            self.curve = curve
            self.step = step
            perStep = 1 / step
        }

        @inline(__always)
        func light(_ start: Int, _ count: Int, _ x: Double) -> Double {
            let t = Placing.place(x + Double(AutoPrint.bound), step: step, perStep: perStep)
            let k = min(max(0, Int(t)), count - 2)
            return Double(curve[start &+ k]) + (t - Double(k)) * Double(curve[start &+ k &+ 1] - curve[start &+ k])
        }

        @inline(__always)
        func differences(_ e: BalancedTerm, _ p: Double, _ q: Double) -> (ev: Double, difference: Double) {
            let ev = (e.exposureDifference + (q - p)) * 4.0
            return (ev, light(e.later, e.laterCount, q) - light(e.earlier, e.earlierCount, p))
        }
    }

    enum BalancedLoss {
        static let margin = 1 + 1e-6

        @inline(__always)
        static func term(_ weight: Double, _ lightnessWeight: Double, _ ev: Double, _ difference: Double) -> Double {
            let l = difference / 10
            return weight * (log1p(ev * ev) + lightnessWeight * log1p(l * l))
        }

        @inline(__always)
        static func lowerTerm(_ weight: Double, _ lightnessWeight: Double, _ ev: Double, _ difference: Double) -> Double {
            let l = difference * 0.1
            return lowerTermAB(weight, weight * lightnessWeight, ev * ev, l * l)
        }

        @inline(__always)
        static func lowerTermAB(_ weight: Double, _ wLW: Double, _ a: Double, _ b: Double) -> Double {
            let da = 6.0 + a * (6.0 + a)
            let db = 6.0 + b * (6.0 + b)
            return 3.0 * (weight * a * (2.0 + a) * db + wLW * b * (2.0 + b) * da) / (da * db)
        }

        @inline(__always)
        static func lowerTermSingle(_ wLW: Double, _ b: Double) -> Double {
            wLW * (3.0 * b * (2.0 + b) / (6.0 + b * (6.0 + b)))
        }
    }
}

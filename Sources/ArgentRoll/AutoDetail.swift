import ArgentCore
import Foundation

/// Refines a settled aim only when measured detail is weak in its predicted print.
enum AutoDetail {
    private struct Patch {
        let rgb: SIMD3<Float>
        let y: Float
        let stops: Float
    }

    private struct Pair {
        let low: Patch
        let high: Patch
        var base: Float { (low.stops + high.stops) / 2 }
        var separation: Float { high.stops - low.stops }
    }

    private struct Tail {
        var deficit: Float = 0
        var clamped: Int = 0
        var reversed: Int = 0
        var separations: [Float] = []
        private static let risk: Float = 0.5
        var isAtRisk: Bool { deficit >= Self.risk }
        private var minimumGain: Float { min(max(0.10 * deficit, 0.05), 0.10) }

        func gainsEnough(over prior: Self) -> Bool {
            prior.deficit - deficit >= prior.minimumGain
        }

        // Begin at 1/16 paper stop for borderline texture. Where the shortfall
        // exceeds the risk threshold by two useful gains, try 3/16 in one go.
        // Every trial still has to protect faces, midtones and both tails.
        var firstDodge: Float {
            let share = min(1, (deficit - Self.risk) / (2 * minimumGain))
            return minimumLift + 0.125 * share
        }

        func protects(_ prior: Self) -> Bool {
            clamped <= prior.clamped && reversed <= prior.reversed && deficit <= prior.deficit + 0.15
                && zip(separations, prior.separations).allSatisfy { now, before in now >= min(before, 2.8) - 0.75 }
        }
    }

    private static let highISO = 6400
    private static let shadowLimit: Float = -3.3
    private static let minimumSeparation: Float = 0.3
    private static let maximumSeparation: Float = 1.15
    static let minimumLift: Float = 0.0625
    private static let shadowTop = 0.18 * exp2(shadowLimit + maximumSeparation)
    private static let minimumSpan = 0.18 * (exp2(shadowLimit + minimumSeparation) - exp2(shadowLimit))

    /// Some RAW formats have no calibrated noise model. On broad, verified overlaps,
    /// measure how much the same shadows differ at least one ISO stop apart. Use the
    /// clearest comparison for each frame. A missing estimate keeps the high-ISO cut.
    static func shadowContrasts(in input: SequenceAims.Input, links: [SequenceAims.Link],
                                lightTolerance: Float) -> [URL: Float] {
        var result: [URL: Float] = [:]
        for link in links {
            let a = input.frames[link.earlier], b = input.frames[link.later]
            guard let ia = a.info.iso, let ib = b.info.iso, max(ia, ib) >= highISO,
                  min(ia, ib) > 0, min(ia, ib) <= max(ia, ib) / 2 else { continue }
            let url = ia > ib ? a.url : b.url
            guard let descriptor = input.descriptors[url], descriptor.noise == nil,
                  let change = link.lightChange, abs(change) <= lightTolerance,
                  link.overlap >= 0.75, link.weights.count == link.earlierSamples.count,
                  link.weights.count == link.laterSamples.count, link.weights.count == link.regions.count else { continue }
            let scale = exp2(ia > ib ? -link.shift : link.shift)
            let samples = ia > ib ? link.earlierSamples : link.laterSamples
            let reference = ia > ib ? link.laterSamples : link.earlierSamples
            var low: Float = .infinity, high: Float = 0, squaredError: Float = 0
            var count = 0, regions = 0
            for i in samples.indices where link.weights[i] > 0 && link.weights[i].isFinite {
                let y = (samples[i] * Rec2020.luma).sum()
                // Only the luminance band a newly eligible edge can span, from −4 stops
                // up to the old cutoff plus the largest allowed separation.
                guard y >= 0.18 / 16, y <= shadowTop, (0..<16).contains(link.regions[i]) else { continue }
                let z = (reference[i] * Rec2020.luma).sum() * scale
                low = min(low, max(y, z))
                high = max(high, min(y, z))
                squaredError += (y - z) * (y - z)
                count += 1
                regions |= 1 << link.regions[i]
            }
            // The captures must share a shadow at −3 stops or below and span at least
            // the faintest edge accepted at the old cutoff. Once confirmed, use the
            // RMS disagreement per patch. The two ends of an edge contribute two
            // variances. Perfect agreement gives both frames the same contrast test.
            guard count >= 8, regions.nonzeroBitCount >= 2, low <= 0.18 / 8,
                  high - low >= minimumSpan, squaredError.isFinite else { continue }
            let contrast = 4 * sqrt(2 * squaredError / Float(count))
            if high - low >= contrast { result[url] = min(result[url] ?? .infinity, contrast) }
        }
        return result
    }

    /// Two almost identical exposures can cross the detail threshold in different
    /// directions as ISO changes. Limit only the extra lift, using the other
    /// exposures' independent decisions. Never lend a lift to a noisy frame.
    /// The usable links are ordered by frame pair. Count each neighbour once.
    static func repeatLiftLimits(in input: SequenceAims.Input, links: [SequenceAims.Link],
                                 lifts: [Float]) -> [Int: Float] {
        struct Support {
            var sum: Double = 0
            var count = 0
            mutating func add(_ value: Float) {
                sum += Double(value)
                count += 1
            }
        }
        var support: [Int: Support] = [:]
        var previous = (-1, -1)
        for link in links {
            let i = link.earlier, j = link.later
            guard lifts[i] > 0 || lifts[j] > 0, previous != (i, j),
                  link.overlap >= 0.9, link.correlation >= 0.95, abs(link.shift) <= 1.0 / 6,
                  let light = link.lightChange, abs(light) <= 1.0 / 6 else { continue }
            let a = input.frames[i], b = input.frames[j]
            guard let ia = a.info.iso, let ib = b.info.iso, min(ia, ib) > 0, min(ia, ib) <= max(ia, ib) / 2,
                  a.info.model == b.info.model, input.frameStocks[a.url] == nil, input.frameStocks[b.url] == nil,
                  input.frameControls[a.url] == input.frameControls[b.url],
                  let ma = input.analyses[a.url], let mb = input.analyses[b.url],
                  ma.asShotTemperature == mb.asShotTemperature, ma.faces.isEmpty, mb.faces.isEmpty,
                  let da = input.descriptors[a.url], let db = input.descriptors[b.url],
                  da.noise == nil, db.noise == nil else { continue }
            previous = (i, j)
            if lifts[i] > 0 { support[i, default: Support()].add(lifts[j]) }
            if lifts[j] > 0 { support[j, default: Support()].add(lifts[i]) }
        }
        return support.mapValues { Float($0.sum / Double($0.count)) }
    }

    static func protect(_ prior: PrintAim, descriptor: SequenceDescriptor, analysis: ExposureAnalysis,
                        stock: Stock, controls: RollControls, iso: Int?, shadowContrast: Float = .infinity,
                        maximumLift: Float = .infinity) -> PrintAim {
        let w = descriptor.width, h = descriptor.height
        // The sides are checked before they are multiplied: a descriptor's are public, and a product past `Int` traps.
        guard (1...SequenceDescriptor.longSide).contains(w), (1...SequenceDescriptor.longSide).contains(h) else { return prior }
        let count = w * h
        guard descriptor.rgb.count == 3 * count, descriptor.detail.count == count,
              descriptor.unclipped.count == count else { return prior }
        @inline(__always)
        func makePatch(_ rgb: SIMD3<Float>) -> Patch? {
            let y = (rgb * Rec2020.luma).sum()
            guard y > 0, y.isFinite, rgb.min().isFinite, rgb.max().isFinite else { return nil }
            return Patch(rgb: rgb, y: y, stops: log2(y / 0.18))
        }
        var patches = [Patch?](repeating: nil, count: count)
        descriptor.rgb.withUnsafeBufferPointer { rgbBuf in
            let rPtr = rgbBuf.baseAddress!
            patches.withUnsafeMutableBufferPointer { pBuf in
                for i in 0..<count {
                    let b = i &* 3
                    pBuf[i] = makePatch(SIMD3(rPtr[b], rPtr[b &+ 1], rPtr[b &+ 2]))
                }
            }
        }
        var highlights: [Pair] = [], shadows: [Pair] = []
        patches.withUnsafeBufferPointer { pBuf in
            descriptor.unclipped.withUnsafeBufferPointer { uBuf in
                descriptor.detail.withUnsafeBufferPointer { dBuf in
                    let pPtr = pBuf.baseAddress!
                    let uPtr = uBuf.baseAddress!
                    let dPtr = dBuf.baseAddress!
                    let noise = descriptor.noise
                    let tailStart: Float = 1.75

                    @inline(__always)
                    func checkNeighbor(_ j: Int, _ a: Patch, _ detI: Float, highlight: Bool) {
                        guard uPtr[j] >= 0.9, let b = pPtr[j], max(detI, dPtr[j]) >= 0.045 else { return }
                        let relative = b.stops - prior.level
                        guard highlight ? relative >= tailStart : relative <= -tailStart else { return }
                        let pair = a.stops < b.stops ? Pair(low: a, high: b) : Pair(low: b, high: a)
                        let sep = pair.separation
                        guard sep >= 0.18 && sep <= maximumSeparation else { return }
                        let chroma = pair.low.rgb / pair.low.y - pair.high.rgb / pair.high.y
                        guard (chroma * chroma).sum() <= 0.09 else { return }
                        if highlight {
                            highlights.append(pair)
                        } else if reliableShadow(pair, noise: noise, iso: iso, shadowContrast: shadowContrast) {
                            shadows.append(pair)
                        }
                    }

                    for y in 0..<h {
                        let rowStart = y &* w
                        let hasBelow = y &+ 1 < h
                        for x in 0..<w {
                            let i = rowStart &+ x
                            guard uPtr[i] >= 0.9, let a = pPtr[i] else { continue }
                            // Both patches must be in the same tail before their colour matters.
                            let relative = a.stops - prior.level
                            guard abs(relative) >= tailStart else { continue }
                            let detI = dPtr[i]
                            if x &+ 1 < w { checkNeighbor(i &+ 1, a, detI, highlight: relative > 0) }
                            if hasBelow { checkNeighbor(i &+ w, a, detI, highlight: relative > 0) }
                        }
                    }
                }
            }
        }
        let minimum = max(4, count / 60)
        highlights = highlights.count >= minimum ? distributed(highlights, limit: 128) : []
        shadows = shadows.count >= minimum ? distributed(shadows, limit: 128) : []
        guard !highlights.isEmpty || !shadows.isEmpty else { return prior }

        var midCandidates: [Patch] = []
        for p in patches {
            if let p, abs(p.stops - prior.level) <= 0.35 { midCandidates.append(p) }
        }
        let mids = distributed(midCandidates, limit: 32)
        let faces = analysis.faces.compactMap { face -> Patch? in
            guard (face.confidence ?? 0) >= 0.7, (face.skinArea ?? 0) >= 0.01, (face.clipped ?? 1) < 0.1,
                  let skin = face.skin, skin.count == 3 else { return nil }
            return makePatch(SIMD3(skin[0], skin[1], skin[2]))
        }
        // Burn and dodge change only the tone. A level move needs fresh gray compensation and filtration,
        // but all trials share the same process, print, rating and capture light.
        let base = controls.settings(for: stock, aim: prior)
        let resolved = (try? stock.resolved(processID: base.processID, printMediumID: base.printMediumID)) ?? stock
        lazy var negatives = PrintTone.negativeTable(resolvedStock: resolved, settings: base)
        func predict(_ aim: PrintAim) -> PrintPatchResponse? {
            var settings = base
            if aim.level == prior.level {
                settings.tone = aim.tone
            } else {
                settings = controls.settings(for: stock, aim: aim)
            }
            let table = settings.tone.isActive && resolved.monochrome == nil ? negatives : nil
            return try? PrintPatchResponse(resolvedStock: resolved, settings: settings, precomputedNegatives: table)
        }
        guard let original = predict(prior) else { return prior }
        let (bright, dark, midBase, faceBase) = original.withFastSample { eval -> (Tail, Tail, [(Patch, Float)], [(Patch, Float)]) in
            let b = measure(highlights, eval: eval)
            let d = measure(shadows, eval: eval)
            guard b.isAtRisk || d.isAtRisk else { return (b, d, [], []) }
            let mb = mids.map { ($0, lightness(eval($0.rgb, $0.stops).rgb)) }
            let fb = faces.map { ($0, lightness(eval($0.rgb, $0.stops).rgb)) }
            return (b, d, mb, fb)
        }
        guard bright.isAtRisk || dark.isAtRisk else { return prior }

        func improves(_ aim: PrintAim, bright currentBright: Tail, dark currentDark: Tail, maxMidShift: Float = 3.5) -> (Tail, Tail)? {
            guard let response = predict(aim) else { return nil }
            return response.withFastSample { eval -> (Tail, Tail)? in
                for (p, baseline) in faceBase {
                    if abs(lightness(eval(p.rgb, p.stops).rgb) - baseline) > 2.0 { return nil }
                }
                if !midBase.isEmpty {
                    var sumShift: Float = 0
                    for (p, baseline) in midBase {
                        sumShift += abs(lightness(eval(p.rgb, p.stops).rgb) - baseline)
                    }
                    guard sumShift / Float(midBase.count) <= maxMidShift else { return nil }
                }
                let newBright = measure(highlights, eval: eval), newDark = measure(shadows, eval: eval)
                guard newBright.protects(bright), newDark.protects(dark),
                      newBright.protects(currentBright), newDark.protects(currentDark),
                      (currentBright.isAtRisk && newBright.gainsEnough(over: currentBright))
                        || (currentDark.isAtRisk && newDark.gainsEnough(over: currentDark)) else { return nil }
                return (newBright, newDark)
            }
        }

        var aim = prior
        var brightNow = bright, darkNow = dark
        if bright.isAtRisk {
            for move: Float in [0.125, 0.25, 0.5] {
                var candidate = aim
                candidate.burn = min(prior.burn + move, FittedTone.burnLimit)
                if candidate != aim, let result = improves(candidate, bright: brightNow, dark: darkNow),
                   result.0.gainsEnough(over: brightNow) {
                    aim = candidate
                    (brightNow, darkNow) = result
                    break
                }
                if candidate.burn == FittedTone.burnLimit { break }
            }
        }
        if darkNow.isAtRisk, prior.dodge < FittedTone.dodgeLimit, maximumLift >= minimumLift {
            // A lower repeat limit must pass the same gain and protection checks.
            let cap = min(prior.dodge + maximumLift, FittedTone.dodgeLimit)
            let first = maximumLift.isFinite ? cap : min(prior.dodge + darkNow.firstDodge, cap)
            let eighth = min(prior.dodge + 0.125, cap)
            let small = min(prior.dodge + minimumLift, cap)
            let large = min(prior.dodge + 0.25, cap)
            // At the dodge limit several proposals can be the same print.
            for (index, value) in [first, eighth, small, large].enumerated() {
                if index > 0 && value == first || index > 1 && value == eighth { continue }
                var candidate = aim
                candidate.dodge = value
                if let result = improves(candidate, bright: brightNow, dark: darkNow),
                   result.1.gainsEnough(over: darkNow) {
                    aim = candidate
                    break
                }
            }
        }
        if maximumLift.isInfinite, aim == prior, bright.isAtRisk != dark.isAtRisk {
            var candidate = prior
            candidate.level = min(max(prior.level + (bright.isAtRisk ? 0.125 : -0.125), -AutoPrint.bound), AutoPrint.bound)
            if candidate != prior, improves(candidate, bright: bright, dark: dark, maxMidShift: 2.5) != nil { return candidate }
        }
        return aim
    }

    private static func reliableShadow(_ pair: Pair, noise: DecodedNoise?, iso: Int?, shadowContrast: Float) -> Bool {
        if let noise {
            let sigma = (0..<3).reduce(Float.zero) { sum, c in
                sum + Rec2020.luma[c] * max(noise.sigma(pair.low.rgb[c], channel: c), noise.sigma(pair.high.rgb[c], channel: c))
            }
            return pair.high.y - pair.low.y >= 4 * sigma
        }
        guard pair.low.stops >= -4, pair.separation >= minimumSeparation else { return false }
        return (iso ?? highISO) < highISO || pair.low.stops >= shadowLimit || pair.high.y - pair.low.y >= shadowContrast
    }

    private static func distributed<T>(_ all: [T], limit: Int) -> [T] {
        all.count <= limit ? all : (0..<limit).map { all[($0 * all.count + all.count / 2) / limit] }
    }

    private static func lightness(_ rgb: SIMD3<Float>) -> Float {
        SequenceAims.lightness((rgb * Rec2020.luma).sum())
    }

    private static func measure(_ pairs: [Pair], eval: (SIMD3<Float>, Float) -> (rgb: SIMD3<Float>, clamped: Bool)) -> Tail {
        var tail = Tail()
        tail.separations.reserveCapacity(pairs.count)
        for pair in pairs {
            let low = eval(pair.low.rgb, pair.base)
            let high = eval(pair.high.rgb, pair.base)
            let separation = (lightness(high.rgb) - lightness(low.rgb)) / pair.separation
            if low.clamped || high.clamped { tail.clamped += 1 }
            if separation < 0 { tail.reversed += 1 }
            tail.separations.append(separation)
            tail.deficit += max(0, 2.8 - separation)
        }
        if !pairs.isEmpty { tail.deficit /= Float(pairs.count) }
        return tail
    }
}

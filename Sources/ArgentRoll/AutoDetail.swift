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
            return 0.0625 + 0.125 * share
        }

        func protects(_ prior: Self) -> Bool {
            clamped <= prior.clamped && reversed <= prior.reversed && deficit <= prior.deficit + 0.15
                && zip(separations, prior.separations).allSatisfy { now, before in now >= min(before, 2.8) - 0.75 }
        }
    }

    static func protect(_ prior: PrintAim, descriptor: SequenceDescriptor, analysis: ExposureAnalysis,
                        stock: Stock, controls: RollControls, iso: Int?) -> PrintAim {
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
                        guard sep >= 0.18 && sep <= 1.15 else { return }
                        let chroma = pair.low.rgb / pair.low.y - pair.high.rgb / pair.high.y
                        guard (chroma * chroma).sum() <= 0.09 else { return }
                        if highlight {
                            highlights.append(pair)
                        } else if reliableShadow(pair, noise: noise, iso: iso) {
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
        if darkNow.isAtRisk, prior.dodge < FittedTone.dodgeLimit {
            let first = min(prior.dodge + darkNow.firstDodge, FittedTone.dodgeLimit)
            let eighth = min(prior.dodge + 0.125, FittedTone.dodgeLimit)
            let small = min(prior.dodge + 0.0625, FittedTone.dodgeLimit)
            let large = min(prior.dodge + 0.25, FittedTone.dodgeLimit)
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
        if aim == prior, bright.isAtRisk != dark.isAtRisk {
            var candidate = prior
            candidate.level = min(max(prior.level + (bright.isAtRisk ? 0.125 : -0.125), -AutoPrint.bound), AutoPrint.bound)
            if candidate != prior, improves(candidate, bright: bright, dark: dark, maxMidShift: 2.5) != nil { return candidate }
        }
        return aim
    }

    private static func reliableShadow(_ pair: Pair, noise: DecodedNoise?, iso: Int?) -> Bool {
        if let noise {
            let sigma = (0..<3).reduce(Float.zero) { sum, c in
                sum + Rec2020.luma[c] * max(noise.sigma(pair.low.rgb[c], channel: c), noise.sigma(pair.high.rgb[c], channel: c))
            }
            return pair.high.y - pair.low.y >= 4 * sigma
        }
        return pair.low.stops >= ((iso ?? 6400) >= 6400 ? -3.3 : -4) && pair.separation >= 0.3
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

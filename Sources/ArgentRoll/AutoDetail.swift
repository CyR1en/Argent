import ArgentCore
import Foundation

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
                guard y >= 0.18 / 16, y <= shadowTop, (0..<16).contains(link.regions[i]) else { continue }
                let z = (reference[i] * Rec2020.luma).sum() * scale
                low = min(low, max(y, z))
                high = max(high, min(y, z))
                squaredError += (y - z) * (y - z)
                count += 1
                regions |= 1 << link.regions[i]
            }
            guard count >= 8, regions.nonzeroBitCount >= 2, low <= 0.18 / 8,
                  high - low >= minimumSpan, squaredError.isFinite else { continue }
            let contrast = 4 * sqrt(2 * squaredError / Float(count))
            if high - low >= contrast { result[url] = min(result[url] ?? .infinity, contrast) }
        }
        return result
    }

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

    struct FastProtectContext: @unchecked Sendable {
        let evaluator: FastPatchEvaluator
        let writer: PrintTone.BatchWriter
        let levelPlan: RollControls.LevelPlan
        let white: SIMD3<Float>
        let negSampler: LUT3D.Sampler
        let printSampler: LUT3D.Sampler
        let negValues: UnsafePointer<SIMD3<Float>>?
    }

    static func protect(_ prior: PrintAim, descriptor: SequenceDescriptor, analysis: ExposureAnalysis,
                        stock: Stock, controls: RollControls, iso: Int?, shadowContrast: Float = .infinity,
                        maximumLift: Float = .infinity) -> PrintAim {
        let base = controls.settings(for: stock, aim: prior)
        let resolved = (try? stock.resolved(processID: base.processID, printMediumID: base.printMediumID)) ?? stock
        let evaluator = FastPatchEvaluator(resolvedStock: resolved, settings: base)
        guard let writer = try? base.tone.makeBatchWriter(resolvedStock: resolved, settings: base,
                                                          hasPrecomputedNegatives: resolved.monochrome == nil)
        else { return prior }
        let negTable = resolved.monochrome == nil ? PrintTone.negativeTable(resolvedStock: resolved, settings: base) : nil
        let white = resolved.print.sample(encoded: SIMD3(repeating: 1))
        let levelPlan = controls.levelPlan(for: stock, resolved: resolved, aim: prior)
        return resolved.negative.withSampler { negSampler in
            resolved.print.withSampler { printSampler in
                let useNeg = negTable != nil && negTable?.gray == writer.gray
                if useNeg, let negTable {
                    return negTable.values.withUnsafeBufferPointer { negBuf in
                        let ctx = FastProtectContext(evaluator: evaluator, writer: writer, levelPlan: levelPlan,
                                                     white: white, negSampler: negSampler, printSampler: printSampler,
                                                     negValues: negBuf.baseAddress)
                        return protectFast(prior, descriptor: descriptor, analysis: analysis, iso: iso,
                                           shadowContrast: shadowContrast, maximumLift: maximumLift, context: ctx)
                    }
                }
                let ctx = FastProtectContext(evaluator: evaluator, writer: writer, levelPlan: levelPlan,
                                             white: white, negSampler: negSampler, printSampler: printSampler,
                                             negValues: nil)
                return protectFast(prior, descriptor: descriptor, analysis: analysis, iso: iso,
                                   shadowContrast: shadowContrast, maximumLift: maximumLift, context: ctx)
            }
        }
    }

    static func protectFast(_ prior: PrintAim, descriptor: SequenceDescriptor, analysis: ExposureAnalysis,
                            iso: Int?, shadowContrast: Float = .infinity,
                            maximumLift: Float = .infinity, context: FastProtectContext) -> PrintAim {
        let w = descriptor.width, h = descriptor.height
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

        let tailStart: Float = 1.75
        let yHiGuard = 0.18 * exp2(prior.level + tailStart) * 0.9999
        let yLoGuard = 0.18 * exp2(prior.level - tailStart) * 1.0001
        let yMidLoGuard = 0.18 * exp2(prior.level - 0.35) * 0.9999
        let yMidHiGuard = 0.18 * exp2(prior.level + 0.35) * 1.0001
        let useLinearGuard = yHiGuard.isFinite && yLoGuard.isFinite && yMidLoGuard.isFinite && yMidHiGuard.isFinite

        var highlights: [Pair] = [], shadows: [Pair] = []
        var midCandidates: [Patch] = []
        withUnsafeTemporaryAllocation(of: Float.self, capacity: count &* 2) { tmpBuf in
            let yPtr = tmpBuf.baseAddress!
            let sPtr = yPtr + count
            descriptor.rgb.withUnsafeBufferPointer { rgbBuf in
                descriptor.unclipped.withUnsafeBufferPointer { uBuf in
                    descriptor.detail.withUnsafeBufferPointer { dBuf in
                        let rPtr = rgbBuf.baseAddress!
                        let uPtr = uBuf.baseAddress!
                        let dPtr = dBuf.baseAddress!
                        let luma = Rec2020.luma
                        for i in 0..<count {
                            let b = i &* 3
                            let rgb = SIMD3(rPtr[b], rPtr[b &+ 1], rPtr[b &+ 2])
                            let y = (rgb * luma).sum()
                            if y > 0 && y.isFinite && rgb.min().isFinite && rgb.max().isFinite {
                                yPtr[i] = y
                                if !useLinearGuard || y >= yHiGuard || y <= yLoGuard || (y >= yMidLoGuard && y <= yMidHiGuard) {
                                    sPtr[i] = log2(y / 0.18)
                                } else {
                                    sPtr[i] = .nan
                                }
                            } else {
                                yPtr[i] = -1
                                sPtr[i] = .nan
                            }
                        }

                        let noise = descriptor.noise
                        @inline(__always)
                        func patchAt(_ idx: Int) -> Patch {
                            let b = idx &* 3
                            return Patch(rgb: SIMD3(rPtr[b], rPtr[b &+ 1], rPtr[b &+ 2]), y: yPtr[idx], stops: sPtr[idx])
                        }

                        @inline(__always)
                        func checkNeighbor(_ j: Int, _ a: Patch, _ detI: Float, highlight: Bool) {
                            guard uPtr[j] >= 0.9 else { return }
                            let sj = sPtr[j]
                            guard !sj.isNaN, max(detI, dPtr[j]) >= 0.045 else { return }
                            let relative = sj - prior.level
                            guard highlight ? relative >= tailStart : relative <= -tailStart else { return }
                            let b = patchAt(j)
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
                                guard uPtr[i] >= 0.9 else { continue }
                                let si = sPtr[i]
                                guard !si.isNaN else { continue }
                                let relative = si - prior.level
                                guard abs(relative) >= tailStart else { continue }
                                let a = patchAt(i)
                                let detI = dPtr[i]
                                if x &+ 1 < w { checkNeighbor(i &+ 1, a, detI, highlight: relative > 0) }
                                if hasBelow { checkNeighbor(i &+ w, a, detI, highlight: relative > 0) }
                            }
                        }

                        let minimum = max(4, count / 60)
                        highlights = highlights.count >= minimum ? distributed(highlights, limit: 128) : []
                        shadows = shadows.count >= minimum ? distributed(shadows, limit: 128) : []
                        if !highlights.isEmpty || !shadows.isEmpty {
                            for i in 0..<count {
                                let si = sPtr[i]
                                if !si.isNaN && abs(si - prior.level) <= 0.35 {
                                    midCandidates.append(patchAt(i))
                                }
                            }
                        }
                    }
                }
            }
        }
        guard !highlights.isEmpty || !shadows.isEmpty else { return prior }

        let mids = distributed(midCandidates, limit: 32)
        let faces = analysis.faces.compactMap { face -> Patch? in
            guard (face.confidence ?? 0) >= 0.7, (face.skinArea ?? 0) >= 0.01, (face.clipped ?? 1) < 0.1,
                  let skin = face.skin, skin.count == 3 else { return nil }
            return makePatch(SIMD3(skin[0], skin[1], skin[2]))
        }

        var neededMask: (UInt64, UInt64) = (0, 0)
        for pair in highlights { PrintPatchBatch.markToneMask(pair.base, into: &neededMask) }
        for pair in shadows { PrintPatchBatch.markToneMask(pair.base, into: &neededMask) }
        for p in mids { PrintPatchBatch.markToneMask(p.stops, into: &neededMask) }
        for p in faces { PrintPatchBatch.markToneMask(p.stops, into: &neededMask) }

        let negSampler = context.negSampler
        let printSampler = context.printSampler
        let evaluator = context.evaluator
        let levelPlan = context.levelPlan
        let white = context.white
        let negValues = context.negValues
        let baseResolved = levelPlan.resolve(level: prior.level, negative: negSampler, print: printSampler)
        let baseOffset = baseResolved.printOffset
        let baseLab = baseResolved.labBalance
        let entries = PrintPatchBatch.toneTableEntries
        let hCount = highlights.count, sCount = shadows.count, mCount = mids.count, fCount = faces.count
        let dyeTotal = max(1, (hCount &+ sCount) &* 2 &+ mCount &+ fCount)

        return withUnsafeTemporaryAllocation(of: SIMD4<Float>.self, capacity: entries) { toneBuf in
            withUnsafeTemporaryAllocation(of: SIMD3<Float>.self, capacity: dyeTotal) { dyeBuf in
                let tonePtr = toneBuf.baseAddress!
                let hLowDye = dyeBuf.baseAddress!
                let hHighDye = hLowDye + hCount
                let sLowDye = hHighDye + hCount
                let sHighDye = sLowDye + sCount
                let mDye = sHighDye + sCount
                let fDye = mDye + mCount

                @inline(__always)
                func prepareTone(_ aim: PrintAim) -> (offset: SIMD3<Float>, tone: UnsafePointer<SIMD4<Float>>?)? {
                    let offset: SIMD3<Float>
                    let lab: SIMD3<Float>
                    if aim.level == prior.level {
                        offset = baseOffset
                        lab = baseLab
                    } else {
                        let r = levelPlan.resolve(level: aim.level, negative: negSampler, print: printSampler)
                        offset = r.printOffset
                        lab = r.labBalance
                    }
                    if aim.burn != 0 || aim.dodge != 0 {
                        var w = context.writer
                        w.burn = aim.burn
                        w.dodge = aim.dodge
                        do {
                            try w.writeTable(referenceStops: aim.level, labBalance: lab, printExposure: 0,
                                             white: white, negSampler: negSampler, printSampler: printSampler,
                                             negValues: negValues, neededMask: neededMask, into: tonePtr)
                        } catch {
                            return nil
                        }
                        return (offset, UnsafePointer(tonePtr))
                    }
                    return (offset, nil)
                }

                @inline(__always)
                func measureCached(_ pairs: [Pair], lowDye: UnsafePointer<SIMD3<Float>>, highDye: UnsafePointer<SIMD3<Float>>,
                                   offset: SIMD3<Float>, tone: UnsafePointer<SIMD4<Float>>?, useCache: Bool) -> Tail {
                    var tail = Tail()
                    tail.separations.reserveCapacity(pairs.count)
                    for i in 0..<pairs.count {
                        let pair = pairs[i]
                        let low = evaluator.sample(pair.low.rgb, baseStops: pair.base, offset: offset, tone: tone,
                                                   cachedNegativeDye: useCache ? lowDye[i] : nil,
                                                   negSampler: negSampler, printSampler: printSampler)
                        let high = evaluator.sample(pair.high.rgb, baseStops: pair.base, offset: offset, tone: tone,
                                                    cachedNegativeDye: useCache ? highDye[i] : nil,
                                                    negSampler: negSampler, printSampler: printSampler)
                        let separation = (lightness(high.rgb) - lightness(low.rgb)) / pair.separation
                        if low.clamped || high.clamped { tail.clamped &+= 1 }
                        if separation < 0 { tail.reversed &+= 1 }
                        tail.separations.append(separation)
                        tail.deficit += max(0, 2.8 - separation)
                    }
                    if !pairs.isEmpty { tail.deficit /= Float(pairs.count) }
                    return tail
                }

                guard let origPrep = prepareTone(prior) else { return prior }
                for i in 0..<hCount {
                    hLowDye[i] = evaluator.negativeDye(highlights[i].low.rgb, negSampler: negSampler)
                    hHighDye[i] = evaluator.negativeDye(highlights[i].high.rgb, negSampler: negSampler)
                }
                for i in 0..<sCount {
                    sLowDye[i] = evaluator.negativeDye(shadows[i].low.rgb, negSampler: negSampler)
                    sHighDye[i] = evaluator.negativeDye(shadows[i].high.rgb, negSampler: negSampler)
                }
                let bright = measureCached(highlights, lowDye: hLowDye, highDye: hHighDye,
                                           offset: origPrep.offset, tone: origPrep.tone, useCache: true)
                let dark = measureCached(shadows, lowDye: sLowDye, highDye: sHighDye,
                                         offset: origPrep.offset, tone: origPrep.tone, useCache: true)
                guard bright.isAtRisk || dark.isAtRisk else { return prior }

                var midBase: [(Patch, Float)] = []
                midBase.reserveCapacity(mCount)
                for i in 0..<mCount {
                    let p = mids[i]
                    let d = evaluator.negativeDye(p.rgb, negSampler: negSampler)
                    mDye[i] = d
                    let out = evaluator.sample(p.rgb, baseStops: p.stops, offset: origPrep.offset, tone: origPrep.tone,
                                               cachedNegativeDye: d, negSampler: negSampler, printSampler: printSampler)
                    midBase.append((p, lightness(out.rgb)))
                }
                var faceBase: [(Patch, Float)] = []
                faceBase.reserveCapacity(fCount)
                for i in 0..<fCount {
                    let p = faces[i]
                    let d = evaluator.negativeDye(p.rgb, negSampler: negSampler)
                    fDye[i] = d
                    let out = evaluator.sample(p.rgb, baseStops: p.stops, offset: origPrep.offset, tone: origPrep.tone,
                                               cachedNegativeDye: d, negSampler: negSampler, printSampler: printSampler)
                    faceBase.append((p, lightness(out.rgb)))
                }

                func improves(_ aim: PrintAim, bright currentBright: Tail, dark currentDark: Tail, maxMidShift: Float = 3.5) -> (Tail, Tail)? {
                    guard let prep = prepareTone(aim) else { return nil }
                    let useCache = aim.level == prior.level
                    for i in 0..<fCount {
                        let (p, baseline) = faceBase[i]
                        let out = evaluator.sample(p.rgb, baseStops: p.stops, offset: prep.offset, tone: prep.tone,
                                                   cachedNegativeDye: useCache ? fDye[i] : nil,
                                                   negSampler: negSampler, printSampler: printSampler)
                        if abs(lightness(out.rgb) - baseline) > 2.0 { return nil }
                    }
                    if mCount > 0 {
                        var sumShift: Float = 0
                        for i in 0..<mCount {
                            let (p, baseline) = midBase[i]
                            let out = evaluator.sample(p.rgb, baseStops: p.stops, offset: prep.offset, tone: prep.tone,
                                                       cachedNegativeDye: useCache ? mDye[i] : nil,
                                                       negSampler: negSampler, printSampler: printSampler)
                            sumShift += abs(lightness(out.rgb) - baseline)
                        }
                        guard sumShift / Float(mCount) <= maxMidShift else { return nil }
                    }
                    let newBright = measureCached(highlights, lowDye: hLowDye, highDye: hHighDye,
                                                  offset: prep.offset, tone: prep.tone, useCache: useCache)
                    let newDark = measureCached(shadows, lowDye: sLowDye, highDye: sHighDye,
                                                offset: prep.offset, tone: prep.tone, useCache: useCache)
                    guard newBright.protects(bright), newDark.protects(dark),
                          newBright.protects(currentBright), newDark.protects(currentDark),
                          (currentBright.isAtRisk && newBright.gainsEnough(over: currentBright))
                            || (currentDark.isAtRisk && newDark.gainsEnough(over: currentDark)) else { return nil }
                    return (newBright, newDark)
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
                    let cap = min(prior.dodge + maximumLift, FittedTone.dodgeLimit)
                    let first = maximumLift.isFinite ? cap : min(prior.dodge + darkNow.firstDodge, cap)
                    let eighth = min(prior.dodge + 0.125, cap)
                    let small = min(prior.dodge + minimumLift, cap)
                    let large = min(prior.dodge + 0.25, cap)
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
        }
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

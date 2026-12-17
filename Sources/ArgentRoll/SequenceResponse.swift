import ArgentCore
import Foundation

extension SequenceAims {
    struct FramePrint: Sendable {
        let batch: PrintPatchBatch
        let first: Int
        var levelCount: Int { batch.levelCount }

        init(stock: Stock, controls: RollControls, cast: SIMD3<Float>, burn: Float = 0,
             dodge: Float = 0, indoorBalance: Float = 0, reachable: ClosedRange<Float>? = nil) {
            let grid = Response.levels
            first = reachable.flatMap { range in grid.lastIndex { $0 <= range.lowerBound } } ?? 0
            let last = reachable.flatMap { range in grid.firstIndex { $0 >= range.upperBound } } ?? (grid.count - 1)
            let count = max(0, last - first + 1)
            let firstAim = PrintAim(level: grid[first], cast: cast, burn: burn, dodge: dodge, indoorBalance: indoorBalance)
            let baseSettings = controls.settings(for: stock, aim: firstAim)
            let resolved = (try? stock.resolved(processID: baseSettings.processID, printMediumID: baseSettings.printMediumID)) ?? stock
            let toneActive = baseSettings.tone.isActive
            let negTable: PrintTone.NegativeTable? = (toneActive && resolved.monochrome == nil)
                ? PrintTone.negativeTable(resolvedStock: resolved, settings: baseSettings) : nil
            let entries = PrintPatchBatch.toneTableEntries

            var builtOffsets: [SIMD3<Float>] = []
            builtOffsets.reserveCapacity(count)
            var builtTones: [SIMD4<Float>] = []
            if toneActive { builtTones.reserveCapacity(count * entries) }

            var ok = true
            for idx in 0..<count {
                let settings: DevelopSettings
                if idx == 0 {
                    settings = baseSettings
                } else {
                    let aim = PrintAim(level: grid[first + idx], cast: cast, burn: burn, dodge: dodge, indoorBalance: indoorBalance)
                    settings = controls.settings(for: stock, aim: aim)
                }
                builtOffsets.append(settings.printOffset(for: resolved))
                if toneActive {
                    guard let table = try? settings.tone.table(resolvedStock: resolved, settings: settings, precomputedNegatives: negTable) else {
                        ok = false
                        break
                    }
                    builtTones.append(contentsOf: table)
                }
            }
            if ok {
                batch = PrintPatchBatch(resolvedStock: resolved, baseSettings: baseSettings, burn: burn,
                                        offsets: builtOffsets, toneTables: builtTones)
            } else {
                batch = PrintPatchBatch(resolvedStock: resolved, baseSettings: baseSettings, burn: burn,
                                        offsets: [], toneTables: [])
            }
        }

        fileprivate init(resolved: Stock, baseSettings: DevelopSettings, burn: Float,
                         first: Int, offsets: [SIMD3<Float>], toneTables: [SIMD4<Float>]) {
            self.first = first
            batch = PrintPatchBatch(resolvedStock: resolved, baseSettings: baseSettings, burn: burn,
                                    offsets: offsets, toneTables: toneTables)
        }
    }

    struct Response: Sendable, Equatable {
        static let step: Float = 1.0 / 16
        static let levels: [Float] = {
            let count = Int(((AutoPrint.darkenLimit + AutoPrint.bound) / step).rounded()) + 1
            return (0..<count).map { -AutoPrint.bound + Float($0) * step }
        }()

        var lightness: [Float]
        var clipped: [Float]

        init(samples: [SIMD3<Float>], weights: [Float], print: FramePrint, stock _: Stock? = nil, baseStops: [Float] = []) {
            let levelCount = print.levelCount
            guard levelCount > 0 else {
                lightness = []
                clipped = []
                return
            }
            let sampleCount = samples.count
            let bases: [Float]
            if baseStops.count == sampleCount {
                bases = baseStops
            } else {
                let floorLinear = 0.18 * exp2(ExposureAnalyzer.floorStops)
                bases = [Float](unsafeUninitializedCapacity: sampleCount) { buf, initCount in
                    for i in 0..<sampleCount {
                        buf[i] = log2(max(floorLinear, (samples[i] * Rec2020.luma).sum()) / 0.18)
                    }
                    initCount = sampleCount
                }
            }
            var total: Float = 0
            for i in 0..<sampleCount { total += weights[i] }

            let (sumL, sumC) = print.batch.evaluateFast(samples: samples, weights: weights, bases: bases)

            let totalLevels = Self.levels.count
            let prefix = print.first
            let lowL = sumL[0] / total
            let highL = sumL[levelCount - 1] / total
            let lowC = sumC[0] / total
            let highC = sumC[levelCount - 1] / total
            lightness = [Float](unsafeUninitializedCapacity: totalLevels) { buf, initCount in
                for i in 0..<prefix { buf[i] = lowL }
                for i in 0..<levelCount { buf[prefix &+ i] = sumL[i] / total }
                for i in (prefix + levelCount)..<totalLevels { buf[i] = highL }
                initCount = totalLevels
            }
            clipped = [Float](unsafeUninitializedCapacity: totalLevels) { buf, initCount in
                for i in 0..<prefix { buf[i] = lowC }
                for i in 0..<levelCount { buf[prefix &+ i] = sumC[i] / total }
                for i in (prefix + levelCount)..<totalLevels { buf[i] = highC }
                initCount = totalLevels
            }
        }

        fileprivate init(lightness: [Float], clipped: [Float]) {
            self.lightness = lightness
            self.clipped = clipped
        }

        func lightness(at level: Float) -> Float { Self.interpolate(lightness, row: 0, at: level) }
        func clipped(at level: Float) -> Float { Self.interpolate(clipped, row: 0, at: level) }

        @inline(__always)
        static func interpolate(_ table: [Float], row: Int, at level: Float) -> Float {
            let t = (min(max(level, -AutoPrint.bound), AutoPrint.darkenLimit) + AutoPrint.bound) / step
            let index = min(Int(t), levels.count - 2), f = t - Float(index), base = row * levels.count + index
            return table[base] + f * (table[base + 1] - table[base])
        }
    }

    struct RenderedLink: Sendable {
        var link: Link
        var earlier: Response
        var later: Response

        static func points(_ link: Link) -> (earlier: [SIMD3<Float>], later: [SIMD3<Float>], weights: [Float],
                                             earlierBases: [Float], laterBases: [Float])? {
            @inline(__always) func finite(_ v: SIMD3<Float>) -> Bool { v.x.isFinite && v.y.isFinite && v.z.isFinite }
            let cap = min(link.weights.count, min(link.earlierSamples.count, link.laterSamples.count))
            var earlier: [SIMD3<Float>] = [], later: [SIMD3<Float>] = [], weights: [Float] = []
            var earlierBases: [Float] = [], laterBases: [Float] = []
            earlier.reserveCapacity(cap); later.reserveCapacity(cap); weights.reserveCapacity(cap)
            earlierBases.reserveCapacity(cap); laterBases.reserveCapacity(cap)
            let floorExp = exp2(ExposureAnalyzer.floorStops)
            @inline(__always) func base(_ values: [Float], at k: Int, rgb: SIMD3<Float>) -> Float {
                if k < values.count, values[k].isFinite { return values[k] }
                return log2(max(floorExp, (rgb * Rec2020.luma).sum() / 0.18))
            }
            var total: Float = 0
            for k in 0..<cap {
                let weight = link.weights[k]
                guard weight > 0 && weight.isFinite else { continue }
                let e = link.earlierSamples[k], l = link.laterSamples[k]
                guard finite(e) && finite(l) else { continue }
                earlier.append(e)
                later.append(l)
                weights.append(weight)
                earlierBases.append(base(link.earlierBaseStops, at: k, rgb: e))
                laterBases.append(base(link.laterBaseStops, at: k, rgb: l))
                total += weight
            }
            return total > 0 && total.isFinite ? (earlier, later, weights, earlierBases, laterBases) : nil
        }
    }

    @inline(__always)
    static func lightness(_ y: Float) -> Float {
        let v = min(max(y, 0), 1)
        return v > 0.008856 ? 116 * cbrt(v) - 16 : 903.3 * v
    }

    private struct ParallelOutput<Element>: @unchecked Sendable {
        let storage: UnsafeMutableBufferPointer<Element>
        func write(_ value: Element, at index: Int) { storage[index] = value }
    }

    private struct ParallelRead<Element>: @unchecked Sendable {
        let value: Element
    }

    static func renderedLinks(_ input: Input, links: [Link], aims: [URL: PrintAim], maximumMove: Float? = nil) -> [RenderedLink] {
        guard !links.isEmpty else { return [] }
        let frameCount = input.frames.count
        var remaining = [Int](repeating: 0, count: frameCount)
        var frameMasks = [(UInt64, UInt64)](repeating: (0, 0), count: frameCount)
        var linkTotalWeights = [Float](repeating: -1, count: links.count)
        let floorExp = exp2(ExposureAnalyzer.floorStops)
        @Sendable @inline(__always) func finite3(_ v: SIMD3<Float>) -> Bool { v.x.isFinite && v.y.isFinite && v.z.isFinite }
        links.withUnsafeBufferPointer { linksBuf in
            let lBase = linksBuf.baseAddress!
            let linkCount = linksBuf.count
            remaining.withUnsafeMutableBufferPointer { remBuf in
                frameMasks.withUnsafeMutableBufferPointer { maskBuf in
                    linkTotalWeights.withUnsafeMutableBufferPointer { ltwBuf in
                        let remPtr = remBuf.baseAddress!
                        let maskPtr = maskBuf.baseAddress!
                        let ltwPtr = ltwBuf.baseAddress!
                        for li in 0..<linkCount {
                            let lp = lBase + li
                            let eIdx = lp.pointee.earlier
                            let lIdx = lp.pointee.later
                            remPtr[eIdx] &+= 1
                            remPtr[lIdx] &+= 1
                            let cap = min(lp.pointee.weights.count,
                                          min(lp.pointee.earlierSamples.count, lp.pointee.laterSamples.count))
                            let eCount = lp.pointee.earlierBaseStops.count
                            let lCount = lp.pointee.laterBaseStops.count
                            var eMask = maskPtr[eIdx]
                            var lMask = maskPtr[lIdx]
                            var allValid = cap > 0 && eCount >= cap && lCount >= cap
                            var totalW: Float = 0
                            lp.pointee.weights.withUnsafeBufferPointer { wBuf in
                                lp.pointee.earlierSamples.withUnsafeBufferPointer { esBuf in
                                    lp.pointee.laterSamples.withUnsafeBufferPointer { lsBuf in
                                        lp.pointee.earlierBaseStops.withUnsafeBufferPointer { ebBuf in
                                            lp.pointee.laterBaseStops.withUnsafeBufferPointer { lbBuf in
                                                let wp = wBuf.baseAddress
                                                let esp = esBuf.baseAddress
                                                let lsp = lsBuf.baseAddress
                                                let ebp = ebBuf.baseAddress
                                                let lbp = lbBuf.baseAddress
                                                if allValid, let wp, let esp, let lsp, let ebp, let lbp {
                                                    for k in 0..<cap {
                                                        let w = wp[k]
                                                        guard w > 0 && w.isFinite else { allValid = false; continue }
                                                        let e = esp[k], l = lsp[k]
                                                        guard finite3(e) && finite3(l) else { allValid = false; continue }
                                                        let ebRaw = ebp[k]
                                                        let eb: Float
                                                        if ebRaw.isFinite {
                                                            eb = ebRaw
                                                        } else {
                                                            allValid = false
                                                            eb = log2(max(floorExp, (e * Rec2020.luma).sum() / 0.18))
                                                        }
                                                        let lbRaw = lbp[k]
                                                        let lb: Float
                                                        if lbRaw.isFinite {
                                                            lb = lbRaw
                                                        } else {
                                                            allValid = false
                                                            lb = log2(max(floorExp, (l * Rec2020.luma).sum() / 0.18))
                                                        }
                                                        totalW += w
                                                        PrintPatchBatch.markToneMask(eb, into: &eMask)
                                                        PrintPatchBatch.markToneMask(lb, into: &lMask)
                                                    }
                                                } else if let wp, let esp, let lsp {
                                                    for k in 0..<cap {
                                                        let w = wp[k]
                                                        guard w > 0 && w.isFinite else { allValid = false; continue }
                                                        let e = esp[k], l = lsp[k]
                                                        guard finite3(e) && finite3(l) else { allValid = false; continue }
                                                        let eb: Float
                                                        if k < eCount, let ebp, ebp[k].isFinite {
                                                            eb = ebp[k]
                                                        } else {
                                                            allValid = false
                                                            eb = log2(max(floorExp, (e * Rec2020.luma).sum() / 0.18))
                                                        }
                                                        let lb: Float
                                                        if k < lCount, let lbp, lbp[k].isFinite {
                                                            lb = lbp[k]
                                                        } else {
                                                            allValid = false
                                                            lb = log2(max(floorExp, (l * Rec2020.luma).sum() / 0.18))
                                                        }
                                                        totalW += w
                                                        PrintPatchBatch.markToneMask(eb, into: &eMask)
                                                        PrintPatchBatch.markToneMask(lb, into: &lMask)
                                                    }
                                                }
                                            }
                                        }
                                    }
                                }
                            }
                            if allValid && totalW > 0 && totalW.isFinite {
                                ltwPtr[li] = totalW
                            }
                            maskPtr[eIdx] = eMask
                            maskPtr[lIdx] = lMask
                        }
                    }
                }
            }
        }

        struct ResolvedKey: Hashable {
            let stockID: String
            let processID: String?
            let printMediumID: String?
        }
        struct NegKey: Hashable {
            let stockID: String
            let processID: String?
            let printMediumID: String?
            let ratedBits: UInt32
            let illuminantID: String?
            let toneVersion: String
        }
        struct CtxKey: Hashable {
            let stockID: String
            let controls: RollControls
        }
        struct CachedStockContext {
            let stockIndex: Int
            let levelCtx: RollControls.StockLevelContext
            var toneInit: Bool
            var negOffset: Int
            var writerTemplate: PrintTone.BatchWriter?
            var writerFailed: Bool
            let fastEvalTemplate: PrintPatchBatch.FastEvalPlan?
        }
        var resolvedCache: [ResolvedKey: (stock: Stock, index: Int)] = [:]
        var uniqueResolved: [Stock] = []
        var uniqueNegHalves: [[SIMD4<Float16>]] = []
        var uniquePrintHalves: [[SIMD4<Float16>]] = []
        var negCache: [NegKey: (offset: Int, gray: SIMD3<Float>?)] = [:]
        var negSlab: [SIMD3<Float>] = []
        var ctxList: [CachedStockContext] = []
        var ctxIndex: [CtxKey: Int] = [:]
        var lastCtxKey: CtxKey? = nil
        var lastCtxIdx: Int = -1
        let hasFrameStocks = !input.frameStocks.isEmpty
        let hasFrameControls = !input.frameControls.isEmpty

        func stockContextIndex(for stock: Stock, controls: RollControls) -> Int {
            let key = CtxKey(stockID: stock.id, controls: controls)
            if lastCtxIdx >= 0, lastCtxKey == key {
                return lastCtxIdx
            }
            if let idx = ctxIndex[key] {
                lastCtxKey = key
                lastCtxIdx = idx
                return idx
            }
            let look = controls.filmLook(for: stock)
            let rKey = ResolvedKey(stockID: stock.id, processID: look.processID, printMediumID: look.printMediumID)
            let resolved: Stock
            let stockIndex: Int
            if let cached = resolvedCache[rKey] {
                resolved = cached.stock
                stockIndex = cached.index
            } else {
                let r = (try? stock.resolved(processID: look.processID, printMediumID: look.printMediumID)) ?? stock
                let idx = uniqueResolved.count
                uniqueResolved.append(r)
                uniqueNegHalves.append(r.negative.cachedHalfTable())
                uniquePrintHalves.append(r.print.cachedHalfTable())
                resolvedCache[rKey] = (r, idx)
                resolved = r
                stockIndex = idx
            }
            let levelCtx = RollControls.StockLevelContext(controls: controls, stock: stock, resolved: resolved)
            let templateSettings = levelCtx.fastBaseSettings(aim: PrintAim(level: 0, burn: 1, dodge: 0))
            let fastEvalTemplate = PrintPatchBatch.FastEvalPlan(resolvedStock: resolved,
                                                                baseSettings: templateSettings,
                                                                burn: 0)
            let idx = ctxList.count
            ctxList.append(CachedStockContext(stockIndex: stockIndex, levelCtx: levelCtx,
                                              toneInit: false, negOffset: -1,
                                              writerTemplate: nil, writerFailed: false,
                                              fastEvalTemplate: fastEvalTemplate))
            ctxIndex[key] = idx
            lastCtxKey = key
            lastCtxIdx = idx
            return idx
        }

        func ensureToneTemplate(ctxIdx: Int) {
            guard !ctxList[ctxIdx].toneInit else { return }
            let levelCtx = ctxList[ctxIdx].levelCtx
            let resolved = levelCtx.resolved
            let templateSettings = levelCtx.fastBaseSettings(aim: PrintAim(level: 0, burn: 0, dodge: 0))
            var negOffset = -1
            var negGray: SIMD3<Float>? = nil
            if resolved.monochrome == nil {
                let nKey = NegKey(stockID: resolved.id, processID: templateSettings.processID,
                                  printMediumID: templateSettings.printMediumID,
                                  ratedBits: templateSettings.exposureStops(boxSpeed: resolved.boxSpeed).bitPattern,
                                  illuminantID: templateSettings.captureIlluminantID,
                                  toneVersion: PrintTone.currentVersion)
                if let cached = negCache[nKey] {
                    negOffset = cached.offset
                    negGray = cached.gray
                } else {
                    let built = PrintTone.negativeTable(resolvedStock: resolved, settings: templateSettings)
                    let off = negSlab.count
                    negSlab.append(contentsOf: built.values)
                    negCache[nKey] = (off, built.gray)
                    negOffset = off
                    negGray = built.gray
                }
            }
            var writerTemplate: PrintTone.BatchWriter? = nil
            var writerFailed = false
            do {
                let w = try PrintTone(burn: 0, dodge: 0, referenceStops: 0)
                    .makeBatchWriter(resolvedStock: resolved, settings: templateSettings,
                                     hasPrecomputedNegatives: negOffset >= 0)
                if negOffset >= 0 && negGray != w.gray {
                    negOffset = -1
                    writerTemplate = try PrintTone(burn: 0, dodge: 0, referenceStops: 0)
                        .makeBatchWriter(resolvedStock: resolved, settings: templateSettings,
                                         hasPrecomputedNegatives: false)
                } else {
                    writerTemplate = w
                }
            } catch {
                writerFailed = true
            }
            ctxList[ctxIdx].toneInit = true
            ctxList[ctxIdx].negOffset = negOffset
            ctxList[ctxIdx].writerTemplate = writerTemplate
            ctxList[ctxIdx].writerFailed = writerFailed
        }

        let batchSize = 256
        let grid = Response.levels
        let totalLevels = grid.count
        let entries = PrintPatchBatch.toneTableEntries
        var prints = [FramePrint?](repeating: nil, count: frameCount)
        var failedPrints = [Bool](repeating: false, count: frameCount)
        var output: [RenderedLink] = []
        output.reserveCapacity(links.count)

        struct StockSamplerPair: Sendable {
            let negative: LUT3D.Sampler
            let negativeHalf: LUT3D.HalfSampler
            let print: LUT3D.Sampler
            let printHalf: LUT3D.HalfSampler
            let white: SIMD3<Float>
        }
        func withStockSamplers(_ stocks: [Stock], _ negHalves: [[SIMD4<Float16>]], _ printHalves: [[SIMD4<Float16>]],
                               index: Int = 0, acc: inout [StockSamplerPair],
                               _ body: (UnsafeBufferPointer<StockSamplerPair>) -> Void) {
            if index == stocks.count {
                acc.withUnsafeBufferPointer(body)
                return
            }
            let s = stocks[index]
            s.negative.withSampler { neg in
                s.negative.withHalfSampler(negHalves[index]) { negHalf in
                    s.print.withSampler { pr in
                        s.print.withHalfSampler(printHalves[index]) { prHalf in
                            let white = pr.sample(encoded: SIMD3(repeating: 1))
                            acc.append(StockSamplerPair(negative: neg, negativeHalf: negHalf, print: pr, printHalf: prHalf, white: white))
                            withStockSamplers(stocks, negHalves, printHalves, index: index + 1, acc: &acc, body)
                        }
                    }
                }
            }
        }

        struct DirectSlot: Sendable {
            var active: Bool = false
            var stockIndex: Int = 0
            var first: Int = 0
            var count: Int = 0
            var workOffset: Int = 0
            var toneSlotOffset: Int = -1
            var toneEntryBase: Int = 0
            var firstBurnEntry: Int = 0
            var firstBurnFallEntry: Int = 0
            var tonesIncludeOffset: Bool = false
            var evalPlan: PrintPatchBatch.FastEvalPlan? = nil
        }

        let defaultCtxIdx = (!hasFrameStocks && !hasFrameControls)
            ? stockContextIndex(for: input.stock, controls: input.controls) : -1

        for batchStart in stride(from: 0, to: links.count, by: batchSize) {
            if Task.isCancelled { return [] }
            let batchEnd = min(links.count, batchStart + batchSize)
            let batchCount = batchEnd - batchStart

            var batchUseCount = [Int](repeating: 0, count: frameCount)
            links.withUnsafeBufferPointer { linksBuf in
                let bBase = linksBuf.baseAddress! + batchStart
                for k in 0..<batchCount {
                    batchUseCount[bBase[k].earlier] &+= 1
                    batchUseCount[bBase[k].later] &+= 1
                }
            }
            var missing: [Int] = []
            missing.reserveCapacity(frameCount)
            for i in 0..<frameCount where batchUseCount[i] > 0 && prints[i] == nil && !failedPrints[i] {
                missing.append(i)
            }
            var directSlots = [DirectSlot](repeating: DirectSlot(), count: frameCount)

            struct FrameSetup: Sendable {
                let frameIndex: Int
                let resolved: Stock
                let baseSettings: DevelopSettings?
                let burn: Float
                let first: Int
                let count: Int
                let workOffset: Int
                let toneSlotOffset: Int
                let toneEntryBase: Int
                let toneEntrySpan: Int
                let needsPrintMaterialize: Bool
            }
            struct FrameWorkPlan: Sendable {
                let levelPlan: RollControls.LevelPlan
                let toneWriter: PrintTone.BatchWriter?
                let stockIndex: Int
                let negOffset: Int
                let mask: (UInt64, UInt64)
                let first: Int
                let count: Int
                let workOffset: Int
                let toneSlotOffset: Int
                let toneEntryBase: Int
                let toneEntryLimit: Int
                let tonesIncludeOffset: Bool
            }
            struct ChunkJob: Sendable {
                let planIndex: Int
                let loStart: Int
                let loEnd: Int
            }
            var setups: [FrameSetup] = []
            var plans: [FrameWorkPlan] = []
            setups.reserveCapacity(missing.count)
            plans.reserveCapacity(missing.count)
            var totalWork = 0
            var totalToneSlots = 0
            for index in missing {
                let url = input.frames[index].url
                guard let aim = aims[url] else {
                    failedPrints[index] = true
                    continue
                }
                let reachable = maximumMove.map { max(-AutoPrint.bound, aim.level - $0)...min(AutoPrint.darkenLimit, aim.level + $0) }
                let first = reachable.flatMap { range in grid.lastIndex { $0 <= range.lowerBound } } ?? 0
                let last = reachable.flatMap { range in grid.firstIndex { $0 >= range.upperBound } } ?? (grid.count - 1)
                let count = max(0, last - first + 1)
                guard count > 0 else {
                    failedPrints[index] = true
                    continue
                }
                let ctxIdx: Int
                if defaultCtxIdx >= 0 {
                    ctxIdx = defaultCtxIdx
                } else {
                    let stock = hasFrameStocks ? (input.frameStocks[url] ?? input.stock) : input.stock
                    let controls = hasFrameControls ? input.controls(for: url) : input.controls
                    ctxIdx = stockContextIndex(for: stock, controls: controls)
                }
                let toneActive = aim.burn != 0 || aim.dodge != 0
                let writer: PrintTone.BatchWriter?
                let negOffset: Int
                if toneActive {
                    guard aim.burn.isFinite, aim.dodge.isFinite, aim.burn >= 0, aim.dodge >= 0 else {
                        failedPrints[index] = true
                        continue
                    }
                    ensureToneTemplate(ctxIdx: ctxIdx)
                    let ctx = ctxList[ctxIdx]
                    guard !ctx.writerFailed, var w = ctx.writerTemplate else {
                        failedPrints[index] = true
                        continue
                    }
                    w.burn = aim.burn
                    w.dodge = aim.dodge
                    writer = w
                    negOffset = ctx.negOffset
                } else {
                    writer = nil
                    negOffset = -1
                }
                let ctx = ctxList[ctxIdx]
                let levelPlan = ctx.levelCtx.levelPlan(aim: aim)
                let mask = frameMasks[index]
                let hasMaskBits = (mask.0 | mask.1) != 0
                let toneEntryBase: Int
                let toneEntrySpan: Int
                let toneSlotOffset: Int
                if writer != nil {
                    if hasMaskBits {
                        let minE = mask.0 != 0 ? mask.0.trailingZeroBitCount : (64 + mask.1.trailingZeroBitCount)
                        let rawMaxE = mask.1 != 0 ? (127 - mask.1.leadingZeroBitCount) : (63 - mask.0.leadingZeroBitCount)
                        let maxE = min(rawMaxE, entries - 1)
                        let clampedMin = min(minE, maxE)
                        toneEntryBase = clampedMin
                        toneEntrySpan = maxE - clampedMin + 1
                    } else {
                        toneEntryBase = 0
                        toneEntrySpan = 1
                    }
                    toneSlotOffset = totalToneSlots
                    totalToneSlots += count * toneEntrySpan
                } else {
                    toneEntryBase = 0
                    toneEntrySpan = 0
                    toneSlotOffset = -1
                }
                let fastEval = ctx.fastEvalTemplate?.with(hasTone: toneActive, hasBurn: aim.burn != 0)
                let staysPastBatch = remaining[index] > batchUseCount[index]
                let needsMaterialize = staysPastBatch || fastEval == nil
                let baseSettings: DevelopSettings?
                if needsMaterialize {
                    let stock = hasFrameStocks ? (input.frameStocks[url] ?? input.stock) : input.stock
                    let controls = hasFrameControls ? input.controls(for: url) : input.controls
                    let firstAim = PrintAim(level: grid[first], cast: aim.cast, burn: aim.burn, dodge: aim.dodge, indoorBalance: aim.indoorBalance)
                    baseSettings = controls.settings(for: stock, aim: firstAim)
                } else {
                    baseSettings = nil
                }
                let tonesIncludeOffset = !needsMaterialize
                let firstBurnEntry = writer?.firstBurnEntry(minReferenceStops: grid[first]) ?? entries
                let firstBurnFallEntry = writer?.firstBurnFallEntry(minReferenceStops: grid[first]) ?? entries
                if let fastEval {
                    directSlots[index] = DirectSlot(active: true, stockIndex: ctx.stockIndex, first: first, count: count,
                                                    workOffset: totalWork, toneSlotOffset: toneSlotOffset,
                                                    toneEntryBase: toneEntryBase, firstBurnEntry: firstBurnEntry,
                                                    firstBurnFallEntry: firstBurnFallEntry,
                                                    tonesIncludeOffset: tonesIncludeOffset,
                                                    evalPlan: fastEval)
                }
                setups.append(FrameSetup(frameIndex: index, resolved: ctx.levelCtx.resolved, baseSettings: baseSettings,
                                         burn: aim.burn, first: first, count: count,
                                         workOffset: totalWork, toneSlotOffset: toneSlotOffset,
                                         toneEntryBase: toneEntryBase, toneEntrySpan: toneEntrySpan,
                                         needsPrintMaterialize: needsMaterialize))
                plans.append(FrameWorkPlan(levelPlan: levelPlan, toneWriter: writer, stockIndex: ctx.stockIndex,
                                           negOffset: negOffset, mask: mask, first: first, count: count,
                                           workOffset: totalWork, toneSlotOffset: toneSlotOffset,
                                           toneEntryBase: toneEntryBase,
                                           toneEntryLimit: toneEntryBase + toneEntrySpan,
                                           tonesIncludeOffset: tonesIncludeOffset))
                totalWork += count
            }
            if Task.isCancelled { return [] }

            let workOffsetsPtr = UnsafeMutablePointer<SIMD3<Float>>.allocate(capacity: max(1, totalWork))
            defer { workOffsetsPtr.deallocate() }
            let workTonesPtr = UnsafeMutablePointer<SIMD4<Float>>.allocate(capacity: max(1, totalToneSlots))
            defer { workTonesPtr.deallocate() }
            var workFailed = [Bool](repeating: false, count: setups.count)
            var chunks: [ChunkJob] = []
            if !setups.isEmpty {
                let chunkSize = 16
                chunks.reserveCapacity((totalWork + chunkSize - 1) / chunkSize + setups.count)
                for (pi, s) in setups.enumerated() {
                    var lo = 0
                    while lo < s.count {
                        let hi = min(s.count, lo + chunkSize)
                        chunks.append(ChunkJob(planIndex: pi, loStart: lo, loEnd: hi))
                        lo = hi
                    }
                }
            }

            var samplerAcc: [StockSamplerPair] = []
            samplerAcc.reserveCapacity(uniqueResolved.count)
            withStockSamplers(uniqueResolved, uniqueNegHalves, uniquePrintHalves, acc: &samplerAcc) { samplersBuf in
                negSlab.withUnsafeBufferPointer { negSlabBuf in
                    grid.withUnsafeBufferPointer { gridBuf in
                        plans.withUnsafeBufferPointer { plansBuf in
                            chunks.withUnsafeBufferPointer { chunksBuf in
                                workFailed.withUnsafeMutableBufferPointer { failBuf in
                                    let offBase = workOffsetsPtr
                                    let toneBase: UnsafeMutablePointer<SIMD4<Float>>? = totalToneSlots > 0 ? workTonesPtr : nil
                                    if !chunksBuf.isEmpty {
                                        struct ParallelCtx: @unchecked Sendable {
                                            let samplers: UnsafePointer<StockSamplerPair>
                                            let negSlab: UnsafePointer<SIMD3<Float>>?
                                            let grid: UnsafePointer<Float>
                                            let plans: UnsafePointer<FrameWorkPlan>
                                            let chunks: UnsafePointer<ChunkJob>
                                            let outOff: UnsafeMutablePointer<SIMD3<Float>>
                                            let outTone: UnsafeMutablePointer<SIMD4<Float>>?
                                            let outFail: UnsafeMutablePointer<Bool>
                                        }
                                        let ctx = ParallelCtx(
                                            samplers: samplersBuf.baseAddress!,
                                            negSlab: negSlabBuf.baseAddress,
                                            grid: gridBuf.baseAddress!,
                                            plans: plansBuf.baseAddress!,
                                            chunks: chunksBuf.baseAddress!,
                                            outOff: offBase,
                                            outTone: toneBase,
                                            outFail: failBuf.baseAddress!
                                        )
                                        let chunkCount = chunksBuf.count
                                        DispatchQueue.concurrentPerform(iterations: chunkCount) { ci in
                                            let job = ctx.chunks[ci]
                                            let plan = ctx.plans[job.planIndex]
                                            let sp = ctx.samplers[plan.stockIndex]
                                            let negPtr: UnsafePointer<SIMD3<Float>>? = (plan.negOffset >= 0 && ctx.negSlab != nil)
                                                ? (ctx.negSlab! + plan.negOffset) : nil
                                            let levelPlan = plan.levelPlan
                                            let writer = plan.toneWriter
                                            let mask = plan.mask
                                            let first = plan.first
                                            let count = plan.count
                                            let workBase = plan.workOffset
                                            let toneSlot = plan.toneSlotOffset
                                            let entryBase = plan.toneEntryBase
                                            let entryLimit = plan.toneEntryLimit
                                            let bakeOffset = plan.tonesIncludeOffset
                                            for lo in job.loStart..<job.loEnd {
                                                let level = ctx.grid[first &+ lo]
                                                let resolvedLevel = levelPlan.resolve(level: level, negative: sp.negative, print: sp.print)
                                                ctx.outOff[workBase &+ lo] = resolvedLevel.printOffset
                                                if let writer, let toneOutBase = ctx.outTone {
                                                    let dest = toneOutBase + (toneSlot &+ lo)
                                                    do {
                                                        try writer.writeTable(referenceStops: level,
                                                                              labBalance: resolvedLevel.labBalance,
                                                                              printExposure: 0,
                                                                              white: sp.white,
                                                                              negSampler: sp.negative,
                                                                              printSampler: sp.print,
                                                                              negValues: negPtr,
                                                                              neededMask: mask,
                                                                              entryBase: entryBase,
                                                                              entryLimit: entryLimit,
                                                                              entryStride: count,
                                                                              addPrintOffset: bakeOffset ? resolvedLevel.printOffset : .zero,
                                                                              into: dest)
                                                    } catch {
                                                        ctx.outFail[job.planIndex] = true
                                                    }
                                                }
                                            }
                                        }
                                    }

                                    if Task.isCancelled { return }
                                    for (si, s) in setups.enumerated() {
                                        if failBuf[si] {
                                            failedPrints[s.frameIndex] = true
                                            directSlots[s.frameIndex].active = false
                                        } else if s.needsPrintMaterialize {
                                            let start = s.workOffset
                                            let end = start + s.count
                                            let offs = Array(UnsafeBufferPointer(start: offBase + start, count: end - start))
                                            var flatTones: [SIMD4<Float>]
                                            if s.toneSlotOffset >= 0, let toneBase {
                                                flatTones = [SIMD4<Float>](repeating: .zero, count: s.count * entries)
                                                let src = toneBase + s.toneSlotOffset
                                                let mask = frameMasks[s.frameIndex]
                                                flatTones.withUnsafeMutableBufferPointer { dstBuf in
                                                    let dst = dstBuf.baseAddress!
                                                    let eBase = s.toneEntryBase
                                                    let eSpan = s.toneEntrySpan
                                                    let cnt = s.count
                                                    for ei in 0..<eSpan {
                                                        let e = eBase &+ ei
                                                        let bitSet = e < 64
                                                            ? ((mask.0 & (UInt64(1) << UInt64(e))) != 0)
                                                            : ((mask.1 & (UInt64(1) << UInt64(e - 64))) != 0)
                                                        guard bitSet else { continue }
                                                        let row = src + ei &* cnt
                                                        for lo in 0..<cnt {
                                                            dst[lo &* entries &+ e] = row[lo]
                                                        }
                                                    }
                                                }
                                            } else {
                                                flatTones = []
                                            }
                                            prints[s.frameIndex] = FramePrint(resolved: s.resolved, baseSettings: s.baseSettings!,
                                                                              burn: s.burn, first: s.first, offsets: offs,
                                                                              toneTables: flatTones)
                                        }
                                    }

                                    let readPrints = ParallelRead(value: prints)
                                    let samplersBase = samplersBuf.baseAddress
                                    let sideCount = batchCount &* 2
                                    var sideOrder = [Int](repeating: 0, count: sideCount)
                                    var burnCursor = 0
                                    var nonBurnCursor = sideCount
                                    links.withUnsafeBufferPointer { linksBuf in
                                        let batchBase = linksBuf.baseAddress! + batchStart
                                        for k in 0..<batchCount {
                                            let lp = batchBase + k
                                            let eBurn = directSlots[lp.pointee.earlier].evalPlan?.hasBurn == true
                                            if eBurn { sideOrder[burnCursor] = k &* 2; burnCursor &+= 1 }
                                            else { nonBurnCursor &-= 1; sideOrder[nonBurnCursor] = k &* 2 }
                                            let lBurn = directSlots[lp.pointee.later].evalPlan?.hasBurn == true
                                            if lBurn { sideOrder[burnCursor] = k &* 2 &+ 1; burnCursor &+= 1 }
                                            else { nonBurnCursor &-= 1; sideOrder[nonBurnCursor] = k &* 2 &+ 1 }
                                        }
                                        var sideResponses = [Response?](repeating: nil, count: sideCount)
                                        linkTotalWeights.withUnsafeBufferPointer { ltwBuf in
                                            directSlots.withUnsafeBufferPointer { slotsBuf in
                                                sideOrder.withUnsafeBufferPointer { orderBuf in
                                                    sideResponses.withUnsafeMutableBufferPointer { sideOutBuf in
                                                        struct EvalCtx: @unchecked Sendable {
                                                            let batchPtr: UnsafePointer<Link>
                                                            let ltwPtr: UnsafePointer<Float>
                                                            let samplers: UnsafePointer<StockSamplerPair>?
                                                            let slots: UnsafePointer<DirectSlot>
                                                            let order: UnsafePointer<Int>
                                                            let offBase: UnsafePointer<SIMD3<Float>>?
                                                            let toneBase: UnsafePointer<SIMD4<Float>>?
                                                            let sideOut: UnsafeMutablePointer<Response?>
                                                        }
                                                        let ectx = EvalCtx(
                                                            batchPtr: batchBase,
                                                            ltwPtr: ltwBuf.baseAddress! + batchStart,
                                                            samplers: samplersBase,
                                                            slots: slotsBuf.baseAddress!,
                                                            order: orderBuf.baseAddress!,
                                                            offBase: offBase,
                                                            toneBase: toneBase,
                                                            sideOut: sideOutBuf.baseAddress!
                                                        )
                                                        DispatchQueue.concurrentPerform(iterations: sideCount) { taskIdx in
                                                            guard !Task.isCancelled else { return }
                                                            let sideId = ectx.order[taskIdx]
                                                            let k = sideId >> 1
                                                            let isLater = (sideId & 1) != 0
                                                            let linkPtr = ectx.batchPtr + k
                                                            let frameIdx = isLater ? linkPtr.pointee.later : linkPtr.pointee.earlier
                                                            let slot = ectx.slots[frameIdx]
                                                            if slot.active, let plan = slot.evalPlan,
                                                               let samplersPtr = ectx.samplers, let offsetsPtr = ectx.offBase {
                                                                let totalWeight = ectx.ltwPtr[k]
                                                                if totalWeight > 0 {
                                                                    let cap = min(linkPtr.pointee.weights.count,
                                                                                  min(linkPtr.pointee.earlierSamples.count, linkPtr.pointee.laterSamples.count))
                                                                    let sp = samplersPtr[slot.stockIndex]
                                                                    let tonePtr = (slot.toneSlotOffset >= 0 && ectx.toneBase != nil)
                                                                        ? (ectx.toneBase! + slot.toneSlotOffset) : nil
                                                                    linkPtr.pointee.weights.withUnsafeBufferPointer { wBuf in
                                                                        @inline(__always)
                                                                        func evalWith(_ sBuf: UnsafeBufferPointer<SIMD3<Float>>,
                                                                                      _ sbBuf: UnsafeBufferPointer<Float>) {
                                                                            let res = plan.evaluate(
                                                                                negHalfSampler: sp.negativeHalf, printHalfSampler: sp.printHalf,
                                                                                offsets: offsetsPtr + slot.workOffset, toneTables: tonePtr,
                                                                                toneEntryBase: slot.toneEntryBase,
                                                                                firstBurnEntry: slot.firstBurnEntry,
                                                                                firstBurnFallEntry: slot.firstBurnFallEntry,
                                                                                tonesIncludeOffset: slot.tonesIncludeOffset,
                                                                                levels: slot.count, samples: sBuf.baseAddress!, weights: wBuf.baseAddress!,
                                                                                bases: sbBuf.baseAddress, sampleCount: cap,
                                                                                totalWeight: totalWeight, first: slot.first,
                                                                                totalLevels: totalLevels
                                                                            )
                                                                            ectx.sideOut[sideId] = Response(lightness: res.lightness, clipped: res.clipped)
                                                                        }
                                                                        if isLater {
                                                                            linkPtr.pointee.laterSamples.withUnsafeBufferPointer { sBuf in
                                                                                linkPtr.pointee.laterBaseStops.withUnsafeBufferPointer { sbBuf in
                                                                                    evalWith(sBuf, sbBuf)
                                                                                }
                                                                            }
                                                                        } else {
                                                                            linkPtr.pointee.earlierSamples.withUnsafeBufferPointer { sBuf in
                                                                                linkPtr.pointee.earlierBaseStops.withUnsafeBufferPointer { sbBuf in
                                                                                    evalWith(sBuf, sbBuf)
                                                                                }
                                                                            }
                                                                        }
                                                                    }
                                                                    return
                                                                }
                                                                guard let points = RenderedLink.points(linkPtr.pointee) else { return }
                                                                var tw: Float = 0
                                                                for w in points.weights { tw += w }
                                                                let sp = samplersPtr[slot.stockIndex]
                                                                let tonePtr = (slot.toneSlotOffset >= 0 && ectx.toneBase != nil)
                                                                    ? (ectx.toneBase! + slot.toneSlotOffset) : nil
                                                                let pts = isLater ? points.later : points.earlier
                                                                let bs = isLater ? points.laterBases : points.earlierBases
                                                                pts.withUnsafeBufferPointer { pBuf in
                                                                    points.weights.withUnsafeBufferPointer { wp in
                                                                        bs.withUnsafeBufferPointer { bBuf in
                                                                            let res = plan.evaluate(
                                                                                negHalfSampler: sp.negativeHalf, printHalfSampler: sp.printHalf,
                                                                                offsets: offsetsPtr + slot.workOffset, toneTables: tonePtr,
                                                                                toneEntryBase: slot.toneEntryBase,
                                                                                firstBurnEntry: slot.firstBurnEntry,
                                                                                firstBurnFallEntry: slot.firstBurnFallEntry,
                                                                                tonesIncludeOffset: slot.tonesIncludeOffset,
                                                                                levels: slot.count, samples: pBuf.baseAddress!, weights: wp.baseAddress!,
                                                                                bases: bBuf.baseAddress, sampleCount: points.weights.count,
                                                                                totalWeight: tw, first: slot.first, totalLevels: totalLevels
                                                                            )
                                                                            ectx.sideOut[sideId] = Response(lightness: res.lightness, clipped: res.clipped)
                                                                        }
                                                                    }
                                                                }
                                                                return
                                                            }
                                                            guard let points = RenderedLink.points(linkPtr.pointee),
                                                                  let pr = readPrints.value[frameIdx] else { return }
                                                            let pts = isLater ? points.later : points.earlier
                                                            let bs = isLater ? points.laterBases : points.earlierBases
                                                            ectx.sideOut[sideId] = Response(samples: pts, weights: points.weights, print: pr, baseStops: bs)
                                                        }
                                                    }
                                                }
                                            }
                                        }
                                        if Task.isCancelled { return }
                                        for k in 0..<batchCount {
                                            if let e = sideResponses[k &* 2], let l = sideResponses[k &* 2 &+ 1] {
                                                output.append(RenderedLink(link: batchBase[k], earlier: e, later: l))
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
            if Task.isCancelled { return [] }
            links.withUnsafeBufferPointer { linksBuf in
                let bBase = linksBuf.baseAddress! + batchStart
                for k in 0..<batchCount {
                    let eIdx = bBase[k].earlier
                    let lIdx = bBase[k].later
                    remaining[eIdx] &-= 1
                    if remaining[eIdx] == 0 { prints[eIdx] = nil }
                    remaining[lIdx] &-= 1
                    if remaining[lIdx] == 0 { prints[lIdx] = nil }
                }
            }
        }
        return output
    }
}

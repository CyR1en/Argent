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
        let floorExp = exp2(ExposureAnalyzer.floorStops)
        @inline(__always) func finite3(_ v: SIMD3<Float>) -> Bool { v.x.isFinite && v.y.isFinite && v.z.isFinite }
        for link in links {
            remaining[link.earlier] &+= 1
            remaining[link.later] &+= 1
            let cap = min(link.weights.count, min(link.earlierSamples.count, link.laterSamples.count))
            let eBases = link.earlierBaseStops, lBases = link.laterBaseStops
            let eCount = eBases.count, lCount = lBases.count
            var eMask = frameMasks[link.earlier]
            var lMask = frameMasks[link.later]
            for k in 0..<cap {
                let w = link.weights[k]
                guard w > 0 && w.isFinite else { continue }
                let e = link.earlierSamples[k], l = link.laterSamples[k]
                guard finite3(e) && finite3(l) else { continue }
                let eb = (k < eCount && eBases[k].isFinite)
                    ? eBases[k] : log2(max(floorExp, (e * Rec2020.luma).sum() / 0.18))
                let lb = (k < lCount && lBases[k].isFinite)
                    ? lBases[k] : log2(max(floorExp, (l * Rec2020.luma).sum() / 0.18))
                PrintPatchBatch.markToneMask(eb, into: &eMask)
                PrintPatchBatch.markToneMask(lb, into: &lMask)
            }
            frameMasks[link.earlier] = eMask
            frameMasks[link.later] = lMask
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
        var resolvedCache: [ResolvedKey: (stock: Stock, index: Int)] = [:]
        var uniqueResolved: [Stock] = []
        var negCache: [NegKey: (offset: Int, gray: SIMD3<Float>?)] = [:]
        var negSlab: [SIMD3<Float>] = []

        let batchSize = 256
        let grid = Response.levels
        let entries = PrintPatchBatch.toneTableEntries
        var prints = [FramePrint?](repeating: nil, count: frameCount)
        var failedPrints = [Bool](repeating: false, count: frameCount)
        var output: [RenderedLink] = []
        output.reserveCapacity(links.count)

        struct StockSamplerPair: Sendable {
            let negative: LUT3D.Sampler
            let print: LUT3D.Sampler
            let white: SIMD3<Float>
        }
        func withStockSamplers(_ stocks: [Stock], index: Int = 0,
                               acc: inout [StockSamplerPair],
                               _ body: (UnsafeBufferPointer<StockSamplerPair>) -> Void) {
            if index == stocks.count {
                acc.withUnsafeBufferPointer(body)
                return
            }
            let s = stocks[index]
            s.negative.withSampler { neg in
                s.print.withSampler { pr in
                    let white = pr.sample(encoded: SIMD3(repeating: 1))
                    acc.append(StockSamplerPair(negative: neg, print: pr, white: white))
                    withStockSamplers(stocks, index: index + 1, acc: &acc, body)
                }
            }
        }

        for batchStart in stride(from: 0, to: links.count, by: batchSize) {
            if Task.isCancelled { return [] }
            let batchEnd = min(links.count, batchStart + batchSize)
            let batch = Array(links[batchStart..<batchEnd])

            var missingSet = Set<Int>()
            for link in batch {
                if prints[link.earlier] == nil && !failedPrints[link.earlier] { missingSet.insert(link.earlier) }
                if prints[link.later] == nil && !failedPrints[link.later] { missingSet.insert(link.later) }
            }
            let missing = missingSet.sorted()
            if !missing.isEmpty {
                struct FrameSetup: Sendable {
                    let frameIndex: Int
                    let resolved: Stock
                    let baseSettings: DevelopSettings
                    let burn: Float
                    let first: Int
                    let count: Int
                    let workOffset: Int
                    let toneOffset: Int
                }
                struct FrameWorkPlan: Sendable {
                    let levelPlan: RollControls.LevelPlan
                    let toneWriter: PrintTone.BatchWriter?
                    let stockIndex: Int
                    let negOffset: Int
                    let mask: (UInt64, UInt64)
                    let first: Int
                    let workOffset: Int
                    let toneOffset: Int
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
                var totalToneLevels = 0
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
                    let stock = input.frameStocks[url] ?? input.stock
                    let controls = input.controls(for: url)
                    let firstAim = PrintAim(level: grid[first], cast: aim.cast, burn: aim.burn, dodge: aim.dodge, indoorBalance: aim.indoorBalance)
                    let baseSettings = controls.settings(for: stock, aim: firstAim)
                    let rKey = ResolvedKey(stockID: stock.id, processID: baseSettings.processID, printMediumID: baseSettings.printMediumID)
                    let resolved: Stock
                    let stockIndex: Int
                    if let cached = resolvedCache[rKey] {
                        resolved = cached.stock
                        stockIndex = cached.index
                    } else {
                        let r = (try? stock.resolved(processID: baseSettings.processID, printMediumID: baseSettings.printMediumID)) ?? stock
                        let idx = uniqueResolved.count
                        uniqueResolved.append(r)
                        resolvedCache[rKey] = (r, idx)
                        resolved = r
                        stockIndex = idx
                    }
                    var negOffset = -1
                    var negGray: SIMD3<Float>? = nil
                    if baseSettings.tone.isActive && resolved.monochrome == nil {
                        let nKey = NegKey(stockID: resolved.id, processID: baseSettings.processID, printMediumID: baseSettings.printMediumID,
                                          ratedBits: baseSettings.exposureStops(boxSpeed: resolved.boxSpeed).bitPattern,
                                          illuminantID: baseSettings.captureIlluminantID, toneVersion: baseSettings.tone.version)
                        if let cached = negCache[nKey] {
                            negOffset = cached.offset
                            negGray = cached.gray
                        } else {
                            let built = PrintTone.negativeTable(resolvedStock: resolved, settings: baseSettings)
                            let off = negSlab.count
                            negSlab.append(contentsOf: built.values)
                            negCache[nKey] = (off, built.gray)
                            negOffset = off
                            negGray = built.gray
                        }
                    }
                    let writer: PrintTone.BatchWriter?
                    if baseSettings.tone.isActive {
                        do {
                            let w = try baseSettings.tone.makeBatchWriter(resolvedStock: resolved, settings: baseSettings,
                                                                          hasPrecomputedNegatives: negOffset >= 0)
                            if negOffset >= 0 && negGray != w.gray { negOffset = -1 }
                            writer = w
                        } catch {
                            failedPrints[index] = true
                            continue
                        }
                    } else {
                        writer = nil
                    }
                    let levelPlan = controls.levelPlan(for: stock, resolved: resolved, aim: aim)
                    let toneOffset = writer != nil ? totalToneLevels : -1
                    if writer != nil { totalToneLevels += count }
                    setups.append(FrameSetup(frameIndex: index, resolved: resolved, baseSettings: baseSettings,
                                             burn: aim.burn, first: first, count: count,
                                             workOffset: totalWork, toneOffset: toneOffset))
                    plans.append(FrameWorkPlan(levelPlan: levelPlan, toneWriter: writer, stockIndex: stockIndex,
                                               negOffset: negOffset, mask: frameMasks[index], first: first,
                                               workOffset: totalWork, toneOffset: toneOffset))
                    totalWork += count
                }
                if Task.isCancelled { return [] }
                if !setups.isEmpty {
                    let chunkSize = 16
                    var chunks: [ChunkJob] = []
                    chunks.reserveCapacity((totalWork + chunkSize - 1) / chunkSize + setups.count)
                    for (pi, s) in setups.enumerated() {
                        var lo = 0
                        while lo < s.count {
                            let hi = min(s.count, lo + chunkSize)
                            chunks.append(ChunkJob(planIndex: pi, loStart: lo, loEnd: hi))
                            lo = hi
                        }
                    }
                    var workOffsets = [SIMD3<Float>](repeating: .zero, count: totalWork)
                    var workTones = [SIMD4<Float>](repeating: .zero, count: totalToneLevels * entries)
                    var workFailed = [Bool](repeating: false, count: setups.count)
                    var samplerAcc: [StockSamplerPair] = []
                    samplerAcc.reserveCapacity(uniqueResolved.count)
                    withStockSamplers(uniqueResolved, acc: &samplerAcc) { samplersBuf in
                        negSlab.withUnsafeBufferPointer { negSlabBuf in
                            grid.withUnsafeBufferPointer { gridBuf in
                                plans.withUnsafeBufferPointer { plansBuf in
                                    chunks.withUnsafeBufferPointer { chunksBuf in
                                        workOffsets.withUnsafeMutableBufferPointer { offBuf in
                                            workTones.withUnsafeMutableBufferPointer { toneBuf in
                                                workFailed.withUnsafeMutableBufferPointer { failBuf in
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
                                                        outOff: offBuf.baseAddress!,
                                                        outTone: toneBuf.baseAddress,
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
                                                        let workBase = plan.workOffset
                                                        let toneBase = plan.toneOffset
                                                        for lo in job.loStart..<job.loEnd {
                                                            let level = ctx.grid[first &+ lo]
                                                            let resolvedLevel = levelPlan.resolve(level: level, negative: sp.negative, print: sp.print)
                                                            ctx.outOff[workBase &+ lo] = resolvedLevel.printOffset
                                                            if let writer, let toneOutBase = ctx.outTone {
                                                                let dest = toneOutBase + (toneBase &+ lo) &* entries
                                                                do {
                                                                    try writer.writeTable(referenceStops: level,
                                                                                          labBalance: resolvedLevel.labBalance,
                                                                                          printExposure: 0,
                                                                                          white: sp.white,
                                                                                          negSampler: sp.negative,
                                                                                          printSampler: sp.print,
                                                                                          negValues: negPtr,
                                                                                          neededMask: mask,
                                                                                          into: dest)
                                                                } catch {
                                                                    ctx.outFail[job.planIndex] = true
                                                                }
                                                            }
                                                        }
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
                    for (si, s) in setups.enumerated() {
                        if workFailed[si] {
                            failedPrints[s.frameIndex] = true
                            continue
                        }
                        let start = s.workOffset
                        let end = start + s.count
                        let offs = Array(workOffsets[start..<end])
                        let flatTones: [SIMD4<Float>]
                        if s.toneOffset >= 0 {
                            let tStart = s.toneOffset * entries
                            flatTones = Array(workTones[tStart..<(tStart + s.count * entries)])
                        } else {
                            flatTones = []
                        }
                        prints[s.frameIndex] = FramePrint(resolved: s.resolved, baseSettings: s.baseSettings,
                                                          burn: s.burn, first: s.first, offsets: offs,
                                                          toneTables: flatTones)
                    }
                }
            }

            var rendered = [RenderedLink?](repeating: nil, count: batch.count)
            let readBatch = ParallelRead(value: batch)
            let readPrints = ParallelRead(value: prints)
            rendered.withUnsafeMutableBufferPointer { buf in
                let out = ParallelOutput(storage: buf)
                DispatchQueue.concurrentPerform(iterations: batch.count) { k in
                    guard !Task.isCancelled else { return }
                    let link = readBatch.value[k]
                    guard let points = RenderedLink.points(link),
                          let e = readPrints.value[link.earlier],
                          let l = readPrints.value[link.later] else { return }
                    out.write(RenderedLink(link: link,
                                           earlier: Response(samples: points.earlier, weights: points.weights, print: e,
                                                             baseStops: points.earlierBases),
                                           later: Response(samples: points.later, weights: points.weights, print: l,
                                                           baseStops: points.laterBases)), at: k)
                }
            }
            if Task.isCancelled { return [] }
            for item in rendered {
                if let item { output.append(item) }
            }
            for link in batch {
                remaining[link.earlier] &-= 1
                if remaining[link.earlier] == 0 { prints[link.earlier] = nil }
                remaining[link.later] &-= 1
                if remaining[link.later] == 0 { prints[link.later] = nil }
            }
        }
        return output
    }
}

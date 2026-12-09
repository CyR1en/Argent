import ArgentCore
import Foundation

extension SequenceAims {
    /// Each candidate changes the tone reference as well as print exposure.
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
            let negTable: [SIMD3<Float>]? = (toneActive && resolved.monochrome == nil)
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

    /// A link's matched points in one of its frames, printed through the stock at each level from
    /// `-AutoPrint.bound` to `AutoPrint.darkenLimit` in sixteenths of a stop, and linear between
    /// them: their weighted mean L* and the weighted share of them the print clips.
    ///
    /// PrintPatchResponse uses the per-level tone table, filtration, rating, negative
    /// and paper. Each patch is printed before averaging its L* and clipping indicator.
    struct Response: Sendable, Equatable {
        static let step: Float = 1.0 / 16
        static let levels: [Float] = {
            let count = Int(((AutoPrint.darkenLimit + AutoPrint.bound) / step).rounded()) + 1
            return (0..<count).map { -AutoPrint.bound + Float($0) * step }
        }()

        /// Per level of `levels`.
        var lightness: [Float]
        var clipped: [Float]

        /// `samples` weighted by `weights`, paired by index, each finite and its weight finite and
        /// above zero (`RenderedLink.points`).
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

            let (sumL, sumC) = print.batch.evaluate(samples: samples, weights: weights, bases: bases)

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

        /// Row `row` of `table`, rows of `levels.count` values one after another, at `level`.
        @inline(__always)
        static func interpolate(_ table: [Float], row: Int, at level: Float) -> Float {
            let t = (min(max(level, -AutoPrint.bound), AutoPrint.darkenLimit) + AutoPrint.bound) / step
            let index = min(Int(t), levels.count - 2), f = t - Float(index), base = row * levels.count + index
            return table[base] + f * (table[base + 1] - table[base])
        }
    }

    /// A link that counts for candidate B, with its matched points' response in each frame.
    struct RenderedLink: Sendable {
        var link: Link
        var earlier: Response
        var later: Response

        /// The matched points that can be printed: finite in both frames and weighted above zero, in
        /// the link's order; `nil` when none is, or their weights do not add up to a finite amount.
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

    /// L* of display-linear luminance `y`, clamped to 0...1, by the gates' convention
    /// (`GateMeasureTests.lightness`).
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

    /// A frame’s effective stock and full aim determine every patch response. Build and render
    /// in bounded link batches and release each frame’s trace of tone tables once its last edge
    /// is rendered, so peak memory stays bounded on large rolls.
    static func renderedLinks(_ input: Input, links: [Link], aims: [URL: PrintAim], maximumMove: Float? = nil) -> [RenderedLink] {
        guard !links.isEmpty else { return [] }
        var remaining: [Int: Int] = [:]
        for link in links {
            remaining[link.earlier, default: 0] += 1
            remaining[link.later, default: 0] += 1
        }
        let batchSize = 64
        let grid = Response.levels
        let entries = PrintPatchBatch.toneTableEntries
        var prints: [Int: FramePrint] = [:]
        var failedPrints = Set<Int>()
        var output: [RenderedLink] = []
        output.reserveCapacity(links.count)

        for batchStart in stride(from: 0, to: links.count, by: batchSize) {
            if Task.isCancelled { return [] }
            let batchEnd = min(links.count, batchStart + batchSize)
            let batch = Array(links[batchStart..<batchEnd])

            var missingSet = Set<Int>()
            for link in batch {
                if prints[link.earlier] == nil && !failedPrints.contains(link.earlier) { missingSet.insert(link.earlier) }
                if prints[link.later] == nil && !failedPrints.contains(link.later) { missingSet.insert(link.later) }
            }
            let missing = missingSet.sorted()
            if !missing.isEmpty {
                struct FrameSetup: Sendable {
                    let frameIndex: Int
                    let stock: Stock
                    let resolved: Stock
                    let controls: RollControls
                    let aim: PrintAim
                    let baseSettings: DevelopSettings
                    let negTable: [SIMD3<Float>]?
                    let first: Int
                    let count: Int
                    let workOffset: Int
                }
                var setups: [FrameSetup] = []
                setups.reserveCapacity(missing.count)
                var totalWork = 0
                for index in missing {
                    let url = input.frames[index].url
                    guard let aim = aims[url] else {
                        failedPrints.insert(index)
                        continue
                    }
                    let reachable = maximumMove.map { max(-AutoPrint.bound, aim.level - $0)...min(AutoPrint.darkenLimit, aim.level + $0) }
                    let first = reachable.flatMap { range in grid.lastIndex { $0 <= range.lowerBound } } ?? 0
                    let last = reachable.flatMap { range in grid.firstIndex { $0 >= range.upperBound } } ?? (grid.count - 1)
                    let count = max(0, last - first + 1)
                    guard count > 0 else {
                        failedPrints.insert(index)
                        continue
                    }
                    let stock = input.frameStocks[url] ?? input.stock
                    let controls = input.controls(for: url)
                    let firstAim = PrintAim(level: grid[first], cast: aim.cast, burn: aim.burn, dodge: aim.dodge, indoorBalance: aim.indoorBalance)
                    let baseSettings = controls.settings(for: stock, aim: firstAim)
                    let resolved = (try? stock.resolved(processID: baseSettings.processID, printMediumID: baseSettings.printMediumID)) ?? stock
                    let negTable: [SIMD3<Float>]? = (baseSettings.tone.isActive && resolved.monochrome == nil)
                        ? PrintTone.negativeTable(resolvedStock: resolved, settings: baseSettings) : nil
                    setups.append(FrameSetup(frameIndex: index, stock: stock, resolved: resolved, controls: controls, aim: aim,
                                             baseSettings: baseSettings, negTable: negTable, first: first,
                                             count: count, workOffset: totalWork))
                    totalWork += count
                }
                if Task.isCancelled { return [] }
                if !setups.isEmpty {
                    var workMap = [(setupIndex: Int, levelOffset: Int)]()
                    workMap.reserveCapacity(totalWork)
                    for (si, s) in setups.enumerated() {
                        for lo in 0..<s.count { workMap.append((si, lo)) }
                    }
                    var workOffsets = [SIMD3<Float>](repeating: .zero, count: totalWork)
                    var workTones = [[SIMD4<Float>]?](repeating: nil, count: totalWork)
                    var workFailed = [Bool](repeating: false, count: totalWork)
                    let readSetups = ParallelRead(value: setups)
                    let readMap = ParallelRead(value: workMap)
                    workOffsets.withUnsafeMutableBufferPointer { offBuf in
                        workTones.withUnsafeMutableBufferPointer { toneBuf in
                            workFailed.withUnsafeMutableBufferPointer { failBuf in
                                let outOff = ParallelOutput(storage: offBuf)
                                let outTone = ParallelOutput(storage: toneBuf)
                                let outFail = ParallelOutput(storage: failBuf)
                                DispatchQueue.concurrentPerform(iterations: totalWork) { w in
                                    guard !Task.isCancelled else { return }
                                    let job = readMap.value[w]
                                    let s = readSetups.value[job.setupIndex]
                                    let settings: DevelopSettings
                                    if job.levelOffset == 0 {
                                        settings = s.baseSettings
                                    } else {
                                        let aim = PrintAim(level: grid[s.first + job.levelOffset], cast: s.aim.cast,
                                                           burn: s.aim.burn, dodge: s.aim.dodge, indoorBalance: s.aim.indoorBalance)
                                        settings = s.controls.settings(for: s.stock, aim: aim)
                                    }
                                    outOff.write(settings.printOffset(for: s.resolved), at: w)
                                    if s.baseSettings.tone.isActive {
                                        if let table = try? settings.tone.table(resolvedStock: s.resolved, settings: settings,
                                                                                precomputedNegatives: s.negTable) {
                                            outTone.write(table, at: w)
                                        } else {
                                            outFail.write(true, at: w)
                                        }
                                    }
                                }
                            }
                        }
                    }
                    if Task.isCancelled { return [] }
                    for s in setups {
                        let start = s.workOffset
                        let end = start + s.count
                        var failed = false
                        for w in start..<end where workFailed[w] { failed = true; break }
                        if failed {
                            failedPrints.insert(s.frameIndex)
                            continue
                        }
                        let offs = Array(workOffsets[start..<end])
                        var flatTones: [SIMD4<Float>] = []
                        if s.baseSettings.tone.isActive {
                            flatTones.reserveCapacity(s.count * entries)
                            for w in start..<end {
                                if let t = workTones[w] { flatTones.append(contentsOf: t) }
                            }
                        }
                        prints[s.frameIndex] = FramePrint(resolved: s.resolved, baseSettings: s.baseSettings,
                                                          burn: s.aim.burn, first: s.first, offsets: offs,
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
            for item in rendered.compactMap({ $0 }) { output.append(item) }
            for link in batch {
                for i in [link.earlier, link.later] {
                    remaining[i, default: 1] -= 1
                    if remaining[i] == 0 { prints[i] = nil }
                }
            }
        }
        return output
    }
}

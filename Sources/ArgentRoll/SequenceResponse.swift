import ArgentCore
import Foundation

extension SequenceAims {
    /// Each candidate changes the tone reference as well as print exposure.
    struct FramePrint {
        let patches: [PrintPatchResponse]
        let first: Int
        init(stock: Stock, controls: RollControls, cast: SIMD3<Float>, burn: Float = 0,
             dodge: Float = 0, indoorBalance: Float = 0, reachable: ClosedRange<Float>? = nil) {
            let grid = Response.levels
            first = reachable.flatMap { range in grid.lastIndex { $0 <= range.lowerBound } } ?? 0
            let last = reachable.flatMap { range in grid.firstIndex { $0 >= range.upperBound } } ?? (grid.count - 1)
            patches = (try? grid[first...last].map { level in
                let aim = PrintAim(level: level, cast: cast, burn: burn, dodge: dodge, indoorBalance: indoorBalance)
                return try PrintPatchResponse(stock: stock, settings: controls.settings(for: stock, aim: aim))
            }) ?? []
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
            let bases = baseStops.count == samples.count ? baseStops : samples.map { log2(max(0.18 * exp2(ExposureAnalyzer.floorStops), ($0 * Rec2020.luma).sum()) / 0.18) }
            let total = weights.reduce(0, +)
            lightness = []
            clipped = []
            for patch in print.patches {
                var sum: Float = 0, lost: Float = 0
                for i in samples.indices {
                    let sample = patch.sample(samples[i], baseStops: bases[i])
                    sum += weights[i] * SequenceAims.lightness((sample.rgb * Rec2020.luma).sum())
                    if sample.clamped { lost += weights[i] }
                }
                lightness.append(sum / total)
                clipped.append(lost / total)
            }
            // The optimizer never visits levels outside the reachable interval.
            // Keep the common row layout for interpolation at fractional bounds.
            if let low = lightness.first, let high = lightness.last, let lowClip = clipped.first, let highClip = clipped.last {
                let suffix = Self.levels.count - lightness.count - print.first
                lightness = Array(repeating: low, count: print.first) + lightness + Array(repeating: high, count: suffix)
                clipped = Array(repeating: lowClip, count: print.first) + clipped + Array(repeating: highClip, count: suffix)
            }
        }

        func lightness(at level: Float) -> Float { Self.interpolate(lightness, row: 0, at: level) }
        func clipped(at level: Float) -> Float { Self.interpolate(clipped, row: 0, at: level) }

        /// Row `row` of `table`, rows of `levels.count` values one after another, at `level`.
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
            func finite(_ v: SIMD3<Float>) -> Bool { v.x.isFinite && v.y.isFinite && v.z.isFinite }
            var earlier: [SIMD3<Float>] = [], later: [SIMD3<Float>] = [], weights: [Float] = []
            var earlierBases: [Float] = [], laterBases: [Float] = []
            func base(_ values: [Float], at k: Int, rgb: SIMD3<Float>) -> Float {
                if k < values.count, values[k].isFinite { return values[k] }
                return log2(max(exp2(ExposureAnalyzer.floorStops), (rgb * Rec2020.luma).sum() / 0.18))
            }
            for (k, weight) in link.weights.enumerated()
            where weight > 0 && weight.isFinite && k < link.earlierSamples.count && k < link.laterSamples.count
                && finite(link.earlierSamples[k]) && finite(link.laterSamples[k]) {
                earlier.append(link.earlierSamples[k])
                later.append(link.laterSamples[k])
                weights.append(weight)
                earlierBases.append(base(link.earlierBaseStops, at: k, rgb: link.earlierSamples[k]))
                laterBases.append(base(link.laterBaseStops, at: k, rgb: link.laterSamples[k]))
            }
            let total = weights.reduce(0, +)
            return total > 0 && total.isFinite ? (earlier, later, weights, earlierBases, laterBases) : nil
        }
    }

    /// L* of display-linear luminance `y`, clamped to 0...1, by the gates' convention
    /// (`GateMeasureTests.lightness`).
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
        let readInput = ParallelRead(value: input)
        let readAims = ParallelRead(value: aims)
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
                var built = [FramePrint?](repeating: nil, count: missing.count)
                let readMissing = ParallelRead(value: missing)
                built.withUnsafeMutableBufferPointer { buf in
                    let out = ParallelOutput(storage: buf)
                    DispatchQueue.concurrentPerform(iterations: missing.count) { k in
                        guard !Task.isCancelled else { return }
                        let index = readMissing.value[k]
                        let inp = readInput.value
                        let url = inp.frames[index].url
                        guard let aim = readAims.value[url] else { return }
                        let reachable = maximumMove.map { max(-AutoPrint.bound, aim.level - $0)...min(AutoPrint.darkenLimit, aim.level + $0) }
                        let made = FramePrint(stock: inp.frameStocks[url] ?? inp.stock, controls: inp.controls(for: url),
                                              cast: aim.cast, burn: aim.burn, dodge: aim.dodge, indoorBalance: aim.indoorBalance, reachable: reachable)
                        guard !made.patches.isEmpty else { return }
                        out.write(made, at: k)
                    }
                }
                if Task.isCancelled { return [] }
                for (k, index) in missing.enumerated() {
                    if let p = built[k] { prints[index] = p } else { failedPrints.insert(index) }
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

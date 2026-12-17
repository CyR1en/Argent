import Accelerate
import ArgentCore
import Foundation
import simd

public enum SequenceAims {
    public struct Input: Sendable {
        public var frames: [Frame]
        public var analyses: [URL: ExposureAnalysis]
        public var descriptors: [URL: SequenceDescriptor]
        public var stock: Stock
        public var controls: RollControls
        public var frameControls: [URL: FrameControls]
        public var frameStocks: [URL: Stock]
        public var confirmedBracketMembers: Set<URL>

        public init(frames: [Frame], analyses: [URL: ExposureAnalysis], descriptors: [URL: SequenceDescriptor],
                    stock: Stock, controls: RollControls, frameControls: [URL: FrameControls] = [:],
                    frameStocks: [URL: Stock] = [:], confirmedBracketMembers: Set<URL> = []) {
            self.frames = frames
            self.analyses = analyses
            self.descriptors = descriptors
            self.stock = stock
            self.controls = controls
            self.frameControls = frameControls
            self.frameStocks = frameStocks
            self.confirmedBracketMembers = confirmedBracketMembers
        }

        public func controls(for url: URL) -> RollControls {
            frameControls[url].map { $0.applied(to: controls) } ?? controls
        }
    }

    public enum Method: String, Sendable, Codable, CaseIterable {
        case control
        case detail
        case hybrid
        case smoothing
        case render
        case sequenceConsistent

        var readsFrameStocks: Bool { usesDetailPrior || self == .sequenceConsistent || self == .render }

        package var usesDetailPrior: Bool { self == .detail || self == .hybrid }
    }

    public struct Link: Sendable, Equatable {
        public var earlier: Int
        public var later: Int
        public var shift: Float
        public var lightChange: Float?
        public var confidence: Float
        public var overlap: Float
        public var correlation: Float
        public var earlierSamples: [SIMD3<Float>]
        public var laterSamples: [SIMD3<Float>]
        public var weights: [Float]
        var regions: [Int] = []
        var castChange: SIMD2<Float> = .zero
        var earlierBaseStops: [Float] = []
        var laterBaseStops: [Float] = []

        public init(earlier: Int, later: Int, shift: Float, lightChange: Float?, confidence: Float, overlap: Float,
                    correlation: Float, earlierSamples: [SIMD3<Float>], laterSamples: [SIMD3<Float>], weights: [Float]) {
            self.earlier = earlier
            self.later = later
            self.shift = shift
            self.lightChange = lightChange
            self.confidence = confidence
            self.overlap = overlap
            self.correlation = correlation
            self.earlierSamples = earlierSamples
            self.laterSamples = laterSamples
            self.weights = weights
        }
    }

    public struct Parameters: Sendable, Equatable, Codable {
        public var neighbours = 3
        public var maximumGap: Double = 600
        public var minimumOverlap: Float = 0.4
        public var minimumCorrelation: Float = 0.5
        public var minimumDetail: Float = 0.03
        public var lightTolerance: Float = 0.5
        public var maximumSamples = 256
        public var minimumConfidence: Float = 0.5
        public var matchWeight: Float = 4
        public var lightnessScale: Float = 20
        public var maximumMove: Float = 0.75
        public var clipWeight: Float = 1
        public var faceReliability = false

        public init() {}

        public init(from decoder: Decoder) throws {
            self.init()
            let c = try decoder.container(keyedBy: CodingKeys.self)
            neighbours = try c.decodeIfPresent(Int.self, forKey: .neighbours) ?? neighbours
            maximumGap = try c.decodeIfPresent(Double.self, forKey: .maximumGap) ?? maximumGap
            minimumOverlap = try c.decodeIfPresent(Float.self, forKey: .minimumOverlap) ?? minimumOverlap
            minimumCorrelation = try c.decodeIfPresent(Float.self, forKey: .minimumCorrelation) ?? minimumCorrelation
            minimumDetail = try c.decodeIfPresent(Float.self, forKey: .minimumDetail) ?? minimumDetail
            lightTolerance = try c.decodeIfPresent(Float.self, forKey: .lightTolerance) ?? lightTolerance
            maximumSamples = try c.decodeIfPresent(Int.self, forKey: .maximumSamples) ?? maximumSamples
            minimumConfidence = try c.decodeIfPresent(Float.self, forKey: .minimumConfidence) ?? minimumConfidence
            matchWeight = try c.decodeIfPresent(Float.self, forKey: .matchWeight) ?? matchWeight
            lightnessScale = try c.decodeIfPresent(Float.self, forKey: .lightnessScale) ?? lightnessScale
            maximumMove = try c.decodeIfPresent(Float.self, forKey: .maximumMove) ?? maximumMove
            clipWeight = try c.decodeIfPresent(Float.self, forKey: .clipWeight) ?? clipWeight
            faceReliability = try c.decodeIfPresent(Bool.self, forKey: .faceReliability) ?? faceReliability
        }

        init(neighbours: Int, maximumGap: Double, minimumOverlap: Float, minimumCorrelation: Float, minimumDetail: Float,
             lightTolerance: Float, maximumSamples: Int, minimumConfidence: Float, matchWeight: Float, lightnessScale: Float,
             maximumMove: Float, clipWeight: Float, faceReliability: Bool) {
            self.neighbours = neighbours
            self.maximumGap = maximumGap
            self.minimumOverlap = minimumOverlap
            self.minimumCorrelation = minimumCorrelation
            self.minimumDetail = minimumDetail
            self.lightTolerance = lightTolerance
            self.maximumSamples = maximumSamples
            self.minimumConfidence = minimumConfidence
            self.matchWeight = matchWeight
            self.lightnessScale = lightnessScale
            self.maximumMove = maximumMove
            self.clipWeight = clipWeight
            self.faceReliability = faceReliability
        }

        public static let frozenSmoothing = Parameters(
            neighbours: 3, maximumGap: 600, minimumOverlap: 0.4, minimumCorrelation: 0.5, minimumDetail: 0.03,
            lightTolerance: 0.5, maximumSamples: 256, minimumConfidence: 0.5, matchWeight: 4, lightnessScale: 20,
            maximumMove: 0.75, clipWeight: 1, faceReliability: false)
        public static let frozenRender = Parameters(
            neighbours: 6, maximumGap: 600, minimumOverlap: 0.4, minimumCorrelation: 0.5, minimumDetail: 0.03,
            lightTolerance: 0.5, maximumSamples: 256, minimumConfidence: 0.3, matchWeight: 16, lightnessScale: 10,
            maximumMove: 0.75, clipWeight: 0, faceReliability: false)
    }

    public struct Result: Sendable {
        public var aims: [URL: PrintAim]
        public var initial: [URL: Float]
        public var links: [Link]
        public var residual: [URL: Float]

        public init(aims: [URL: PrintAim], initial: [URL: Float], links: [Link] = [], residual: [URL: Float] = [:]) {
            self.aims = aims
            self.initial = initial
            self.links = links
            self.residual = residual
        }
    }

    public static func resolve(_ input: Input, method: Method, parameters: Parameters = Parameters()) -> Result {
        let links: [Link]
        if method == .sequenceConsistent || method == .hybrid {
            links = SequenceEvidence.consistentLinks(input, parameters: parameters)
        } else if method == .control || method == .detail {
            links = []
        } else {
            links = SequenceEvidence.links(input, parameters: parameters)
        }
        return resolve(input, links: links, method: method, parameters: parameters)
    }

    package static func resolve(_ input: Input, links: [Link], method: Method, parameters: Parameters) -> Result {
        if method == .sequenceConsistent { return consistent(input, links: links, parameters: parameters) }
        if method == .hybrid { return hybrid(input, links: links, parameters: parameters) }
        var smoothed = RollSmoothing.aims(input.frames, analyses: input.analyses)
        if method == .detail {
            protectAll(in: input, aims: &smoothed)
        }
        if method == .control || method == .detail {
            return Result(aims: smoothed, initial: input.analyses.mapValues { AutoPrint.levelStops($0) })
        }
        let own = input.frames.map { frame in input.analyses[frame.url].map { ownLevel($0, parameters: parameters) } }
        let usable = usableLinks(links, own: own, parameters: parameters)
        var levels = own, residual = [Float?](repeating: nil, count: own.count), counted = usable
        if method == .smoothing {
            levels = smoothedLevels(own, links: usable)
        } else {
            let rendered = renderedLinks(input, links: usable, aims: smoothed)
            (levels, residual) = renderedLevels(own, links: rendered, parameters: parameters)
            counted = rendered.map(\.link)
        }
        var result = Result(aims: [:], initial: input.analyses.mapValues { ownLevel($0, parameters: parameters) }, links: counted)
        for (index, frame) in input.frames.enumerated() {
            guard let level = levels[index], let cast = smoothed[frame.url]?.cast else { continue }
            let tone = method == .render ? (burn: smoothed[frame.url]!.burn, dodge: smoothed[frame.url]!.dodge)
                : input.analyses[frame.url].map(FittedTone.strengths) ?? (burn: 0, dodge: 0)
            result.aims[frame.url] = PrintAim(level: level, cast: cast, burn: tone.burn, dodge: tone.dodge,
                                              indoorBalance: smoothed[frame.url]?.indoorBalance ?? 0)
            result.residual[frame.url] = residual[index]
        }
        return result
    }
}

extension SequenceAims {
    static func faceContribution(_ analysis: ExposureAnalysis) -> Float {
        let m = analysis.meanStops
        guard m.isFinite else { return 0 }
        func smooth(_ a: Float, _ b: Float, _ x: Float) -> Float {
            let t = min(max((x - a) / (b - a), 0), 1)
            return t * t * (3 - 2 * t)
        }
        var complement: Float = 1, weight: Float = 0, offset: Float = 0
        for face in analysis.faces {
            guard face.area > 0, face.area.isFinite, face.levelStops.isFinite,
                  let c = face.confidence, c.isFinite, let clipped = face.clipped, clipped.isFinite,
                  let skin = face.skinArea, skin.isFinite, face.box.count == 4,
                  face.box.allSatisfy(\.isFinite) else { continue }
            let z = smooth(0.002, 0.0075, face.area)
            guard z > 0 else { continue }
            let x = face.box[0] + face.box[2] / 2 - 0.5, y = face.box[1] + face.box[3] / 2 - 0.5
            let d = (2 * (x * x + y * y)).squareRoot()
            let u = skin / face.area * (1 - clipped)
            let w = z * smooth(0.55, 0.88, c) * (1 - 0.35 * smooth(0.45, 0.90, d))
                * smooth(0.50, 0.75, u) * (1 - (1 - z) * smooth(0.9, 1.8, m - face.levelStops))
            weight += w
            offset += w * (face.levelStops - m)
            complement *= 1 - w
        }
        guard weight > 0 else { return 0 }
        return (1 - complement) * (-0.089 + 0.362 * min(max(offset / weight, -2), 2) + 0.148 * m)
    }

    static func linkedPrior(_ a: ExposureAnalysis) -> Float {
        let f = FittedPlacement.Features(a), c = FittedPlacement.coefficients
        let p = c[0] + c[1] * f.level + c[2] * f.reach + faceContribution(a)
        return p.isFinite ? min(AutoPrint.darkenLimit, max(-AutoPrint.bound, p)) : AutoPrint.levelStops(a)
    }

    static func sharedColor(_ input: Input, links: [Link], own: [URL: PrintAim]) -> [URL: PrintAim] {
        typealias Vote = (cast: SIMD2<Float>, indoor: Float, weight: Float)
        let frameCount = input.frames.count
        var frameAims = [PrintAim?](repeating: nil, count: frameCount)
        var frameAnalyses = [ExposureAnalysis?](repeating: nil, count: frameCount)
        var frameAxes = [SIMD2<Float>](repeating: .zero, count: frameCount)
        var frameHasSkin = [Bool](repeating: false, count: frameCount)
        var frameEVs = [Float?](repeating: nil, count: frameCount)
        for i in 0..<frameCount {
            let f = input.frames[i]
            let url = f.url
            frameAims[i] = own[url]
            frameAnalyses[i] = input.analyses[url]
            if let p = frameAims[i] {
                let ax = AutoBalance.axes(p.cast)
                frameAxes[i] = SIMD2(ax.redBlue, ax.greenMagenta)
            }
            if let a = frameAnalyses[i] {
                frameHasSkin[i] = a.faces.contains { $0.skin != nil && ($0.skinArea ?? 0) > 0 }
            }
            frameEVs[i] = f.info.sceneEV100.map(Float.init)
        }

        let linkCount = links.count
        var rawVotes = [Vote?](repeating: nil, count: linkCount)

        @Sendable
        func evaluateLink(_ linkIdx: Int,
                          links: [Link],
                          frameAims: [PrintAim?],
                          frameAnalyses: [ExposureAnalysis?],
                          frameAxes: [SIMD2<Float>],
                          frameHasSkin: [Bool],
                          frameEVs: [Float?]) -> Vote? {
            let link = links[linkIdx]
            let ei = link.earlier, li = link.later
            guard frameAims[ei] != nil, frameAims[li] != nil,
                  let aa = frameAnalyses[ei], let ab = frameAnalyses[li],
                  link.regions.count == link.weights.count else { return nil }
            let ca = frameAxes[ei], cb = frameAxes[li]
            let center = (ca + cb) * 0.5
            let weights = link.weights, earlierSamples = link.earlierSamples, laterSamples = link.laterSamples, regions = link.regions
            let count = min(weights.count, min(earlierSamples.count, laterSamples.count))
            guard count >= 4 else { return nil }

            let result: Vote? = withUnsafeTemporaryAllocation(of: Float.self, capacity: count &* 12 &+ count &* 4 &+ 64) { fBuf in
                withUnsafeTemporaryAllocation(of: Int32.self, capacity: count &+ 32) { iBuf in
                    let logIn = fBuf.baseAddress!
                    let logOut = logIn + count &* 6
                    let keepX = logOut + count &* 6
                    let keepY = keepX + count
                    let grpX = keepY + count
                    let grpY = grpX + count
                    let anchorX = grpY + count
                    let anchorY = anchorX + 16
                    let castXBuf = anchorY + 16
                    let castYBuf = castXBuf + 16

                    let keepReg = iBuf.baseAddress!
                    let tileCounts = keepReg + count
                    let tileCursor = tileCounts + 16
                    for r in 0..<16 { tileCounts[r] = 0 }

                    var validCount = 0
                    weights.withUnsafeBufferPointer { wBuf in
                        earlierSamples.withUnsafeBufferPointer { eBuf in
                            laterSamples.withUnsafeBufferPointer { lBuf in
                                regions.withUnsafeBufferPointer { rBuf in
                                    let wP = wBuf.baseAddress!, eP = eBuf.baseAddress!, lP = lBuf.baseAddress!, rP = rBuf.baseAddress!
                                    for k in 0..<count {
                                        let w = wP[k]
                                        guard w > 0 && w.isFinite else { continue }
                                        let es = eP[k], ls = lP[k]
                                        guard es.min() > 0 && es.max().isFinite && ls.min() > 0 && ls.max().isFinite else { continue }
                                        let base = validCount &* 6
                                        logIn[base] = es.x
                                        logIn[base &+ 1] = es.y
                                        logIn[base &+ 2] = es.z
                                        logIn[base &+ 3] = ls.x
                                        logIn[base &+ 4] = ls.y
                                        logIn[base &+ 5] = ls.z
                                        keepReg[validCount] = Int32(rP[k])
                                        validCount &+= 1
                                    }
                                }
                            }
                        }
                    }
                    guard validCount >= 4 else { return nil }
                    var nLogs = Int32(validCount &* 6)
                    vvlog2f(logOut, logIn, &nLogs)

                    var tileMask: UInt16 = 0
                    var quadMask: UInt8 = 0
                    var kept = 0
                    let cx = center.x, cy = center.y
                    for k in 0..<validCount {
                        let base = k &* 6
                        let er = logOut[base], eg = logOut[base &+ 1], eb = logOut[base &+ 2]
                        let lr = logOut[base &+ 3], lg = logOut[base &+ 4], lb = logOut[base &+ 5]
                        let xx = er - eb, xy = eg - (er + eb) * 0.5
                        let yx = lr - lb, yy = lg - (lr + lb) * 0.5
                        let sx = (xx + yx) * 0.5
                        let sy = (xy + yy) * 0.5
                        if abs(sx - cx) <= 0.45 && abs(sy - cy) <= 0.30 {
                            let r = Int(keepReg[k])
                            if r >= 0 && r < 16 {
                                keepX[kept] = sx
                                keepY[kept] = sy
                                keepReg[kept] = Int32(r)
                                kept &+= 1
                                tileCounts[r] &+= 1
                                tileMask |= UInt16(1) &<< UInt16(r)
                                quadMask |= UInt8(1) &<< UInt8((r >> 3) &* 2 &+ ((r & 3) >> 1))
                            }
                        }
                    }
                    let tileCount = tileMask.nonzeroBitCount
                    guard tileCount >= 4, quadMask.nonzeroBitCount >= 3 else { return nil }

                    var off: Int32 = 0
                    for r in 0..<16 {
                        tileCursor[r] = off
                        off &+= tileCounts[r]
                    }
                    for k in 0..<kept {
                        let r = Int(keepReg[k])
                        let pos = Int(tileCursor[r])
                        grpX[pos] = keepX[k]
                        grpY[pos] = keepY[k]
                        tileCursor[r] = Int32(pos &+ 1)
                    }

                    var aIdx = 0
                    var start = 0
                    for r in 0..<16 {
                        let cnt = Int(tileCounts[r])
                        if cnt > 0 {
                            let mx = SequenceEvidence.median(of: UnsafeMutableBufferPointer(start: grpX + start, count: cnt))
                            let my = SequenceEvidence.median(of: UnsafeMutableBufferPointer(start: grpY + start, count: cnt))
                            anchorX[aIdx] = mx
                            anchorY[aIdx] = my
                            castXBuf[aIdx] = mx
                            castYBuf[aIdx] = my
                            aIdx &+= 1
                            start &+= cnt
                        }
                    }
                    let castX = SequenceEvidence.median(of: UnsafeMutableBufferPointer(start: castXBuf, count: tileCount))
                    let castY = SequenceEvidence.median(of: UnsafeMutableBufferPointer(start: castYBuf, count: tileCount))
                    for k in 0..<tileCount {
                        if abs(anchorX[k] - castX) > 0.12 || abs(anchorY[k] - castY) > 0.10 {
                            return nil
                        }
                    }
                    if frameHasSkin[ei] && (abs(castX - ca.x) > 0.12 || abs(castY - ca.y) > 0.10) { return nil }
                    if frameHasSkin[li] && (abs(castX - cb.x) > 0.12 || abs(castY - cb.y) > 0.10) { return nil }

                    let neutral = AutoBalance.cast(redBlue: castX, greenMagenta: castY)
                    let neutralArr = [neutral.x, neutral.y, neutral.z]
                    var anchoredA = aa
                    anchoredA.grayEstimate = neutralArr
                    let indoorA = AutoBalance.indoorWeight(anchoredA, sceneEV100: frameEVs[ei])
                    var anchoredB = ab
                    anchoredB.grayEstimate = neutralArr
                    let indoorB = AutoBalance.indoorWeight(anchoredB, sceneEV100: frameEVs[li])
                    let sharedIndoor = (indoorA + indoorB) * 0.5
                    return (SIMD2(castX, castY), sharedIndoor, Float(tileCount) * link.confidence)
                }
            }
            return result
        }

        if linkCount >= 8 {
            let linksBox = DetailBox(links)
            let aimsBox = DetailBox(frameAims)
            let anBox = DetailBox(frameAnalyses)
            let axBox = DetailBox(frameAxes)
            let skinBox = DetailBox(frameHasSkin)
            let evBox = DetailBox(frameEVs)
            rawVotes.withUnsafeMutableBufferPointer { vBuf in
                let out = DetailBox(vBuf)
                DispatchQueue.concurrentPerform(iterations: linkCount) { idx in
                    out.value[idx] = evaluateLink(idx, links: linksBox.value, frameAims: aimsBox.value,
                                                  frameAnalyses: anBox.value, frameAxes: axBox.value,
                                                  frameHasSkin: skinBox.value, frameEVs: evBox.value)
                }
            }
        } else {
            for idx in 0..<linkCount {
                rawVotes[idx] = evaluateLink(idx, links: links, frameAims: frameAims,
                                             frameAnalyses: frameAnalyses, frameAxes: frameAxes,
                                             frameHasSkin: frameHasSkin, frameEVs: frameEVs)
            }
        }

        var accepted: [(edge: Link, vote: Vote)] = []
        accepted.reserveCapacity(linkCount)
        var incident: [Int: [SIMD2<Float>]] = [:]
        for idx in 0..<linkCount {
            if let vote = rawVotes[idx] {
                let link = links[idx]
                accepted.append((link, vote))
                incident[link.earlier, default: []].append(vote.cast)
                incident[link.later, default: []].append(vote.cast)
            }
        }
        let divided = Set(incident.compactMap { i, casts -> Int? in
            let rb = casts.map(\.x), gm = casts.map(\.y)
            return rb.max()! - rb.min()! > 0.12 || gm.max()! - gm.min()! > 0.10 ? i : nil
        })
        let uniform = accepted.filter { !divided.contains($0.edge.earlier) && !divided.contains($0.edge.later) }
        var aims = own
        var samplesByFrame: [Int: [Vote]] = [:]
        for (edge,vote) in uniform { samplesByFrame[edge.earlier, default: []].append(vote) }

        struct StockKey: Hashable {
            let stockID: String
            let processID: String?
            let printMediumID: String?
        }
        struct NegKey: Hashable {
            let stock: StockKey
            let exposureBits: UInt32
            let illuminantID: String?
            let toneVersion: String
        }
        var resolvedCache: [StockKey: Stock] = [:]
        var negativeCache: [NegKey: PrintTone.NegativeTable] = [:]
        func resolvedStock(for stock: Stock, settings: DevelopSettings) -> (Stock, StockKey) {
            let key = StockKey(stockID: stock.id, processID: settings.processID, printMediumID: settings.printMediumID)
            if let cached = resolvedCache[key] { return (cached, key) }
            let resolved = (try? stock.resolved(processID: settings.processID, printMediumID: settings.printMediumID)) ?? stock
            resolvedCache[key] = resolved
            return (resolved, key)
        }
        func negativeTable(for resolved: Stock, key: StockKey, settings: DevelopSettings) -> PrintTone.NegativeTable? {
            guard settings.tone.isActive, resolved.monochrome == nil else { return nil }
            let nKey = NegKey(stock: key, exposureBits: settings.exposureStops(boxSpeed: resolved.boxSpeed).bitPattern,
                              illuminantID: settings.captureIlluminantID, toneVersion: settings.tone.version)
            if let cached = negativeCache[nKey] { return cached }
            let table = PrintTone.negativeTable(resolvedStock: resolved, settings: settings)
            negativeCache[nKey] = table
            return table
        }

        struct GroupPlan {
            let group: [Int]
            let cast: SIMD3<Float>
            let indoor: Float
            let checkStart: Int
            let checkEnd: Int
            var valid: Bool
        }
        struct SkinCheck: Sendable {
            let skin: [SIMD3<Float>]
            let bases: [Float]
            let unchanged: Bool
            let resolvedBase: Stock
            let baseSettings: DevelopSettings
            let baseNeg: PrintTone.NegativeTable?
            let resolvedCand: Stock?
            let candSettings: DevelopSettings?
            let candNeg: PrintTone.NegativeTable?
        }

        var groupPlans: [GroupPlan] = []
        var skinChecks: [SkinCheck] = []
        for group in groups(uniform.map(\.edge), count: input.frames.count) {
            let samples = group.flatMap { samplesByFrame[$0] ?? [] }, weights = samples.map(\.weight)
            let rb = SequenceEvidence.weightedMedian(samples.map { $0.cast.x }, weights)
            let gm = SequenceEvidence.weightedMedian(samples.map { $0.cast.y }, weights)
            guard samples.allSatisfy({ abs($0.cast.x-rb) <= 0.12 && abs($0.cast.y-gm) <= 0.10 }) else { continue }
            var low = SIMD3<Float>(repeating: .infinity), high = -low
            var measuredLow = SIMD2<Float>(repeating: .infinity), measuredHigh = -measuredLow
            var firstCast: SIMD3<Float>?
            for i in group {
                guard let analysis = frameAnalyses[i], analysis.grayEstimate.count == 3,
                      analysis.grayEstimate.allSatisfy(\.isFinite), let aim = frameAims[i] else { continue }
                let measured = AutoBalance.axes(AutoBalance.cast(analysis))
                let direct = SIMD2(measured.redBlue, measured.greenMagenta)
                measuredLow = simd_min(measuredLow, direct)
                measuredHigh = simd_max(measuredHigh, direct)
                let axes = frameAxes[i]
                let estimate = SIMD3(axes.x, axes.y, aim.indoorBalance)
                low = simd_min(low, estimate)
                high = simd_max(high, estimate)
                if firstCast == nil { firstCast = aim.cast }
            }
            var target = SIMD3(rb, gm, SequenceEvidence.weightedMedian(samples.map(\.indoor), weights))
            if firstCast != nil {
                low.x = min(low.x, measuredHigh.x)
                low.y = min(low.y, measuredHigh.y)
                high.x = max(high.x, measuredLow.x)
                high.y = max(high.y, measuredLow.y)
                target = simd_clamp(target, low, high)
            }
            let cast: SIMD3<Float>
            if let firstCast, low.x == high.x, low.y == high.y {
                cast = firstCast
            } else {
                cast = AutoBalance.cast(redBlue: target.x, greenMagenta: target.y)
            }
            let indoor = target.z
            let checkStart = skinChecks.count
            var groupValid = true
            for i in group {
                let url = input.frames[i].url
                guard let a = frameAnalyses[i], let baseline = frameAims[i] else {
                    groupValid = false
                    break
                }
                let skin = a.faces.compactMap { face -> SIMD3<Float>? in
                    guard let rgb = face.skin, rgb.count == 3, rgb.allSatisfy({ $0.isFinite && $0 > 0 }),
                          (face.skinArea ?? 0) > 0 else { return nil }
                    return SIMD3(rgb[0], rgb[1], rgb[2])
                }
                guard !skin.isEmpty else { continue }
                var candidate = baseline
                candidate.cast = cast
                candidate.indoorBalance = indoor
                let bases = skin.map { log2(simd_dot($0, Rec2020.luma) / 0.18) }
                let stock = input.frameStocks[url] ?? input.stock, controls = input.controls(for: url)
                let unchanged = candidate.cast == baseline.cast && candidate.indoorBalance == baseline.indoorBalance
                let baseSettings = controls.settings(for: stock, aim: baseline)
                let (resolvedBase, baseKey) = resolvedStock(for: stock, settings: baseSettings)
                let baseNeg = negativeTable(for: resolvedBase, key: baseKey, settings: baseSettings)
                if unchanged {
                    skinChecks.append(SkinCheck(skin: skin, bases: bases, unchanged: true,
                                                resolvedBase: resolvedBase, baseSettings: baseSettings, baseNeg: baseNeg,
                                                resolvedCand: nil, candSettings: nil, candNeg: nil))
                } else {
                    let candSettings = controls.settings(for: stock, aim: candidate)
                    let (resolvedCand, candKey) = resolvedStock(for: stock, settings: candSettings)
                    let candNeg = negativeTable(for: resolvedCand, key: candKey, settings: candSettings)
                    skinChecks.append(SkinCheck(skin: skin, bases: bases, unchanged: false,
                                                resolvedBase: resolvedBase, baseSettings: baseSettings, baseNeg: baseNeg,
                                                resolvedCand: resolvedCand, candSettings: candSettings, candNeg: candNeg))
                }
            }
            groupPlans.append(GroupPlan(group: group, cast: cast, indoor: indoor,
                                        checkStart: checkStart, checkEnd: skinChecks.count, valid: groupValid))
        }

        @Sendable
        func runSkinCheck(_ c: SkinCheck) -> Bool {
            guard let before = try? PrintPatchResponse(resolvedStock: c.resolvedBase, settings: c.baseSettings,
                                                       precomputedNegatives: c.baseNeg, neededBaseStops: c.bases)
            else { return false }
            if c.unchanged {
                return zip(c.skin, c.bases).allSatisfy { rgb, base in
                    let x = before.sample(rgb, baseStops: base)
                    return simd_dot(x.rgb, Rec2020.luma) > 0
                }
            }
            guard let resolvedCand = c.resolvedCand, let candSettings = c.candSettings,
                  let after = try? PrintPatchResponse(resolvedStock: resolvedCand, settings: candSettings,
                                                      precomputedNegatives: c.candNeg, neededBaseStops: c.bases)
            else { return false }
            return zip(c.skin, c.bases).allSatisfy { rgb, base in
                let x = before.sample(rgb, baseStops: base), y = after.sample(rgb, baseStops: base)
                let lx = simd_dot(x.rgb, Rec2020.luma), ly = simd_dot(y.rgb, Rec2020.luma)
                guard lx > 0, ly > 0, !y.clamped || x.clamped else { return false }
                return abs(lightness(lx) - lightness(ly)) <= 1 &&
                    simd_distance(SceneColor.chroma(x.rgb, atY: 0.281),
                                  SceneColor.chroma(y.rgb, atY: 0.281)) <= 1
            }
        }

        var checkResults = [Bool](repeating: false, count: skinChecks.count)
        if skinChecks.count > 1 {
            let checksBox = DetailBox(skinChecks)
            checkResults.withUnsafeMutableBufferPointer { rBuf in
                let out = DetailBox(rBuf)
                DispatchQueue.concurrentPerform(iterations: checksBox.value.count) { ci in
                    out.value[ci] = runSkinCheck(checksBox.value[ci])
                }
            }
        } else if skinChecks.count == 1 {
            checkResults[0] = runSkinCheck(skinChecks[0])
        }

        for plan in groupPlans where plan.valid {
            var ok = true
            for ci in plan.checkStart..<plan.checkEnd {
                if !checkResults[ci] { ok = false; break }
            }
            guard ok else { continue }
            for i in plan.group {
                let url = input.frames[i].url
                aims[url]?.cast = plan.cast
                aims[url]?.indoorBalance = plan.indoor
            }
        }
        return aims
    }

    static func consistent(_ input: Input, links: [Link], parameters: Parameters) -> Result {
        let frames = input.frames
        var own: [URL: PrintAim] = [:]
        for frame in frames {
            guard let analysis = input.analyses[frame.url] else { continue }
            own[frame.url] = AutoPrint.aim(analysis, sceneEV100: frame.info.sceneEV100.map(Float.init))
        }
        let original = frames.map { own[$0.url]?.level }
        let ev = frames.map(\.info.sceneEV100), prior = frames.map { input.analyses[$0.url].map(linkedPrior) }
        var links = usableLinks(links, own: original, parameters: parameters)
        let move = min(0.75, max(0, parameters.maximumMove))
        var aims = own, edges: [BalancedEdge] = []
        while !links.isEmpty {
            aims = sharedColor(input, links: links, own: own)
            edges = renderedLinks(input, links: links, aims: aims, maximumMove: move).compactMap {
                BalancedEdge($0, exposure: ev, prior: original, move: move)
            }
            if edges.count == links.count { break }
            links = edges.map { $0.rendered.link }
        }
        if edges.isEmpty { aims = own }
        let levels = balancedLevels(prior: prior, original: original, edges: edges, keys: frames.map(\.url.path), move: move)
        var residuals: [URL: [Float]] = [:]
        for e in edges {
            guard let p = levels[e.i], let q = levels[e.j] else { continue }
            let delta = abs(e.rendered.earlier.lightness(at: p) - e.rendered.later.lightness(at: q))
            residuals[frames[e.i].url, default: []].append(delta)
            residuals[frames[e.j].url, default: []].append(delta)
            aims[frames[e.i].url]?.level = p
            aims[frames[e.j].url]?.level = q
        }
        return Result(aims: aims, initial: own.mapValues(\.level), links: links,
                      residual: residuals.mapValues { $0.reduce(0, +) / Float($0.count) })
    }

    private struct DetailBox<T>: @unchecked Sendable {
        let value: T
        init(_ value: T) { self.value = value }
    }

    static func protectAll(in input: Input, aims: inout [URL: PrintAim], shadowContrasts: [URL: Float] = [:],
                           repeatLinks: [Link] = []) {
        struct StockKey: Hashable {
            let stockID: String
            let processID: String?
            let printMediumID: String?
        }
        struct EvalKey: Hashable {
            let stockIndex: Int
            let ratedStops: Int
            let illuminantID: String?
            let toneVersion: String
            let monochromeFilter: MonochromeFilter
            let paperGrade: PaperGrade
        }
        struct CachedEval {
            let evaluator: FastPatchEvaluator
            let writer: PrintTone.BatchWriter
            let negOffset: Int
        }
        struct Job {
            let index: Int
            let url: URL
            let prior: PrintAim
            let descriptor: SequenceDescriptor
            let analysis: ExposureAnalysis
            let iso: Int?
            let shadowContrast: Float
            let stockIndex: Int
            let evalIndex: Int
            let levelPlan: RollControls.LevelPlan
        }

        var uniqueResolved: [Stock] = []
        var uniqueWhites: [SIMD3<Float>] = []
        var stockCache: [StockKey: Int] = [:]
        var cachedEvals: [CachedEval] = []
        var evalCache: [EvalKey: Int] = [:]
        var negSlab: [SIMD3<Float>] = []
        var jobs: [Job] = []
        jobs.reserveCapacity(input.frames.count)

        for (index, frame) in input.frames.enumerated() {
            let url = frame.url
            guard let prior = aims[url], let descriptor = input.descriptors[url],
                  let analysis = input.analyses[url] else { continue }
            let stock = input.frameStocks[url] ?? input.stock
            let controls = input.controls(for: url)
            let look = controls.filmLook(for: stock)
            let sKey = StockKey(stockID: stock.id, processID: look.processID, printMediumID: look.printMediumID)
            let stockIdx: Int
            if let existing = stockCache[sKey] {
                stockIdx = existing
            } else {
                let r = look.resolvedStock(stock)
                let idx = uniqueResolved.count
                uniqueResolved.append(r)
                uniqueWhites.append(r.print.sample(encoded: SIMD3(repeating: 1)))
                stockCache[sKey] = idx
                stockIdx = idx
            }
            let resolved = uniqueResolved[stockIdx]
            let mFilter = look.monochromeFilter ?? .none
            let pGrade = look.paperGrade ?? .normal
            let eKey = EvalKey(stockIndex: stockIdx, ratedStops: controls.ratedAt.stops,
                               illuminantID: look.captureIlluminantID, toneVersion: prior.tone.version,
                               monochromeFilter: mFilter, paperGrade: pGrade)
            let evalIdx: Int
            if let existing = evalCache[eKey] {
                evalIdx = existing
            } else {
                let ratedISO = stock.boxSpeed * exp2(-Float(controls.ratedAt.stops))
                var proto = DevelopSettings(ratedAt: controls.ratedAt == .boxSpeed ? nil : ratedISO,
                                            tone: prior.tone,
                                            monochromeFilter: mFilter,
                                            paperGrade: pGrade)
                proto.processID = look.processID
                proto.printMediumID = look.printMediumID
                proto.captureIlluminantID = look.captureIlluminantID
                let evaluator = FastPatchEvaluator(resolvedStock: resolved, settings: proto)
                guard let writer = try? proto.tone.makeBatchWriter(resolvedStock: resolved, settings: proto,
                                                                   hasPrecomputedNegatives: resolved.monochrome == nil)
                else { continue }
                var negOff = -1
                if resolved.monochrome == nil {
                    let built = PrintTone.negativeTable(resolvedStock: resolved, settings: proto)
                    if built.gray == writer.gray {
                        negOff = negSlab.count
                        negSlab.append(contentsOf: built.values)
                    }
                }
                let idx = cachedEvals.count
                cachedEvals.append(CachedEval(evaluator: evaluator, writer: writer, negOffset: negOff))
                evalCache[eKey] = idx
                evalIdx = idx
            }
            let levelPlan = controls.levelPlan(for: stock, resolved: resolved, aim: prior)
            jobs.append(Job(index: index, url: url, prior: prior, descriptor: descriptor, analysis: analysis,
                            iso: frame.info.iso, shadowContrast: shadowContrasts[url] ?? .infinity,
                            stockIndex: stockIdx, evalIndex: evalIdx, levelPlan: levelPlan))
        }
        guard !jobs.isEmpty else { return }

        struct StockSamplers: @unchecked Sendable {
            let negative: LUT3D.Sampler
            let print: LUT3D.Sampler
            let negHalf: LUT3D.HalfSampler
            let printHalf: LUT3D.HalfSampler
            let white: SIMD3<Float>
        }
        let uniqueNegHalves = uniqueResolved.map { $0.negative.cachedHalfTable() }
        let uniquePrintHalves = uniqueResolved.map { $0.print.cachedHalfTable() }
        func withAllSamplers(_ idx: Int, _ acc: inout [StockSamplers], _ body: (UnsafeBufferPointer<StockSamplers>) -> Void) {
            if idx == uniqueResolved.count {
                acc.withUnsafeBufferPointer(body)
                return
            }
            let r = uniqueResolved[idx]
            let white = uniqueWhites[idx]
            r.negative.withSampler { neg in
                r.print.withSampler { pr in
                    r.negative.withHalfSampler(uniqueNegHalves[idx]) { negHalf in
                        r.print.withHalfSampler(uniquePrintHalves[idx]) { printHalf in
                            acc.append(StockSamplers(negative: neg, print: pr, negHalf: negHalf, printHalf: printHalf, white: white))
                            withAllSamplers(idx &+ 1, &acc, body)
                            acc.removeLast()
                        }
                    }
                }
            }
        }

        var samplerAcc: [StockSamplers] = []
        samplerAcc.reserveCapacity(uniqueResolved.count)
        withAllSamplers(0, &samplerAcc) { samplersBuf in
            negSlab.withUnsafeBufferPointer { negSlabBuf in
                cachedEvals.withUnsafeBufferPointer { evalsBuf in
                    jobs.withUnsafeBufferPointer { jobsBuf in
                        struct Ctx: @unchecked Sendable {
                            let samplers: UnsafePointer<StockSamplers>
                            let evals: UnsafePointer<CachedEval>
                            let negSlab: UnsafePointer<SIMD3<Float>>?
                            let jobs: UnsafePointer<Job>
                        }
                        let ctx = Ctx(samplers: samplersBuf.baseAddress!, evals: evalsBuf.baseAddress!,
                                      negSlab: negSlabBuf.baseAddress, jobs: jobsBuf.baseAddress!)
                        @Sendable func runJob(_ k: Int, maximumLift: Float = .infinity) -> PrintAim {
                            let job = ctx.jobs[k]
                            let sp = ctx.samplers[job.stockIndex]
                            let ev = ctx.evals[job.evalIndex]
                            let negPtr: UnsafePointer<SIMD3<Float>>? = (ev.negOffset >= 0 && ctx.negSlab != nil)
                                ? (ctx.negSlab! + ev.negOffset) : nil
                            let fctx = AutoDetail.FastProtectContext(
                                evaluator: ev.evaluator, writer: ev.writer, levelPlan: job.levelPlan,
                                white: sp.white, negSampler: sp.negative, printSampler: sp.print,
                                negHalf: sp.negHalf, printHalf: sp.printHalf,
                                negValues: negPtr
                            )
                            return AutoDetail.protectFast(job.prior, descriptor: job.descriptor, analysis: job.analysis,
                                                          iso: job.iso, shadowContrast: job.shadowContrast,
                                                          maximumLift: maximumLift, context: fctx)
                        }

                        if jobs.count == 1 {
                            aims[jobs[0].url] = runJob(0)
                            return
                        }
                        var results = [PrintAim](repeating: PrintAim(), count: jobs.count)
                        results.withUnsafeMutableBufferPointer { buffer in
                            let out = DetailBox(buffer.baseAddress!)
                            DispatchQueue.concurrentPerform(iterations: jobs.count) { k in
                                out.value[k] = runJob(k)
                            }
                        }
                        if !repeatLinks.isEmpty {
                            var lifts = [Float](repeating: 0, count: input.frames.count)
                            for (k, job) in jobs.enumerated() { lifts[job.index] = results[k].dodge - job.prior.dodge }
                            let limits = AutoDetail.repeatLiftLimits(in: input, links: repeatLinks, lifts: lifts)
                            let tolerance = FittedTone.dodgeLimit.ulp
                            var retry: [(Int, Float)] = []
                            for (k, job) in jobs.enumerated() {
                                guard let cap = limits[job.index], lifts[job.index] - cap > tolerance else { continue }
                                if cap + tolerance < AutoDetail.minimumLift {
                                    results[k].dodge = job.prior.dodge
                                } else {
                                    retry.append((k, max(AutoDetail.minimumLift, cap)))
                                }
                            }
                            if !retry.isEmpty {
                                let trials = retry
                                results.withUnsafeMutableBufferPointer { buffer in
                                    let out = DetailBox(buffer.baseAddress!)
                                    DispatchQueue.concurrentPerform(iterations: trials.count) { i in
                                        let (k, cap) = trials[i]
                                        out.value[k] = runJob(k, maximumLift: cap)
                                    }
                                }
                            }
                        }
                        for (k, job) in jobs.enumerated() { aims[job.url] = results[k] }
                    }
                }
            }
        }
    }

    static func restoreRepeatColor(_ input: Input, links: [Link], aims: inout [URL: PrintAim]) {
        var bounds = [RepeatColor.AxisBounds(), RepeatColor.AxisBounds()]
        for link in links where link.castChange != .zero {
            let i = link.earlier, j = link.later, a = input.frames[i], b = input.frames[j]
            guard link.overlap >= 0.9, let light = link.lightChange, abs(light) <= 1.0 / 6,
                  let (ma, mb) = RepeatColor.measurements(input, a, b),
                  let left = aims[a.url], let right = aims[b.url],
                  left.cast == right.cast, left.indoorBalance == right.indoorBalance else { continue }

            let center = RepeatColor.axes(left.cast)
            let p = RepeatColor.axes(AutoBalance.cast(ma)), q = RepeatColor.axes(AutoBalance.cast(mb))
            for k in 0..<2 {
                bounds[k].include(i, j, left: p[k] - center[k], right: q[k] - center[k],
                                  direct: q[k] - p[k], measured: link.castChange[k])
            }
        }
        var changes: [Int: SIMD2<Float>] = [:]
        for k in 0..<2 { bounds[k].apply(axis: k, to: &changes) }
        RepeatColor.keepIndependentGray(input, links: links, changes: changes, maximum: RepeatColor.maximum, aims: &aims)
        for (i, change) in changes where change != .zero {
            let url = input.frames[i].url
            guard var aim = aims[url] else { continue }
            let target = RepeatColor.axes(aim.cast) + change
            aim.cast = AutoBalance.cast(redBlue: target.x, greenMagenta: target.y)
            aims[url] = aim
        }
    }

    static func hybrid(_ input: Input, links: [Link], parameters: Parameters) -> Result {
        var baseline = RollSmoothing.aims(input.frames, analyses: input.analyses)
        let initial = input.analyses.mapValues { AutoPrint.levelStops($0) }
        let frames = input.frames, original = frames.map { initial[$0.url] }
        var links = usableLinks(links, own: original, parameters: parameters)
        let contrasts = AutoDetail.shadowContrasts(in: input, links: links, lightTolerance: parameters.lightTolerance)
        protectAll(in: input, aims: &baseline, shadowContrasts: contrasts, repeatLinks: links)
        guard !links.isEmpty else { return Result(aims: baseline, initial: initial) }

        let ev = frames.map(\.info.sceneEV100), prior = frames.map { input.analyses[$0.url].map(linkedPrior) }
        let move = min(0.75, max(0, parameters.maximumMove))
        var aims = baseline, edges: [BalancedEdge] = []
        while !links.isEmpty {
            aims = sharedColor(input, links: links, own: baseline)
            restoreRepeatColor(input, links: links, aims: &aims)
            var responseAims = aims
            for (frame, level) in zip(frames, original) {
                if let level { responseAims[frame.url]?.level = level }
            }
            edges = renderedLinks(input, links: links, aims: responseAims, maximumMove: move).compactMap {
                BalancedEdge($0, exposure: ev, prior: original, move: move)
            }
            if edges.count == links.count { break }
            links = edges.map { $0.rendered.link }
        }
        if edges.isEmpty { return Result(aims: baseline, initial: initial) }

        let levels = balancedLevels(prior: prior, original: original, edges: edges, keys: frames.map(\.url.path), move: move)
        var residuals: [URL: [Float]] = [:]
        for e in edges {
            guard let p = levels[e.i], let q = levels[e.j] else { continue }
            let delta = abs(e.rendered.earlier.lightness(at: p) - e.rendered.later.lightness(at: q))
            residuals[frames[e.i].url, default: []].append(delta)
            residuals[frames[e.j].url, default: []].append(delta)
            aims[frames[e.i].url]?.level = p
            aims[frames[e.j].url]?.level = q
        }
        return Result(aims: aims, initial: initial, links: links,
                      residual: residuals.mapValues { $0.reduce(0, +) / Float($0.count) })
    }
}

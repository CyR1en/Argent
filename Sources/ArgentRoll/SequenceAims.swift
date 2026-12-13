import ArgentCore
import Foundation
import simd

/// Print levels for a roll that keep a subject photographed again in the same light at one
/// brightness, while each frame's own placement stays the starting point
/// (docs/research/auto/sequence-consistency.md, the pre-registration; the plan is
/// docs/auto-exposure-consistency-plan.md). Frames that nearby captures show to share a subject
/// and light are linked by matched regions (`Link`), and their levels are moved, within bounds,
/// until those regions agree. A frame with no link keeps `AutoPrint.levelStops` exactly. Colour is
/// transferred by the sequence-consistent method only on verified uniform-light overlaps.
/// Its dense evidence uses the measured RAW cells. Sparse rescue additionally reads
/// the frame’s upright preview for geometry and verifies light on the RAW cells.
public enum SequenceAims {
    /// One roll as the methods see it.
    public struct Input: Sendable {
        /// The roll's frames in capture order.
        public var frames: [Frame]
        public var analyses: [URL: ExposureAnalysis]
        public var descriptors: [URL: SequenceDescriptor]
        public var stock: Stock
        /// The roll's controls, and each frame's own where it has any.
        public var controls: RollControls
        public var frameControls: [URL: FrameControls]
        /// Effective stock views, including any selected process and print medium.
        /// A missing entry inherits the effective roll stock.
        public var frameStocks: [URL: Stock]
        /// Confirmed drive/merge membership. An exposure-changing burst alone is ambiguous.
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

        /// What `url` develops with.
        public func controls(for url: URL) -> RollControls {
            frameControls[url].map { $0.applied(to: controls) } ?? controls
        }
    }

    /// Which rule sets the levels.
    public enum Method: String, Sendable, Codable, CaseIterable {
        /// Roll smoothing as shipped (`RollSmoothing.aims`): the comparison.
        case control
        /// Roll smoothing followed by the stock-aware textured detail check.
        case detail
        /// Roll smoothing and detail protection, then color and lightness solving
        /// on verified same-light overlaps using each frame's protected tone.
        case hybrid
        /// Candidate A: frames grouped by links, and roll smoothing's pull and cap applied to their
        /// levels once each is expressed at the group's exposure (the link shifts;
        /// `smoothedLevels`).
        case smoothing
        /// Candidate B: levels solved so that linked regions print at one lightness through the
        /// stock, against each frame's own placement, within bounds (`renderedLevels`). With
        /// `Parameters.faceReliability` it is the ablation R, which does not ship.
        case render
        /// Correct only independently verified same-light pairs, in EV100 + print level coordinates.
        case sequenceConsistent

        var readsFrameStocks: Bool { usesDetailPrior || self == .sequenceConsistent || self == .render }

        package var usesDetailPrior: Bool { self == .detail || self == .hybrid }
    }

    /// Two frames shown to share a subject in the same light, and the regions that show it.
    public struct Link: Sendable, Equatable {
        /// Indices into `Input.frames`, `earlier` before `later`.
        public var earlier: Int
        public var later: Int
        /// The later frame's matched region against the earlier's in the decodes, in stops: its
        /// light is 2^shift times the earlier's.
        public var shift: Float
        /// `shift` less the change in the camera's exposure, when both headers give one: how much
        /// brighter the scene itself became.
        public var lightChange: Float?
        /// How far the link is trusted, 0 to 1.
        public var confidence: Float
        /// The matched share of the smaller frame, and the matched regions' correlation.
        public var overlap: Float
        public var correlation: Float
        /// The matched points' light in each frame (linear working-space RGB, paired by index) and
        /// each point's weight; bounded in number.
        public var earlierSamples: [SIMD3<Float>]
        public var laterSamples: [SIMD3<Float>]
        public var weights: [Float]
        /// Spatial regions of the verified scene-color samples, in the same order.
        var regions: [Int] = []
        /// Later minus earlier in red–blue and green–magenta stops. Zero where
        /// the registered regions do not support a small, uniform change.
        var castChange: SIMD2<Float> = .zero
        /// Local log luminance relative to 18% gray, paired with the scene samples.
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

    /// The methods' constants. Defaults are the starting points of the pre-registration, the
    /// evidence's (`neighbours` to `maximumSamples`) as the matcher rule chose them on the development
    /// split (`SequenceEvidence`; `SequenceEvidenceMeasureTests`); the frozen candidates are
    /// `frozenSmoothing` and `frozenRender`.
    public struct Parameters: Sendable, Equatable, Codable {
        /// Frames after each that it may be linked to, in capture order.
        public var neighbours = 3
        /// The longest gap between linked captures, in seconds.
        public var maximumGap: Double = 600
        /// The least share of the smaller frame two aligned frames must share.
        public var minimumOverlap: Float = 0.4
        /// The least correlation of a verification block's log luminance for it to agree.
        public var minimumCorrelation: Float = 0.5
        /// Cells flatter than this (`SequenceDescriptor.detail`, stops) do not count as structure.
        public var minimumDetail: Float = 0.03
        /// A scene that became this much brighter or darker, in stops, is not the same light.
        public var lightTolerance: Float = 0.5
        public var maximumSamples = 256
        /// Links trusted less than this are left out.
        public var minimumConfidence: Float = 0.5
        /// Candidate B: the matched regions' weight against each frame's own placement, the
        /// lightness difference in L* that the robust loss scales by, the farthest a level may move
        /// from its own placement in stops, and the weight against newly clipped detail
        /// (`renderedLevels` has the objective).
        public var matchWeight: Float = 4
        public var lightnessScale: Float = 20
        public var maximumMove: Float = 0.75
        public var clipWeight: Float = 1
        /// The ablation R: faces count by how reliable they are (confidence, skin, clipping) in the
        /// level each candidate starts a frame from (`reliablyWeighted`). It changes the FiveK-fitted
        /// placement, so it is reported and never ships.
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

        /// Every constant given, as a freeze states them.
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

        /// Candidate A as frozen on the development split (docs/research/auto/sequence-consistency.md,
        /// section 4; benchmark/runs/tune-A-01 and tune-A-02-g6): of the 24 settings, the smallest
        /// development G1 ratio that G3, G5 and G6 allow, 0.722 (G1 asks 0.70), with the fewest links.
        /// It is every default; B's four constants are unread.
        public static let frozenSmoothing = Parameters(
            neighbours: 3, maximumGap: 600, minimumOverlap: 0.4, minimumCorrelation: 0.5, minimumDetail: 0.03,
            lightTolerance: 0.5, maximumSamples: 256, minimumConfidence: 0.5, matchWeight: 4, lightnessScale: 20,
            maximumMove: 0.75, clipWeight: 1, faceReliability: false)
        /// Candidate B as frozen on the development split (docs/research/auto/sequence-consistency.md,
        /// section 4; benchmark/runs/tune-B-01, tune-B-02-g6 and tune-B-03-clip): of the 146 settings,
        /// the smallest development G1 ratio that G3, G5 and G6 allow, 0.388, at the clip weight 0.
        public static let frozenRender = Parameters(
            neighbours: 6, maximumGap: 600, minimumOverlap: 0.4, minimumCorrelation: 0.5, minimumDetail: 0.03,
            lightTolerance: 0.5, maximumSamples: 256, minimumConfidence: 0.3, matchWeight: 16, lightnessScale: 10,
            maximumMove: 0.75, clipWeight: 0, faceReliability: false)
    }

    /// The aims and what they rest on.
    public struct Result: Sendable {
        /// Every measured frame's aim; unmeasured frames have none, as with `RollSmoothing.aims`.
        public var aims: [URL: PrintAim]
        /// Each measured frame's own level, `AutoPrint.levelStops`; with
        /// `Parameters.faceReliability`, the reliably weighted level the candidate started from.
        public var initial: [URL: Float]
        /// The links that counted, in their canonical order (`usableLinks`); none for control.
        public var links: [Link]
        /// The lightness difference left between linked regions, per frame, in L*, where any: under
        /// B, the mean |ΔL*| over the frame's links at the solution. A renders nothing and gives none.
        public var residual: [URL: Float]

        public init(aims: [URL: PrintAim], initial: [URL: Float], links: [Link] = [], residual: [URL: Float] = [:]) {
            self.aims = aims
            self.initial = initial
            self.links = links
            self.residual = residual
        }
    }

    /// The roll's aims by `method`, the candidates on the links `SequenceEvidence` finds.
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

    /// The roll's aims by `method` on `links`, in any order (SequenceSolver.swift has the rules).
    /// Control is `RollSmoothing.aims` exactly and reads no link. A candidate starts each measured
    /// frame from its own level (`ownLevel`), moves only frames that a usable link joins
    /// (`usableLinks`; for B, also with a point to print) and gives every frame roll smoothing's cast.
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
            let d = (2 * (x * x + y * y)).squareRoot() // center to corner, normalized to one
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

    /// One vote per independent neutral tile. A spatially divided illuminant or an
    /// anchor that would move a measured skin cast appreciably cannot transfer filtration.
    static func sharedColor(_ input: Input, links: [Link], own: [URL: PrintAim]) -> [URL: PrintAim] {
        typealias Vote = (cast: SIMD2<Float>, indoor: Float, weight: Float)
        var accepted: [(edge: Link, vote: Vote)] = []
        var incident: [Int: [SIMD2<Float>]] = [:]
        for link in links {
            let a = input.frames[link.earlier].url, b = input.frames[link.later].url
            guard let pa = own[a], let pb = own[b], let aa = input.analyses[a], let ab = input.analyses[b],
                  link.regions.count == link.weights.count else { continue }
            func axes(_ rgb: SIMD3<Float>) -> SIMD2<Float>? {
                guard rgb.min() > 0, rgb.max().isFinite else { return nil }
                let r = log2(rgb.x), b = log2(rgb.z)
                return SIMD2(r - b, log2(rgb.y) - (r + b) / 2)
            }
            let ca = AutoBalance.axes(pa.cast), cb = AutoBalance.axes(pb.cast)
            let center = (SIMD2(ca.redBlue, ca.greenMagenta) + SIMD2(cb.redBlue, cb.greenMagenta)) / 2
            var tiles: [Int: [SIMD2<Float>]] = [:]
            for k in link.weights.indices where link.weights[k] > 0 && link.weights[k].isFinite
                && k < link.earlierSamples.count && k < link.laterSamples.count {
                guard let x = axes(link.earlierSamples[k]), let y = axes(link.laterSamples[k]) else { continue }
                let surface = (x + y) / 2, distance = surface - center
                if abs(distance.x) <= 0.45, abs(distance.y) <= 0.30 {
                    tiles[link.regions[k], default: []].append(surface)
                }
            }
            let quadrants = Set(tiles.keys.map { ($0 / 8) * 2 + ($0 % 4) / 2 })
            guard tiles.count >= 4, quadrants.count >= 3 else { continue }
            let anchors = tiles.values.map { SIMD2(SequenceEvidence.median($0.map(\.x)), SequenceEvidence.median($0.map(\.y))) }
            let cast = SIMD2(SequenceEvidence.median(anchors.map(\.x)), SequenceEvidence.median(anchors.map(\.y)))
            guard anchors.allSatisfy({ abs($0.x - cast.x) <= 0.12 && abs($0.y - cast.y) <= 0.10 }) else { continue }
            func holdsSkin(_ analysis: ExposureAnalysis, _ previous: (redBlue: Float, greenMagenta: Float)) -> Bool {
                !analysis.faces.contains { $0.skin != nil && ($0.skinArea ?? 0) > 0 }
                    || (abs(cast.x - previous.redBlue) <= 0.12 && abs(cast.y - previous.greenMagenta) <= 0.10)
            }
            guard holdsSkin(aa, ca), holdsSkin(ab, cb) else { continue }
            let neutral = AutoBalance.cast(redBlue: cast.x, greenMagenta: cast.y)
            func indoor(_ analysis: ExposureAnalysis, _ frame: Frame) -> Float {
                var anchored = analysis
                anchored.grayEstimate = [neutral.x, neutral.y, neutral.z]
                return AutoBalance.indoorWeight(anchored, sceneEV100: frame.info.sceneEV100.map(Float.init))
            }
            let sharedIndoor = (indoor(aa, input.frames[link.earlier]) + indoor(ab, input.frames[link.later])) / 2
            let vote = (cast, sharedIndoor, Float(tiles.count) * link.confidence)
            accepted.append((link,vote))
            incident[link.earlier, default: []].append(cast)
            incident[link.later, default: []].append(cast)
        }
        // Two different illuminants anchored on the same frame make that frame a
        // color boundary even when each overlap, considered alone, was uniform.
        let divided = Set(incident.compactMap { i, casts -> Int? in
            let rb = casts.map(\.x), gm = casts.map(\.y)
            return rb.max()! - rb.min()! > 0.12 || gm.max()! - gm.min()! > 0.10 ? i : nil
        })
        let uniform = accepted.filter { !divided.contains($0.edge.earlier) && !divided.contains($0.edge.later) }
        var aims = own
        var samplesByFrame: [Int: [Vote]] = [:]
        for (edge,vote) in uniform { samplesByFrame[edge.earlier, default: []].append(vote) }
        for group in groups(uniform.map(\.edge), count: input.frames.count) {
            let samples = group.flatMap { samplesByFrame[$0] ?? [] }, weights = samples.map(\.weight)
            let rb = SequenceEvidence.weightedMedian(samples.map { $0.cast.x }, weights)
            let gm = SequenceEvidence.weightedMedian(samples.map { $0.cast.y }, weights)
            guard samples.allSatisfy({ abs($0.cast.x-rb) <= 0.12 && abs($0.cast.y-gm) <= 0.10 }) else { continue }
            // An evenly coloured wall can pass every spatial test. An overlap may reconcile
            // measured casts, but cannot establish a new illuminant outside their range.
            // With no measured gray the overlap is still the only evidence available.
            var low = SIMD3<Float>(repeating: .infinity), high = -low
            var measuredLow = SIMD2<Float>(repeating: .infinity), measuredHigh = -measuredLow
            var firstCast: SIMD3<Float>?
            for i in group {
                let url = input.frames[i].url
                guard let analysis = input.analyses[url], analysis.grayEstimate.count == 3,
                      analysis.grayEstimate.allSatisfy(\.isFinite), let aim = own[url] else { continue }
                let measured = AutoBalance.axes(AutoBalance.cast(analysis))
                let direct = SIMD2(measured.redBlue, measured.greenMagenta)
                measuredLow = simd_min(measuredLow, direct)
                measuredHigh = simd_max(measuredHigh, direct)
                let axes = AutoBalance.axes(aim.cast)
                let estimate = SIMD3(axes.redBlue, axes.greenMagenta, aim.indoorBalance)
                low = simd_min(low, estimate)
                high = simd_max(high, estimate)
                if firstCast == nil { firstCast = aim.cast }
            }
            var target = SIMD3(rb, gm, SequenceEvidence.weightedMedian(samples.map(\.indoor), weights))
            if firstCast != nil {
                // Smoothing may include frames outside the overlap. Extend its range only
                // as far as every direct estimate supports, independently on each axis.
                low.x = min(low.x, measuredHigh.x)
                low.y = min(low.y, measuredHigh.y)
                high.x = max(high.x, measuredLow.x)
                high.y = max(high.y, measuredLow.y)
                target = simd_clamp(target, low, high)
            }
            let cast: SIMD3<Float>
            if let firstCast, low.x == high.x, low.y == high.y {
                cast = firstCast // Preserve a unanimous estimate bit for bit.
            } else {
                cast = AutoBalance.cast(redBlue: target.x, greenMagenta: target.y)
            }
            let indoor = target.z
            let keepsSkin = group.allSatisfy { i in
                let url = input.frames[i].url
                guard let a = input.analyses[url], let baseline = own[url] else { return false }
                let skin = a.faces.compactMap { face -> SIMD3<Float>? in
                    guard let rgb = face.skin, rgb.count == 3, rgb.allSatisfy({ $0.isFinite && $0 > 0 }),
                          (face.skinArea ?? 0) > 0 else { return nil }
                    return SIMD3(rgb[0],rgb[1],rgb[2])
                }
                guard !skin.isEmpty else { return true }
                var candidate = baseline
                candidate.cast = cast
                candidate.indoorBalance = indoor
                let stock = input.frameStocks[url] ?? input.stock, controls = input.controls(for: url)
                guard let before = try? PrintPatchResponse(stock: stock, settings: controls.settings(for: stock, aim: baseline)),
                      let after = try? PrintPatchResponse(stock: stock, settings: controls.settings(for: stock, aim: candidate))
                else { return false }
                return skin.allSatisfy { rgb in
                    let base = log2(simd_dot(rgb, Rec2020.luma) / 0.18)
                    let x = before.sample(rgb, baseStops: base), y = after.sample(rgb, baseStops: base)
                    let lx = simd_dot(x.rgb, Rec2020.luma), ly = simd_dot(y.rgb, Rec2020.luma)
                    guard lx > 0, ly > 0, !y.clamped || x.clamped else { return false }
                    return abs(lightness(lx) - lightness(ly)) <= 1 &&
                        simd_distance(SceneColor.chroma(x.rgb, atY: 0.281),
                                      SceneColor.chroma(y.rgb, atY: 0.281)) <= 1
                }
            }
            guard keepsSkin else { continue }
            for i in group {
                let url = input.frames[i].url
                aims[url]?.cast = cast
                aims[url]?.indoorBalance = indoor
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
        // A rejected response must not contribute color to a surviving neighbor.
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

    /// Start with independent corrections. Only verified repeats with conflicting
    /// shadow lifts can need another print prediction.
    static func protectAll(in input: Input, aims: inout [URL: PrintAim], shadowContrasts: [URL: Float] = [:],
                           repeatLinks: [Link] = []) {
        struct Job {
            let index: Int
            let url: URL
            let prior: PrintAim
            let descriptor: SequenceDescriptor
            let analysis: ExposureAnalysis
            let stock: Stock
            let controls: RollControls
            let iso: Int?
        }
        let jobs: [Job] = input.frames.enumerated().compactMap { index, frame in
            guard let prior = aims[frame.url], let descriptor = input.descriptors[frame.url],
                  let analysis = input.analyses[frame.url] else { return nil }
            return Job(index: index, url: frame.url, prior: prior, descriptor: descriptor, analysis: analysis,
                       stock: input.frameStocks[frame.url] ?? input.stock, controls: input.controls(for: frame.url),
                       iso: frame.info.iso)
        }
        @Sendable func protect(_ job: Job, maximumLift: Float = .infinity) -> PrintAim {
            AutoDetail.protect(job.prior, descriptor: job.descriptor, analysis: job.analysis, stock: job.stock,
                               controls: job.controls, iso: job.iso, shadowContrast: shadowContrasts[job.url] ?? .infinity,
                               maximumLift: maximumLift)
        }
        guard jobs.count > 1 else {
            for job in jobs { aims[job.url] = protect(job) }
            return
        }
        var results = [PrintAim](repeating: PrintAim(), count: jobs.count)
        let readJobs = DetailBox(jobs)
        results.withUnsafeMutableBufferPointer { buffer in
            let out = DetailBox(buffer)
            DispatchQueue.concurrentPerform(iterations: jobs.count) { k in
                out.value[k] = protect(readJobs.value[k])
            }
        }
        if !repeatLinks.isEmpty {
            var lifts = [Float](repeating: 0, count: input.frames.count)
            for (k, job) in jobs.enumerated() { lifts[job.index] = results[k].dodge - job.prior.dodge }
            let limits = AutoDetail.repeatLiftLimits(in: input, links: repeatLinks, lifts: lifts)
            // Subtracting two different base dodges can put the same 1/16-stop
            // trial on opposite sides of the cutoff by a rounding error.
            let tolerance = FittedTone.dodgeLimit.ulp
            var retry: [(Int, Float)] = []
            for (k, job) in jobs.enumerated() {
                guard let cap = limits[job.index], lifts[job.index] - cap > tolerance else { continue }
                if cap + tolerance < AutoDetail.minimumLift {
                    // The independently accepted burn is still valid without the dodge.
                    results[k].dodge = job.prior.dodge
                } else {
                    retry.append((k, max(AutoDetail.minimumLift, cap)))
                }
            }
            if !retry.isEmpty {
                let trials = retry
                results.withUnsafeMutableBufferPointer { buffer in
                    let out = DetailBox(buffer)
                    DispatchQueue.concurrentPerform(iterations: trials.count) { i in
                        let (k, cap) = trials[i]
                        out.value[k] = protect(readJobs.value[k], maximumLift: cap)
                    }
                }
            }
        }
        for (k, job) in jobs.enumerated() { aims[job.url] = results[k] }
    }

    /// Sensor gain can shift the decoded color of a fixed scene even at the same
    /// camera white balance. Restore only differences erased by a common cast
    /// that the two gray estimates and the registered regions independently show.
    static func restoreRepeatColor(_ input: Input, links: [Link], aims: inout [URL: PrintAim]) {
        func axes(_ cast: SIMD3<Float>) -> SIMD2<Float> {
            let v = AutoBalance.axes(cast)
            return SIMD2(v.redBlue, v.greenMagenta)
        }
        // On one side of the shared estimate, a measured difference starts at
        // the nearer frame's corrected position. Keep those steps until we
        // know how far the nearer frames have moved.
        struct Step {
            let near, far, axis: Int
            let order, shift: Float
        }
        let maximum: Float = 0.05
        var steps: [Step] = []
        var changes: [Int: SIMD2<Float>] = [:]
        for link in links where link.castChange != .zero {
            let i = link.earlier, j = link.later, a = input.frames[i], b = input.frames[j]
            guard link.overlap >= 0.9, let light = link.lightChange, abs(light) <= 1.0 / 6,
                  a.info.model == b.info.model, !a.info.model.isEmpty,
                  let ia = a.info.iso, let ib = b.info.iso, min(ia, ib) > 0, min(ia, ib) <= max(ia, ib) / 2,
                  let ma = input.analyses[a.url], let mb = input.analyses[b.url],
                  let t = ma.asShotTemperature, t > 0, t.isFinite, t == mb.asShotTemperature,
                  ma.faces.isEmpty, mb.faces.isEmpty,
                  ma.grayEstimate.count == 3, mb.grayEstimate.count == 3,
                  ma.grayEstimate.allSatisfy(\.isFinite), mb.grayEstimate.allSatisfy(\.isFinite),
                  let left = aims[a.url], let right = aims[b.url],
                  left.cast == right.cast, left.indoorBalance == right.indoorBalance else { continue }

            let center = axes(left.cast), p = axes(AutoBalance.cast(ma)), q = axes(AutoBalance.cast(mb))
            var u = changes[i] ?? .zero, v = changes[j] ?? .zero
            for k in 0..<2 {
                let measured = link.castChange[k], direct = q[k] - p[k]
                guard measured * direct > 0, abs(direct) <= maximum else { continue }
                let l = p[k] - center[k], r = q[k] - center[k]
                let limit = min(abs(measured), abs(direct))
                if l * r > 0 {
                    let direction: Float = l < 0 ? -1 : 1
                    let leftNearer = direction * direct > 0
                    steps.append(Step(near: leftNearer ? i : j, far: leftNearer ? j : i, axis: k,
                                      order: direction * (leftNearer ? p[k] : q[k]), shift: direction * limit))
                    continue
                }
                // Split a spanning pair in proportion to the distances from
                // the common estimate. Each frame moves toward its own gray.
                let scale = limit / max(limit, abs(l) + abs(r))
                if scale * abs(l) > abs(u[k]) { u[k] = scale * l }
                if scale * abs(r) > abs(v[k]) { v[k] = scale * r }
            }
            if u != .zero { changes[i] = u }
            if v != .zero { changes[j] = v }
        }
        // The signed coordinate strictly increases along each chain. Follow
        // it outward once, taking the strongest path so duplicate links never
        // add twice. The same per-frame bound applies to a whole chain.
        steps.sort { $0.order < $1.order }
        for step in steps {
            let k = step.axis
            let delta = (changes[step.near]?[k] ?? 0) + step.shift
            if abs(delta) > abs(changes[step.far]?[k] ?? 0) {
                changes[step.far, default: .zero][k] = min(maximum, max(-maximum, delta))
            }
        }
        for (i, change) in changes where change != .zero {
            let url = input.frames[i].url
            guard var aim = aims[url] else { continue }
            let target = axes(aim.cast) + change
            aim.cast = AutoBalance.cast(redBlue: target.x, greenMagenta: target.y)
            aims[url] = aim
        }
    }

    static func hybrid(_ input: Input, links: [Link], parameters: Parameters) -> Result {
        var baseline = RollSmoothing.aims(input.frames, analyses: input.analyses)
        let initial = input.analyses.mapValues { AutoPrint.levelStops($0) }
        let frames = input.frames, original = frames.map { initial[$0.url] }
        var links = usableLinks(links, own: original, parameters: parameters)
        // Fix burn and dodge before building the print responses. Applying a second
        // lift after the solve changes the very lightness we matched across frames.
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

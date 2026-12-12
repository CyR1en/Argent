import ArgentCore
import Foundation
import simd

/// A deliberate selection shares the median settled cast and keeps each frame's own Detail tone.
package struct SceneColorSelection: Sendable, Equatable, Hashable, Codable {
    let cast: SIMD3<Float>
    let rawSHA256: String
    let stockDigest: String
    let ratedAt: RollControls.RatedAt
    let decoder: String
    let indoorBalance: Float?

    init(cast: SIMD3<Float>, rawSHA256: String, stockDigest: String, ratedAt: RollControls.RatedAt,
         decoder: String, indoorBalance: Float? = nil) {
        self.cast = cast
        self.rawSHA256 = rawSHA256
        self.stockDigest = stockDigest
        self.ratedAt = ratedAt
        self.decoder = decoder
        self.indoorBalance = indoorBalance
    }

    var isValid: Bool {
        let axes = AutoBalance.axes(cast)
        return rawSHA256.count == 64 && rawSHA256.allSatisfy(\.isHexDigit) && !stockDigest.isEmpty
            && !decoder.isEmpty && cast.indices.allSatisfy { cast[$0].isFinite }
            && abs(axes.redBlue) <= 4 && abs(axes.greenMagenta) <= 4
            && (indoorBalance.map { $0.isFinite && (0...1).contains($0) } ?? true)
    }

    func aim(_ baseline: PrintAim, digest: String, controls: RollControls, decoderVersion: String, sha256: String?) -> PrintAim {
        guard isValid, digest == stockDigest, controls.ratedAt == ratedAt, controls.labBalance == .auto,
              sha256 == rawSHA256, Self.decoderPin(decoderVersion) == decoder else { return baseline }
        var matched = baseline
        matched.cast = cast
        if let indoorBalance { matched.indoorBalance = indoorBalance }
        return matched
    }

    private static func decoderPin(_ version: String) -> String { "\(DecodePins.currentVersion):\(version)" }

    package static func compatibleStock(_ stock: Stock) -> Bool {
        stock.monochrome == nil && !NeutralAuto.isNeutral(stock) && stock.scenePresence?.isIdentity != false
    }

    package static func hasLightingConflict(_ input: SequenceAims.Input, aims: [URL: PrintAim]) -> Bool {
        if hasLightingConflict(input.frames, analyses: input.analyses, descriptors: input.descriptors) { return true }
        // Clipped print samples can hide a local change in the full set of RAW samples.
        let segments = SceneColor.segments(input, aims: aims)
        let links = SequenceEvidence.links(input, parameters: SequenceAims.Parameters(),
                                           tuning: .standard, sceneSegments: segments)
        for link in links where link.confidence >= SceneColor.minimumConfidence {
            var regions: [Int: [SIMD3<Float>]] = [:]
            for (id, pair) in zip(link.regions, zip(link.earlierSamples, link.laterSamples)) {
                if let change = SceneColor.rawChange(pair.0, pair.1, shift: link.shift) {
                    regions[id, default: []].append(change)
                }
            }
            let comparable = regions.values.filter { $0.count >= 4 }
            let a = input.frames[link.earlier], b = input.frames[link.later]
            if comparable.count >= 4 && !SceneColor.coherent(comparable, acrossHistogram: SceneColor.histogramSplit(a, b, input)) {
                return true
            }
        }
        return false
    }

    /// A selection supplies intent where registration is inconclusive. A reliable registration
    /// that measures conflicting illumination still vetoes the match.
    package static func hasLightingConflict(_ frames: [Frame], analyses: [URL: ExposureAnalysis],
                                            descriptors: [URL: SequenceDescriptor]) -> Bool {
        let parameters = SequenceAims.Parameters(), tuning = SequenceEvidence.Tuning.standard
        let sides: [SequenceEvidence.Side] = frames.enumerated().compactMap { index, frame in
            guard let analysis = analyses[frame.url], let descriptor = descriptors[frame.url],
                  let pyramid = SequenceEvidence.Pyramid(descriptor, minimumDetail: parameters.minimumDetail) else { return nil }
            return (index, frame.info, analysis, pyramid)
        }
        for i in sides.indices {
            for j in (i + 1)..<sides.endIndex {
                let a = sides[i], b = sides[j]
                guard !Task.isCancelled, let match = SequenceEvidence.match(a.pyramid, b.pyramid, parameters: parameters, tuning: tuning),
                      match.correlation >= SceneColor.minimumCorrelation, match.overlap >= 0.7,
                      Float(match.agreeingBlocks) / Float(match.structuredBlocks) >= SceneColor.minimumConfidence else { continue }
                if abs(match.colour.x) > tuning.redBlue || abs(match.colour.y) > tuning.greenMagenta { return true }
                if let evA = a.info.sceneEV100, let evB = b.info.sceneEV100,
                   abs(match.shift - Float(evA - evB)) > parameters.lightTolerance { return true }
                let points = SequenceEvidence.samples(match, earlier: a, later: b, limit: parameters.maximumSamples,
                                                       tuning: tuning, sceneColor: true)
                var regions: [Int: [SIMD3<Float>]] = [:]
                for (region, pair) in zip(points.regions, zip(points.earlier, points.later)) {
                    if let change = SceneColor.rawChange(pair.0, pair.1, shift: match.shift) { regions[region, default: []].append(change) }
                }
                let changes = regions.values.filter { $0.count >= 4 }
                if changes.count >= 4 && !SceneColor.coherent(changes, acrossHistogram: false) { return true }
            }
        }
        return false
    }

    package static func canMatch(_ selected: Set<URL>, in frames: [Frame], analyses: [URL: ExposureAnalysis],
                                 excluding: Set<URL>) -> Bool {
        guard (2...SceneColor.neighbours + 1).contains(selected.count) else { return false }
        let indices = frames.indices.filter { selected.contains(frames[$0].url) }
        guard let first = indices.first, let last = indices.last, indices.count == selected.count,
              last - first <= SceneColor.neighbours else { return false }
        let window = frames[first...last]
        guard window.allSatisfy({ SceneColor.measuredCapture($0, analyses: analyses) && !excluding.contains($0.url) })
        else { return false }
        for i in window.indices {
            for j in (i + 1)..<window.endIndex {
                if SceneColor.captureBoundary(window[i], window[j], analyses: analyses) { return false }
            }
        }
        return true
    }

    package static func matches(_ frames: [Frame], aims: [URL: PrintAim], stockDigest: String,
                                ratedAt: RollControls.RatedAt, rawSHA256: [URL: String],
                                decoderVersions: [URL: String]) -> [URL: Self]? {
        let selected = frames.compactMap { aims[$0.url] }
        guard selected.count == frames.count, let cast = SceneColor.commonCast(selected.map(\.cast)) else { return nil }
        // nil preserves each frame's own weight for legacy daylight matches. A mixed selection
        // must pin even a zero median so the indoor frames take the same correction.
        let weights = selected.map(\.indoorBalance)
        let storedIndoor = weights.contains(where: { $0 > 0 }) ? RollSmoothing.median(weights) : nil
        var matches: [URL: Self] = [:]
        for frame in frames {
            guard let sha256 = rawSHA256[frame.url], let version = decoderVersions[frame.url], !version.isEmpty else { return nil }
            let match = Self(cast: cast, rawSHA256: sha256, stockDigest: stockDigest,
                             ratedAt: ratedAt, decoder: decoderPin(version), indoorBalance: storedIndoor)
            guard match.isValid else { return nil }
            matches[frame.url] = match
        }
        return matches
    }
}

/// Capture eligibility and color-coherence helpers for selected scene-color matches and sequence color checks.
package enum SceneColor {
    static let neighbours = 3
    static let minimumConfidence: Float = 0.55
    static let minimumCorrelation: Float = 0.75

    static func chroma(_ rgb: SIMD3<Float>, atY reference: Float) -> SIMD2<Float> {
        let p = rgb * (reference / simd_dot(rgb, Rec2020.luma))
        let x = simd_dot(p, SIMD3(0.636958, 0.144617, 0.168881)) / 0.950456
        let z = simd_dot(p, SIMD3(0, 0.028073, 1.060985)) / 1.089058
        func curve(_ v: Float) -> Float { v > 0.008856 ? cbrt(v) : (841 / 108) * v + 4 / 29 }
        let y = curve(reference)
        return SIMD2(500 * (curve(x) - y), 200 * (y - curve(z)))
    }

    static func commonCast(_ casts: [SIMD3<Float>]) -> SIMD3<Float>? {
        guard casts.count >= 2 else { return nil }
        let axes = casts.map(AutoBalance.axes)
        return AutoBalance.cast(redBlue: RollSmoothing.median(axes.map(\.redBlue)),
                                greenMagenta: RollSmoothing.median(axes.map(\.greenMagenta)))
    }

    static func captureBoundary(_ a: Frame, _ b: Frame, analyses: [URL: ExposureAnalysis]) -> Bool {
        if let x = a.info.exposureBias, let y = b.info.exposureBias, abs(x - y) > 0.01 { return true }
        return RollSmoothing.captureBoundary(a, b, analyses: analyses)
    }

    static func measuredCapture(_ frame: Frame, analyses: [URL: ExposureAnalysis]) -> Bool {
        analyses[frame.url] != nil && frame.info.captureDate != nil && frame.info.flashFired != nil
            && frame.info.sceneEV100?.isFinite == true
    }

    static func histogramSplit(_ a: Frame, _ b: Frame, _ input: SequenceAims.Input) -> Bool {
        guard let left = input.analyses[a.url], let right = input.analyses[b.url],
              let distance = left.histogramDistance(to: right) else { return false }
        return distance > RollSmoothing.histogramDistance
    }

    /// A missing measurement, a stock or lab override, or an existing shot/light boundary
    /// breaks the run before any correspondence is searched.
    static func segments(_ input: SequenceAims.Input, aims: [URL: PrintAim]) -> [Int?] {
        var segment = 0, previous: Frame?
        return zip(input.frames, available(input, aims: aims)).map { frame, available in
            guard available else {
                previous = nil
                return nil
            }
            if previous.map({ captureBoundary($0, frame, analyses: input.analyses) }) ?? true { segment += 1 }
            previous = frame
            return segment
        }
    }

    static func available(_ input: SequenceAims.Input, aims: [URL: PrintAim]) -> [Bool] {
        input.frames.map { frame in
            let own = input.frameControls[frame.url]
            return aims[frame.url] != nil && input.descriptors[frame.url] != nil && measuredCapture(frame, analyses: input.analyses)
                && own?.sceneColorMatch == nil
                && own?.stock == nil && input.frameStocks[frame.url] == nil && own?.labBalance == nil && own?.ratedAt == nil
        }
    }

    static func rawChange(_ p: SIMD3<Float>, _ q: SIMD3<Float>, shift: Float) -> SIMD3<Float>? {
        guard p.min() > 0, q.min() > 0,
              abs(log2(simd_dot(q, Rec2020.luma) / simd_dot(p, Rec2020.luma)) - shift) <= 0.25 else { return nil }
        return SIMD3(log2(q.x / p.x), log2(q.y / p.y), log2(q.z / p.z))
    }

    static func coherent(_ regions: [[SIMD3<Float>]], acrossHistogram: Bool) -> Bool {
        let changes = regions.map { AutoBalance.axes(median($0)) }
        let rb = changes.map(\.redBlue), gm = changes.map(\.greenMagenta)
        let rbMedian = RollSmoothing.median(rb), gmMedian = RollSmoothing.median(gm)
        return zip(rb, gm).allSatisfy {
            abs($0 - rbMedian) <= 0.12 && abs($1 - gmMedian) <= 0.10
                && (!acrossHistogram || (abs($0) <= 0.12 && abs($1) <= 0.10))
        }
    }

    private static func median(_ values: [SIMD3<Float>]) -> SIMD3<Float> {
        SIMD3(RollSmoothing.median(values.map(\.x)), RollSmoothing.median(values.map(\.y)), RollSmoothing.median(values.map(\.z)))
    }

}

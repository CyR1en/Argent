import Foundation
import Metal

enum PresenceScene {
    static func inputs(_ manual: ManualRenderSettings, constants: PresenceConstants, analysis: PresenceAnalysis,
                       weights: (tables: PresenceToneWeights, buffer: MTLBuffer)?) throws -> PresenceSceneInputs {
        try inputs(presence: manual.adjustments.presence, exposureEV: manual.adjustments.exposureEV,
                   referenceStops: manual.referenceStops, constants: constants, analysis: analysis, weights: weights)
    }

    static func inputs(presence: Presence, exposureEV: Float, referenceStops: Float,
                       constants: PresenceConstants, analysis: PresenceAnalysis,
                       weights: (tables: PresenceToneWeights, buffer: MTLBuffer)?) throws -> PresenceSceneInputs {
        guard presence.acts(in: .scene) else { return .bypass }
        var inputs = PresenceSceneInputs(analysis: analysis)
        var q = PresenceSceneParameters()
        q.active = 1
        let dehaze = presence.value(for: .dehaze)
        if dehaze != 0 {
            guard let haze = analysis.haze else { preconditionFailure("the analysis holds the parts Presence reads") }
            let law = constants.dehaze
            (q.airlightR, q.airlightG, q.airlightB) = (haze.airlight.x, haze.airlight.y, haze.airlight.z)
            q.airlightLuminance = ToneBaseField.luminance(haze.airlight)
            q.minimumTransmission = law.minimumTransmission
            q.hazeGuideFloor = PresenceAnalysisBuilder.hazeGuideFloor
            if dehaze > 0 {
                q.dehaze = 1
                q.kappa = law.kappa.at(dehaze)
                if let fade = law.fade { (q.fade, q.fadeStart, q.fadeEnd) = (1, fade.startRatio, fade.endRatio) }
                inputs.maximumGainStops += q.kappa * -log2(law.minimumTransmission)
            } else {
                q.dehaze = 2
                q.hazeShare = law.hazeShare.at(dehaze)
                q.hazePower = law.hazePower.at(dehaze)
            }
            inputs.dehaze = haze.transmission
        }
        let clarity = presence.value(for: .clarity), texture = presence.value(for: .texture)
        if clarity != 0 || texture != 0 {
            guard let weights else { preconditionFailure("Clarity and Texture read the tone weights") }
            q.weightCount = UInt32(PresenceToneWeights.samplesPerTable)
            q.weightStart = weights.tables.start
            q.weightScale = 1 / weights.tables.step
            q.weightOffset = exposureEV + referenceStops - log2(Float(0.18))
            q.detailLimit = constants.detailLimitStops
            inputs.weights = weights.buffer
            inputs.maximumGainStops += constants.detailLimitStops
            if clarity != 0 {
                guard let fields = analysis.clarity else { preconditionFailure("the analysis holds the parts Presence reads") }
                q.clarityStrength = constants.clarity.side(for: clarity).strength.at(clarity)
                q.clarityWeights = UInt32(weights.tables.offset(of: clarity > 0 ? .clarityPositive : .clarityNegative))
                inputs.clarity = clarity > 0 ? fields.positive : fields.negative
            }
            if texture != 0 {
                guard let band = analysis.texture else { preconditionFailure("the analysis holds the parts Presence reads") }
                q.textureStrength = constants.texture.side(for: texture).strength.at(texture)
                q.textureWeights = UInt32(weights.tables.offset(of: texture > 0 ? .texturePositive : .textureNegative))
                inputs.texture = band.coefficients
            }
        }
        inputs.parameters = q
        return inputs
    }

    static func applying(to rgb: SIMD3<Float>, inputs: PresenceSceneInputs, at sample: FieldSample, weights: PresenceToneWeights?,
                         light: (_ light: SIMD3<Float>, _ untouched: SIMD3<Float>) throws -> SIMD3<Float>) throws -> SIMD3<Float> {
        let q = inputs.parameters
        guard q.active != 0 else { return try light(rgb, rgb) }
        return try light(dehazed(rgb, q, at: sample.dehaze), rgb) * exp2(detailStops(guide: ToneBaseField.guide(rgb), q, at: sample, weights: weights))
    }

    struct FieldSample {
        var clarity: SIMD2<Float>?
        var texture: SIMD2<Float>?
        var dehaze: SIMD2<Float>?
    }

    static func dehazed(_ rgb: SIMD3<Float>, _ q: PresenceSceneParameters, at coefficients: SIMD2<Float>?) -> SIMD3<Float> {
        guard q.dehaze != 0 else { return rgb }
        guard let ab = coefficients else { preconditionFailure("Dehaze reads its transmission at the pixel") }
        let guide = log2(Float.maximum(ToneBaseField.luminance(rgb), q.hazeGuideFloor))
        let t = min(max(ab.x * guide + ab.y, q.minimumTransmission), 1)
        var gain: Float
        if q.dehaze == 1 {
            gain = exp2(-q.kappa * log2(t))
            if q.fade != 0 {
                let ratio = ToneBaseField.luminance(rgb) / q.airlightLuminance
                gain = 1 + (gain - 1) * min(max((q.fadeEnd - ratio) / (q.fadeEnd - q.fadeStart), 0), 1)
            }
        } else {
            gain = 1 - q.hazeShare * (1 - exp2(q.hazePower * log2(t)))
        }
        let airlight = SIMD3(q.airlightR, q.airlightG, q.airlightB)
        return airlight + (rgb - airlight) * gain
    }

    static func dehazedBase(_ base: Float, _ q: PresenceSceneParameters, at coefficients: SIMD2<Float>?) -> Float {
        guard q.dehaze != 0 else { return base }
        let light = ToneBaseField.luminance(dehazed(SIMD3(repeating: exp2(base)), q, at: coefficients))
        return ToneBaseField.limited(log2(.maximum(light, q.hazeGuideFloor)))
    }

    static func detailStops(guide: Float, _ q: PresenceSceneParameters, at sample: FieldSample, weights: PresenceToneWeights?) -> Float {
        func side(_ strength: Float, _ offset: UInt32, _ coefficients: SIMD2<Float>?) -> Float {
            guard strength != 0 else { return 0 }
            guard let ab = coefficients, let weights else { preconditionFailure("a detail side reads its field and the weights at the pixel") }
            let base = ab.x * guide + ab.y
            return strength * weight(weights.samples, offset: offset, at: base + q.weightOffset, q) * (guide - base)
        }
        let stops = side(q.clarityStrength, q.clarityWeights, sample.clarity) + side(q.textureStrength, q.textureWeights, sample.texture)
        return min(max(stops, -q.detailLimit), q.detailLimit)
    }

    static func weight(_ samples: [Float], offset: UInt32, at x: Float, _ q: PresenceSceneParameters) -> Float {
        let scaled = (x - q.weightStart) * q.weightScale
        let position = scaled.isNaN ? 0 : min(max(scaled, 0), Float(q.weightCount - 1))
        let low = min(Int(position), Int(q.weightCount) - 2)
        let a = samples[Int(offset) + low], b = samples[Int(offset) + low + 1]
        return a + (b - a) * (position - Float(low))
    }
}

extension ShaderSource {
    static let presenceScene = """

    // Dehaze: the pixel's light before Exposure toward or away from the frame's airlight, O = A + (I - A) G(t), t read from the field
    // at the guide it was made under, log2 of the pixel's luminance before Exposure held to the floor. The second argument is Light's
    // guide, which reads another level below 0 and near the floor, so it is not read. The identity while q.dehaze is 0.
    static inline float3 presence_dehaze(float3 rgb, float, float2 uv, constant PresenceSceneParameters &q,
                                         texture2d<float, access::sample> dehaze) {
        if (q.dehaze == 0u) { return rgb; }
        float guide = log2(max(manual_luminance(rgb), q.hazeGuideFloor));
        float t = clamp(tone_base_log2(guide, uv, dehaze), q.minimumTransmission, 1.0f);
        float gain;
        if (q.dehaze == 1u) {
            gain = exp2(-q.kappa * log2(t));
            // Light brighter than the airlight (a lamp, a specular, the airlight's own patch) is not haze.
            if (q.fade != 0u) {
                float ratio = manual_luminance(rgb) / q.airlightLuminance;
                gain = 1.0f + (gain - 1.0f) * clamp((q.fadeEnd - ratio) / (q.fadeEnd - q.fadeStart), 0.0f, 1.0f);
            }
        } else {
            gain = 1.0f - q.hazeShare * (1.0f - exp2(q.hazePower * log2(t)));
        }
        float3 airlight = float3(q.airlightR, q.airlightG, q.airlightB);
        return airlight + (rgb - airlight) * gain;
    }

    // Auto's tone step's base under Dehaze: the untouched base, log2 luminance before Exposure, as a grey at that level through Dehaze's
    // own map, the transmission read at that level, so the step burns and dodges by the level of the light Dehaze leaves. It returns
    // log2 of that light's luminance held to the floor of Dehaze's own guide: light pushed below black is the darkest base, and a
    // guide of its magnitude would read it brighter the further below black it falls. Highlights and Shadows keep the untouched base,
    // since Lightroom's own compose with Dehaze from it (research R5). The identity while q.dehaze is 0.
    static inline float presence_dehazed_base(float base, float2 uv, constant PresenceSceneParameters &q,
                                              texture2d<float, access::sample> dehaze) {
        if (q.dehaze == 0u) { return base; }
        float y = exp2(base);
        float t = clamp(tone_base_log2(log2(max(y, q.hazeGuideFloor)), uv, dehaze), q.minimumTransmission, 1.0f);
        float gain;
        if (q.dehaze == 1u) {
            gain = exp2(-q.kappa * log2(t));
            if (q.fade != 0u) {
                float ratio = y / q.airlightLuminance;
                gain = 1.0f + (gain - 1.0f) * clamp((q.fadeEnd - ratio) / (q.fadeEnd - q.fadeStart), 0.0f, 1.0f);
            }
        } else {
            gain = 1.0f - q.hazeShare * (1.0f - exp2(q.hazePower * log2(t)));
        }
        float dehazed = q.airlightLuminance + (y - q.airlightLuminance) * gain;
        return clamp(log2(max(dehazed, q.hazeGuideFloor)), -40.0f, 40.0f);
    }

    // A side's tone weight: its table from `offset` in `weights` at `x` stops, linear between samples and constant past the ends, as
    // PresenceToneWeights.value reads it.
    static inline float presence_tone_weight(device const float *weights, uint offset, float x, constant PresenceSceneParameters &q) {
        float position = clamp((x - q.weightStart) * q.weightScale, 0.0f, float(q.weightCount - 1));
        uint low = min(uint(position), q.weightCount - 2);
        float a = weights[offset + low], b = weights[offset + low + 1];
        return a + (b - a) * (position - float(low));
    }

    // Clarity's and Texture's gain in stops: k m(L*(base)) (guide - base) for each, the base from its field at the pixel's guide, m from
    // its side's table in `weights`, the sum held to the limit. 0 while both strengths are 0.
    static inline float presence_detail_stops(float guide, float2 uv, constant PresenceSceneParameters &q,
                                              device const float *weights, texture2d<float, access::sample> clarity,
                                              texture2d<float, access::sample> texture) {
        float stops = 0.0f;
        if (q.clarityStrength != 0.0f) {
            float base = tone_base_log2(guide, uv, clarity);
            stops += q.clarityStrength * presence_tone_weight(weights, q.clarityWeights, base + q.weightOffset, q) * (guide - base);
        }
        if (q.textureStrength != 0.0f) {
            float base = tone_base_log2(guide, uv, texture);
            stops += q.textureStrength * presence_tone_weight(weights, q.textureWeights, base + q.weightOffset, q) * (guide - base);
        }
        return clamp(stops, -q.detailLimit, q.detailLimit);
    }

    """
}

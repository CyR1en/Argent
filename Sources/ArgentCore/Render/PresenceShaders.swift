public enum PresenceShaderError: Error, Equatable, CustomStringConvertible {
    case editDidNotApply(function: String, text: String, count: Int)
    case untouchedReads(function: String, count: Int, expected: Int)

    public var description: String {
        switch self {
        case .editDidNotApply(let function, let text, let count):
            return "The function \(function) should have one \"\(text)\" and has \(count)."
        case .untouchedReads(let function, let count, let expected):
            return "The two-input form of \(function) reads the untouched pixel \(count) times, where \(expected) are expected."
        }
    }
}

extension ShaderSource {
    static let sceneArguments = "uv, toneBase, toneTables, manual, presence, presenceWeights, clarityField, textureField, dehazeField"

    static let presenceSceneSignature = """
    constant PresenceSceneParameters &presence [[buffer(8)]], device const float *presenceWeights [[buffer(9)]],
                                texture2d<float, access::sample> clarityField [[texture(10)]],
                                texture2d<float, access::sample> textureField [[texture(11)]],
                                texture2d<float, access::sample> dehazeField [[texture(12)]],
    """

    static let manualSceneOf: String = {
        do { return try twoInputs(manualSceneAt, function: "manual_scene_at", edits: manualSceneOfEdits, untouchedReads: 2) } catch {
            preconditionFailure("\(error)")
        }
    }()

    static let manualSceneOfEdits = [
        ("static inline float3 manual_scene_at(float3 rgb, ", "static inline float3 manual_scene_of(float3 light, float3 rgb, "),
        ("return manual_scene(rgb, p);", "return manual_scene(light, p);"),
        ("if (p.sceneActive == 0) { return rgb; }", "if (p.sceneActive == 0) { return light; }"),
        ("float3 exposed = rgb * p.exposureGain;", "float3 exposed = light * p.exposureGain;"),
        ("float guide = manual_guide(rgb);", "float guide = manual_guide(light), untouched = manual_guide(rgb);"),
        ("tone_base_log2(guide, uv, base)", "tone_base_log2(untouched, uv, base)"),
    ]

    static let manualSceneMaskedOf: String = {
        do {
            return try twoInputs(manualSceneMaskedAt, function: "manual_scene_masked_at", edits: manualSceneMaskedOfEdits, untouchedReads: 3)
        } catch {
            preconditionFailure("\(error)")
        }
    }()

    static let manualSceneMaskedOfEdits = [
        ("static inline float3 manual_scene_masked_at(float3 rgb, ", "static inline float3 manual_scene_masked_of(float3 light, float3 rgb, "),
        ("float3 exposed = rgb * p.exposureGain;", "float3 exposed = light * p.exposureGain;"),
        ("float x = manual_guide(rgb);", "float x = manual_guide(light), untouched = manual_guide(rgb);"),
        ("tone_base_log2(x, uv, base) + p.baseOffset", "tone_base_log2(untouched, uv, base) + p.baseOffset"),
        ("tone_base_log2(x, uv, base) + m.referenceOffset", "tone_base_log2(untouched, uv, base) + m.referenceOffset"),
    ]

    static func twoInputs(_ text: String, function: String, edits: [(String, String)], untouchedReads: Int) throws -> String {
        var derived = text
        for (old, new) in edits {
            let count = derived.components(separatedBy: old).count - 1
            guard count == 1 else { throw PresenceShaderError.editDidNotApply(function: function, text: old, count: count) }
            derived = derived.replacingOccurrences(of: old, with: new)
        }
        let reads = derived.components(separatedBy: "rgb").count - 1
        guard reads == untouchedReads else {
            throw PresenceShaderError.untouchedReads(function: function, count: reads, expected: untouchedReads)
        }
        return derived
    }
}

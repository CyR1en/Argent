import Metal

struct PresenceSceneParameters: Sendable {
    static let bufferIndex = 8
    static let weightsIndex = 9
    static let firstTextureIndex = 10

    var active: UInt32 = 0
    var dehaze: UInt32 = 0
    var airlightR: Float = 0
    var airlightG: Float = 0
    var airlightB: Float = 0
    var airlightLuminance: Float = 1
    var minimumTransmission: Float = 1
    var hazeGuideFloor: Float = 0
    var kappa: Float = 0
    var hazeShare: Float = 0
    var hazePower: Float = 1
    var fade: UInt32 = 0
    var fadeStart: Float = 1
    var fadeEnd: Float = 2
    var clarityStrength: Float = 0
    var clarityWeights: UInt32 = 0
    var textureStrength: Float = 0
    var textureWeights: UInt32 = 0
    var weightCount: UInt32 = 0
    var weightStart: Float = 0
    var weightScale: Float = 0
    var weightOffset: Float = 0
    var detailLimit: Float = 0
}

struct PresencePrintParameters: Sendable {
    typealias Three = (Float, Float, Float)
    typealias Nine = (Float, Float, Float, Float, Float, Float, Float, Float, Float)
    static let bufferIndex = 6

    var active: UInt32 = 0
    var saturation: UInt32 = 0
    var saturationGain: Float = 1
    var lumaR: Float = 0
    var lumaG: Float = 0
    var lumaB: Float = 0
    var vibrance: UInt32 = 0
    var vibranceAmount: Float = 0
    var toProPhoto: Nine = (0, 0, 0, 0, 0, 0, 0, 0, 0)
    var fromProPhoto: Nine = (0, 0, 0, 0, 0, 0, 0, 0, 0)
    var proPhotoToLMS: Nine = (0, 0, 0, 0, 0, 0, 0, 0, 0)
    var oklabA: Three = (0, 0, 0)
    var oklabB: Three = (0, 0, 0)
    var proPhotoLuma: Three = (0, 0, 0)
    var lightnessReference: Float = 0.18
    var saturationKnee: Float = 1
    var gainAmplitude: Float = 0
    var fallOff: Float = 1
    var skinDepth: Float = 0
    var skinCentre: Float = 0
    var skinWidth: Float = 1
    var lightnessCentre: Float = 0
    var lightnessWidth: Float = 1
    var negativeAmount: Float = 0
    var keep: Float = 0
    var keepPower: Float = 1
    var valueAmount: Float = 0
    var valueAlpha: Float = 1
    var valueBeta: Float = 1
    var valueCentre: Float = 0
    var valueWidth: Float = 1

    static let bypass = PresencePrintParameters()

    static func nine(_ m: PresenceConstants.Matrix3) -> Nine {
        (m.r0.x, m.r0.y, m.r0.z, m.r1.x, m.r1.y, m.r1.z, m.r2.x, m.r2.y, m.r2.z)
    }

    static func three(_ v: SIMD3<Float>) -> Three { (v.x, v.y, v.z) }
}

extension ShaderSource {
    static let presenceParameters = """

    struct PresenceSceneParameters {
        uint active;
        uint dehaze;
        float airlightR;
        float airlightG;
        float airlightB;
        float airlightLuminance;
        float minimumTransmission;
        float hazeGuideFloor;
        float kappa;
        float hazeShare;
        float hazePower;
        uint fade;
        float fadeStart;
        float fadeEnd;
        float clarityStrength;
        uint clarityWeights;
        float textureStrength;
        uint textureWeights;
        uint weightCount;
        float weightStart;
        float weightScale;
        float weightOffset;
        float detailLimit;
    };

    struct PresencePrintParameters {
        uint active;
        uint saturation;
        float saturationGain;
        float lumaR;
        float lumaG;
        float lumaB;
        uint vibrance;
        float vibranceAmount;
        float toProPhoto[9];
        float fromProPhoto[9];
        float proPhotoToLMS[9];
        float oklabA[3];
        float oklabB[3];
        float proPhotoLuma[3];
        float lightnessReference;
        float saturationKnee;
        float gainAmplitude;
        float fallOff;
        float skinDepth;
        float skinCentre;
        float skinWidth;
        float lightnessCentre;
        float lightnessWidth;
        float negativeAmount;
        float keep;
        float keepPower;
        float valueAmount;
        float valueAlpha;
        float valueBeta;
        float valueCentre;
        float valueWidth;
    };

    """
}

struct PresenceSceneInputs {
    var parameters = PresenceSceneParameters()
    var weights: MTLBuffer?
    var clarity: MTLTexture?
    var texture: MTLTexture?
    var dehaze: MTLTexture?
    var analysis: PresenceAnalysis?
    var maximumGainStops: Float = 0

    static var bypass: PresenceSceneInputs { PresenceSceneInputs() }

    func bind(to encoder: MTLComputeCommandEncoder, placeholders: ManualSceneInputs.Placeholders) {
        var block = parameters
        encoder.setBytes(&block, length: MemoryLayout<PresenceSceneParameters>.stride, index: PresenceSceneParameters.bufferIndex)
        encoder.setBuffer(weights ?? placeholders.tables, offset: 0, index: PresenceSceneParameters.weightsIndex)
        encoder.setTexture(clarity ?? placeholders.base, index: PresenceSceneParameters.firstTextureIndex)
        encoder.setTexture(texture ?? placeholders.base, index: PresenceSceneParameters.firstTextureIndex + 1)
        encoder.setTexture(dehaze ?? placeholders.base, index: PresenceSceneParameters.firstTextureIndex + 2)
    }
}

struct PresenceRenderInputs {
    var scene = PresenceSceneInputs.bypass
    var print = PresencePrintParameters.bypass

    static var bypass: PresenceRenderInputs { PresenceRenderInputs() }
}

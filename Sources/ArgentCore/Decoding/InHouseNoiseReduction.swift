import Foundation

public enum InHouseNoiseReduction {
    public static let shotNoise: [SIMD3<Float>] = [
        SIMD3(0.7471, 0.6859, 1.0601), SIMD3(0.3388, 0.5192, 0.6986), SIMD3(0.1709, 0.2835, 0.4001),
        SIMD3(0.0859, 0.1466, 0.2066), SIMD3(0.0430, 0.0733, 0.1036), SIMD3(0.0216, 0.0367, 0.0516),
        SIMD3(0.0110, 0.0188, 0.0252),
    ]
    public static let readNoise: [SIMD3<Float>] = [
        SIMD3(0.8289, 1.0270, 1.3196), SIMD3(0.3994, 0.7711, 0.8732), SIMD3(0.2030, 0.4185, 0.4981),
        SIMD3(0.1025, 0.2164, 0.2567), SIMD3(0.0520, 0.1095, 0.1292), SIMD3(0.0269, 0.0544, 0.0646),
        SIMD3(0.0149, 0.0270, 0.0328),
    ]

    /// Apple's decoder scales its effect by the ISO within a tier,
    /// so the strength that matches it changes with the ISO and jumps where the amount does.
    public static let lowTier: [(iso: Float, strength: Float)] = [(100, 0.58), (250, 0.63), (640, 0.66), (1000, 0.66), (1250, 0.66)]
    public static let highTier: [(iso: Float, strength: Float)] = [(1600, 0.73), (3200, 0.73), (6400, 0.77)]
    public static let extremeTier: [(iso: Float, strength: Float)] = [(8000, 1.09), (12800, 1.12), (25600, 1.15), (51200, 1.14), (102400, 1.17)]
    /// Apple's chroma reduction follows
    /// the Exif ISO, not the noise (measured: one frame's noise tagged 800, 1600 and 3200 keeps 23, 8
    /// and 4 percent of its chroma)
    public static let colourByISO: [(iso: Float, strength: Float)] = [(12800, 1.42), (25600, 2.60), (51200, 3.64), (102400, 3.47)]
    /// Apple's chroma reduction depends on content: from ISO 1600 it takes nearly all the
    /// colour noise out of neutral areas and keeps more on coloured ones (Apple's flat-patch a*b* at
    /// 3200 and 6400: 0.19 and 0.18 on neutral synthetic patches, 0.40 and 0.76 on tinted ones)
    public static let neutralGain: Float = 0.5
    public static let neutralWidth: Float = 0.2

    public static let inherit: Float = 1
    public static let inheritColour: Float = 0
    public static let extremeImpulse: Float = 4
    public static let luminanceProfile: [Float] = [1, 1, 1, 1, 1, 1, 1]
    public static let colourProfile: [Float] = [1, 1, 1, 1, 1, 1, 1]
    public static let flatLow: Float = 1.5
    public static let flatHigh: Float = 3
    public static let lift: Float = 2

    public struct Tuning: Sendable, Equatable {
        public var luminanceAmount: Float
        public var colourAmount: Float
        public var luminance: Float
        public var colour: Float
        public var luminanceProfile: [Float]
        public var colourProfile: [Float]
        public var flatLow: Float
        public var flatHigh: Float
        public var lift: Float
        public var impulse: Float
        public var inherit: Float
        public var inheritColour: Float
        public var colourNeutral: Float = 0
        public var colourWidth: Float = 1
        public var shotNoise: [SIMD3<Float>]
        public var readNoise: [SIMD3<Float>]

        public init(luminanceAmount: Float, colourAmount: Float, luminance: Float, colour: Float,
                    luminanceProfile: [Float] = InHouseNoiseReduction.luminanceProfile,
                    colourProfile: [Float] = InHouseNoiseReduction.colourProfile,
                    flatLow: Float = InHouseNoiseReduction.flatLow, flatHigh: Float = InHouseNoiseReduction.flatHigh,
                    lift: Float = InHouseNoiseReduction.lift, impulse: Float = 0,
                    inherit: Float = InHouseNoiseReduction.inherit, inheritColour: Float = InHouseNoiseReduction.inheritColour,
                    shotNoise: [SIMD3<Float>] = InHouseNoiseReduction.shotNoise,
                    readNoise: [SIMD3<Float>] = InHouseNoiseReduction.readNoise) {
            self.luminanceAmount = luminanceAmount
            self.colourAmount = colourAmount
            self.luminance = luminance
            self.colour = colour
            self.luminanceProfile = luminanceProfile
            self.colourProfile = colourProfile
            self.flatLow = flatLow
            self.flatHigh = flatHigh
            self.lift = lift
            self.impulse = impulse
            self.inherit = inherit
            self.inheritColour = inheritColour
            self.shotNoise = shotNoise
            self.readNoise = readNoise
        }
    }

    public static func tuning(luminance: Float, colour: Float, iso: Float?) -> Tuning {
        let tierAmount = NoiseReduction.luminanceAmount(iso: iso)
        let known = iso.flatMap { $0 > 0 ? $0 : nil }
        let table = tierAmount == NoiseReduction.extremeISOLuminance ? extremeTier
            : tierAmount == NoiseReduction.highISOLuminance ? highTier : lowTier
        let atISO = strength(at: known ?? lowTier[0].iso, table)
        let colourAtISO = strength(at: known ?? colourByISO[0].iso, colourByISO)
        var tuning = Tuning(luminanceAmount: luminance, colourAmount: colour,
                            luminance: max(0, atISO * luminance / tierAmount), colour: max(0, colourAtISO * colour / 0.5),
                            impulse: tierAmount == NoiseReduction.extremeISOLuminance && luminance > 0 ? extremeImpulse : 0)
        if tierAmount == NoiseReduction.highISOLuminance || tierAmount == NoiseReduction.extremeISOLuminance {
            tuning.colourNeutral = neutralGain
            tuning.colourWidth = neutralWidth
        }
        return tuning
    }

    static func strength(at iso: Float, _ table: [(iso: Float, strength: Float)]) -> Float {
        guard iso > table[0].iso else { return table[0].strength }
        for (a, b) in zip(table, table.dropFirst()) where iso <= b.iso {
            return a.strength + (b.strength - a.strength) * log2(iso / a.iso) / log2(b.iso / a.iso)
        }
        return table[table.count - 1].strength
    }

    static func colourGain(_ tuning: Tuning) -> BayerDemosaic.ColourGain? {
        tuning.colourNeutral > 0 && tuning.colour > 0 ? BayerDemosaic.ColourGain(neutral: tuning.colourNeutral, width: tuning.colourWidth) : nil
    }

    static func apply(_ tuning: Tuning, noise: SensorNoise, to p: inout BayerDemosaic.Parameters) {
        let scales = [p.scale.0, p.scale.1, p.scale.2, p.scale.3]
        let colours = [p.colour.0, p.colour.1, p.colour.2, p.colour.3]
        func scale(_ colour: UInt32) -> Float { scales[colours.firstIndex(of: colour) ?? 0] }
        let s = (scale(0), scale(1), scale(2))
        p.noiseShot = (s.0 * Float(noise.shot), s.1 * Float(noise.shot), s.2 * Float(noise.shot))
        p.noiseRead = (s.0 * s.0 * Float(noise.read), s.1 * s.1 * Float(noise.read), s.2 * s.2 * Float(noise.read))
        p.flatLow = tuning.flatLow
        p.flatHigh = tuning.flatHigh
        p.impulse = tuning.impulse
        let (a, b) = reference(noise: noise, parameters: p)
        p.liftShot = tuning.lift * tuning.lift * a
        p.liftRead = tuning.lift * tuning.lift * b
    }

    static func reference(noise: SensorNoise, parameters p: BayerDemosaic.Parameters) -> (a: Float, b: Float) {
        let m = p.matrix
        let luma = Rec2020.luma
        let neutral = luma.x * (m.0 + m.1 + m.2) + luma.y * (m.3 + m.4 + m.5) + luma.z * (m.6 + m.7 + m.8)
        let scales = [p.scale.0, p.scale.1, p.scale.2, p.scale.3]
        let colours = [p.colour.0, p.colour.1, p.colour.2, p.colour.3]
        let green = scales[colours.firstIndex(of: 1) ?? 1]
        let k = neutral * green
        return (k * Float(noise.shot), k * k * Float(noise.read))
    }

    static func levels(_ tuning: Tuning, noise: SensorNoise, parameters: BayerDemosaic.Parameters) -> [BayerDemosaic.NoiseLevel]? {
        guard tuning.luminance > 0 || tuning.colour > 0 else { return nil }
        let (a, b) = reference(noise: noise, parameters: parameters)
        let count = min(tuning.luminanceProfile.count, tuning.colourProfile.count, tuning.shotNoise.count, tuning.readNoise.count)
        return (0..<count).map { l in
            let colour = tuning.colour * tuning.colourProfile[l]
            let strength = SIMD3(tuning.luminance * tuning.luminanceProfile[l], colour, colour)
            let squared = strength * strength
            let slope = squared * tuning.shotNoise[l] * tuning.shotNoise[l] * a
            let floor = squared * tuning.readNoise[l] * tuning.readNoise[l] * b
            var level = BayerDemosaic.NoiseLevel()
            level.slope = (slope.x, slope.y, slope.z)
            level.floor = (floor.x, floor.y, floor.z)
            level.liftShot = parameters.liftShot
            level.liftRead = parameters.liftRead
            if l < count - 1 {
                level.inherit = tuning.inherit
                level.inheritColour = tuning.inheritColour
            }
            return level
        }
    }
}

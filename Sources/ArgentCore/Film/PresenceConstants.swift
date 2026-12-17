import Foundation

public struct PresenceConstants: Sendable, Equatable {
    public let version: String
    public let source: String
    public let texture: Texture
    public let clarity: Clarity
    public let dehaze: Dehaze
    public let saturation: Saturation
    public let vibrance: Vibrance
    public let detailLimitStops: Float

    public static let all: [PresenceConstants] = [.v2026_11_11_1, .v2026_11_23_1, .v2026_12_12_1]

    public static func named(_ version: String) -> PresenceConstants? { all.first { $0.version == version } }

    static func required(_ version: String) throws -> PresenceConstants {
        guard let constants = named(version) else { throw ManualDevelopmentError.unsupportedVersion(version) }
        return constants
    }

    public struct Law: Sendable, Equatable {
        public let magnitudes: [Float]
        public let values: [Float]

        public func at(_ value: Float) -> Float {
            let x = abs(value)
            if x <= magnitudes[0] { return values[0] }
            for i in 1..<magnitudes.count where x < magnitudes[i] {
                let slope = (values[i] - values[i - 1]) / (magnitudes[i] - magnitudes[i - 1])
                return values[i - 1] + slope * (x - magnitudes[i - 1])
            }
            return values[values.count - 1]
        }
    }

    public struct ToneWeight: Sendable, Equatable {
        public static let lightness: [Float] = (0...10).map { Float($0 * 10) }
        public let values: [Float]

        public func at(lightness l: Float) -> Float {
            let knots = Self.lightness
            if l <= knots[0] { return values[0] }
            for i in 1..<knots.count where l < knots[i] {
                let slope = (values[i] - values[i - 1]) / (knots[i] - knots[i - 1])
                return values[i - 1] + slope * (l - knots[i - 1])
            }
            return values[values.count - 1]
        }
    }

    public struct DetailSide: Sendable, Equatable {
        public let strength: Law
        public let weight: ToneWeight
    }

    public struct Clarity: Sendable, Equatable {
        public let positiveField: ToneBaseParameters
        public let negativeField: ToneBaseParameters
        public let positive: DetailSide
        public let negative: DetailSide

        public func side(for value: Float) -> DetailSide { value > 0 ? positive : negative }
    }

    public struct Texture: Sendable, Equatable {
        public let radiusFramePixels: Float
        public let epsilon: Float
        public let coefficientRadiusShare: Float
        public let fieldShare: Float
        public let minimumFieldLongSide: Int
        public let positive: DetailSide
        public let negative: DetailSide

        public func side(for value: Float) -> DetailSide { value > 0 ? positive : negative }

        public func field(decodeLongSide: Int, fullLongSide: Int) -> ToneBaseParameters {
            let share = Int((Float(fullLongSide) * fieldShare).rounded(.toNearestOrEven))
            return ToneBaseParameters(radiusFraction: radiusFramePixels / Float(fullLongSide), epsilon: epsilon,
                                      fieldLongSide: min(decodeLongSide, max(minimumFieldLongSide, share)),
                                      coefficientRadiusShare: coefficientRadiusShare)
        }
    }

    public struct Dehaze: Sendable, Equatable {
        public let fieldLongSide: Int
        public let omega: Float
        public let airlightRadius: Float
        public let airlightQuantile: Float
        public let airlightBrightShare: Float
        public let darkRadius: Float
        public let guide: ToneBaseParameters
        public let minimumTransmission: Float
        public let fade: Fade?
        public let kappa: Law
        public let hazeShare: Law
        public let hazePower: Law

        public struct Fade: Sendable, Equatable {
            public let startRatio: Float
            public let endRatio: Float
        }
    }

    public struct Saturation: Sendable, Equatable {
        public let luma: SIMD3<Float>
    }

    public struct Vibrance: Sendable, Equatable {
        public let toProPhoto: Matrix3
        public let fromProPhoto: Matrix3
        public let proPhotoToLMS: Matrix3
        public let oklabA: SIMD3<Float>
        public let oklabB: SIMD3<Float>
        public let proPhotoLuma: SIMD3<Float>
        public let lightnessReference: Float
        public let saturationKnee: Float
        public let positive: Positive
        public let negative: Negative
        public let strengths: [String: Strength]
        public let defaultStrength: Strength
        var negativeLimit: NegativeLimit?

        struct NegativeLimit: Sendable, Equatable {
            let power: Float
            let strengthMultiplier: Float
        }

        public func strength(for stockID: String) -> Strength { strengths[stockID] ?? defaultStrength }

        public struct Positive: Sendable, Equatable {
            public let a1: Float, a2: Float, a3: Float
            public let x0: Float, x0v: Float, minimumFallOff: Float
            public let d: Float, hueCentre: Float, hueWidth: Float
            public let l0: Float, sigma: Float
            public let value: ValueTerm
        }

        public struct Negative: Sendable, Equatable {
            public let c: Float, q: Float, kappa: Float
            public let value: ValueTerm
        }

        public struct ValueTerm: Sendable, Equatable {
            public let b1: Float, b2: Float, alpha: Float, beta: Float, lv: Float, sv: Float
        }

        public struct Strength: Sendable, Equatable {
            public let positive: Float
            public let negative: Float
        }
    }

    public struct Matrix3: Sendable, Equatable {
        public let r0: SIMD3<Float>, r1: SIMD3<Float>, r2: SIMD3<Float>

        public func applied(to v: SIMD3<Float>) -> SIMD3<Float> {
            SIMD3((r0 * v).sum(), (r1 * v).sum(), (r2 * v).sum())
        }
    }
}

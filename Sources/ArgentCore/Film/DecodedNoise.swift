import Foundation

public struct DecodedNoise: Sendable, Equatable {
    public var read: SIMD3<Float>
    public var shot: SIMD3<Float>

    public init(read: SIMD3<Float>, shot: SIMD3<Float>) {
        self.read = read
        self.shot = shot
    }

    public static let clipVarianceShare = SIMD3<Float>(0.5, 0.25, 0.5)

    public static func appleDecode(model: String, iso: Int?, pins: DecodePins?) -> DecodedNoise? {
        guard let iso, iso > 0, let pins, pins.decoderVersion == AppleRawDecoder.pinnedDecoderVersion,
              let body = BodyProfile.named(model), let noise = body.noise,
              let modeName = pins.rawMode, let mode = body.modes.first(where: { $0.name == modeName }),
              [.uncompressed, .losslessBayer].contains(mode.encoding) else { return nil }
        let sensor = noise.sensorNoise(iso: Double(iso))
        let gain = exp2(pins.exposureGainStops + pins.modeExposureStops - ExposureAnchor.gainStops())
        let units = noise.decodedUnitsPerDN * gain
        let share = clipVarianceShare
        return DecodedNoise(read: share * units * units * Float(sensor.read), shot: share * units * Float(sensor.shot))
    }

    static let halfSqrt2: Float = 0.70710678
    static let normalPeak: Float = 0.39894228

    public func sigma(_ t: Float, channel c: Int) -> Float { (read[c] + shot[c] * max(t, 0)).squareRoot() }

    public func lifted(_ t: Float, channel c: Int) -> Float {
        let s = sigma(t, channel: c)
        guard s > 0 else { return max(t, 0) }
        let z = t / s
        return t * 0.5 * (1 + erf(z * Self.halfSqrt2)) + s * exp(-z * z / 2) * Self.normalPeak
    }

    public func unlifted(_ v: SIMD3<Float>) -> SIMD3<Float> {
        var t = v
        for c in 0..<3 {
            let value = v[c]
            guard value > 0, value < 5 * sigma(value, channel: c) else { continue }
            guard value > lifted(0, channel: c) else { t[c] = 0; continue }
            var x = value
            for _ in 0..<12 {
                let s = sigma(x, channel: c), z = x / s
                let cdf = 0.5 * (1 + erf(z * Self.halfSqrt2)), pdf = exp(-z * z / 2) * Self.normalPeak
                let f = x * cdf + s * pdf - value
                let slope = cdf + pdf * shot[c] / (2 * s)
                let next = max(0, x - f / max(slope, 1e-6))
                if abs(next - x) <= 1e-5 * max(value, 1e-6) { x = next; break }
                x = next
            }
            t[c] = x
        }
        return t
    }
}

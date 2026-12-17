import Foundation

public enum MaskFeather {
    public static let sigmaAt100: Float = 0.0025
    public static let exponent: Float = 1
    static let reach: Float = 4
    static let maximumRadius = 1000

    public static func sigma(_ feather: Float) -> Float {
        let f = min(max(feather, SmartSelection.featherRange.lowerBound), SmartSelection.featherRange.upperBound) / 100
        return sigmaAt100 * pow(f, exponent)
    }

    static func weights(sigma: Float) -> [Float] {
        guard sigma >= 0.01 else { return [1] }
        let radius = min(maximumRadius, max(1, Int((Double(reach) * Double(sigma)).rounded(.up))))
        let s = Double(sigma)
        let raw = (0...radius).map { exp(-Double($0 * $0) / (2 * s * s)) }
        let total = raw[0] + 2 * raw.dropFirst().reduce(0, +)
        return raw.map { Float($0 / total) }
    }

    static func texelSigma(_ feather: Float, size: MaskFieldSize) -> SIMD2<Float> {
        sigma(feather) / size.texelToPoint
    }

    public static func blurred(_ values: [Float], width: Int, height: Int, sigmaX: Float, sigmaY: Float) -> [Float] {
        precondition(values.count == width * height, "a plane is width times height values")
        let across = pass(values, width: width, height: height, weights: weights(sigma: sigmaX), vertical: false)
        return pass(across, width: width, height: height, weights: weights(sigma: sigmaY), vertical: true)
    }

    public static func blurred(_ values: [Float], width: Int, height: Int, feather: Float) -> [Float] {
        guard feather > 0 else { return values }
        let s = sigma(feather) * Float(max(width, height))
        return blurred(values, width: width, height: height, sigmaX: s, sigmaY: s)
    }

    private static func pass(_ values: [Float], width: Int, height: Int, weights: [Float], vertical: Bool) -> [Float] {
        guard weights.count > 1 else { return values }
        var out = [Float](repeating: 0, count: values.count)
        values.withUnsafeBufferPointer { v in
            for y in 0..<height {
                for x in 0..<width {
                    var sum = weights[0] * v[y * width + x]
                    for i in 1..<weights.count {
                        let a: Float, b: Float
                        if vertical {
                            a = v[max(y - i, 0) * width + x]; b = v[min(y + i, height - 1) * width + x]
                        } else {
                            a = v[y * width + max(x - i, 0)]; b = v[y * width + min(x + i, width - 1)]
                        }
                        sum += weights[i] * (a + b)
                    }
                    out[y * width + x] = sum
                }
            }
        }
        return out
    }
}

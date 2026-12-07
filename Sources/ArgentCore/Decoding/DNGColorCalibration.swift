import Foundation
import ImageIO
import simd

/// Three-channel DNG 1.7.1 camera calibration, evaluated at Argent's fixed CIE D55 white.
public struct DNGColorCalibration: Sendable {
    public struct Profile: Sendable {
        public let kelvin: Double
        public let colorMatrix: simd_double3x3
        public let cameraCalibration: simd_double3x3
        public let forwardMatrix: simd_double3x3?

        public init(
            kelvin: Double, colorMatrix: simd_double3x3, cameraCalibration: simd_double3x3 = matrix_identity_double3x3,
            forwardMatrix: simd_double3x3? = nil
        ) {
            self.kelvin = kelvin
            self.colorMatrix = colorMatrix
            self.cameraCalibration = cameraCalibration
            self.forwardMatrix = forwardMatrix
        }
    }

    public enum CalibrationError: Error {
        case invalidTag(String)
        case singularMatrix
    }

    public let rawToRec2020: simd_double3x3
    public let cameraNeutral: SIMD3<Double>
    public let secondWeight: Double

    /// Single-precision `rawToRec2020` matrix for GPU/CPU pixel transforms.
    public var rawToRec2020Float: simd_float3x3 {
        simd_float3x3(columns: (
            SIMD3<Float>(Float(rawToRec2020.columns.0.x), Float(rawToRec2020.columns.0.y), Float(rawToRec2020.columns.0.z)),
            SIMD3<Float>(Float(rawToRec2020.columns.1.x), Float(rawToRec2020.columns.1.y), Float(rawToRec2020.columns.1.z)),
            SIMD3<Float>(Float(rawToRec2020.columns.2.x), Float(rawToRec2020.columns.2.y), Float(rawToRec2020.columns.2.z))
        ))
    }

    /// Converts linearized camera-native RGB into D55-pinned scene-linear Rec. 2020.
    public func apply(rawRGB: SIMD3<Float>) -> SIMD3<Float> {
        let v = rawToRec2020 * SIMD3<Double>(Double(rawRGB.x), Double(rawRGB.y), Double(rawRGB.z))
        return SIMD3<Float>(Float(v.x), Float(v.y), Float(v.z))
    }
    public static let d55 = SIMD3<Double>(0.33243 / 0.34744, 1, (1 - 0.33243 - 0.34744) / 0.34744)
    public static let pcs = SIMD3<Double>(0.9642, 1, 0.8249)
    public static let d65 = SIMD3<Double>(0.3127 / 0.3290, 1, (1 - 0.3127 - 0.3290) / 0.3290)
    static let xyzToRec2020 = simd_double3x3(rows: [
        SIMD3(1.716651187971268, -0.355670783776392, -0.253366281373660),
        SIMD3(-0.666684351832489, 1.616481236634939, 0.015768545813911),
        SIMD3(0.017639857445311, -0.042770613257809, 0.942103121235474),
    ])

    static func bradford(from: SIMD3<Double>, to: SIMD3<Double>) -> simd_double3x3 {
        let cone = simd_double3x3(rows: [
            SIMD3(0.8951, 0.2664, -0.1614), SIMD3(-0.7502, 1.7135, 0.0367),
            SIMD3(0.0389, -0.0685, 1.0296),
        ])
        return cone.inverse * simd_double3x3(diagonal: (cone * to) / (cone * from)) * cone
    }

    public init(first: Profile, second: Profile? = nil, analogBalance: SIMD3<Double> = .one) throws {
        let other = second ?? first
        guard
            [first.kelvin, other.kelvin, analogBalance.x, analogBalance.y, analogBalance.z]
                .allSatisfy({ $0.isFinite && $0 > 0 })
        else { throw CalibrationError.invalidTag("illuminant or AnalogBalance") }
        let span = 1 / other.kelvin - 1 / first.kelvin
        let w = span == 0 ? 0 : min(1, max(0, (1 / 5503.0 - 1 / first.kelvin) / span))
        secondWeight = w
        func blend(_ a: simd_double3x3, _ b: simd_double3x3) -> simd_double3x3 { a * (1 - w) + b * w }
        let b = simd_double3x3(diagonal: analogBalance) * blend(first.cameraCalibration, other.cameraCalibration)
        let cm = blend(first.colorMatrix, other.colorMatrix)
        let n = b * cm * Self.d55
        guard abs(b.determinant) > 1e-12, abs(cm.determinant) > 1e-12, n.min() > 0 else {
            throw CalibrationError.singularMatrix
        }
        cameraNeutral = n
        if let a = first.forwardMatrix, let c = other.forwardMatrix {
            let fm = blend(a, c)
            let white = fm * SIMD3<Double>.one
            let ref = b.inverse * n
            guard white.min() > 0, ref.min() > 0 else { throw CalibrationError.singularMatrix }
            // Normalize rounding in the tagged FM so reference-camera white is exactly PCS D50.
            let forward = simd_double3x3(diagonal: Self.pcs / white) * fm
            rawToRec2020 =
                Self.xyzToRec2020 * Self.bradford(from: Self.pcs, to: Self.d65)
                * forward * simd_double3x3(diagonal: 1 / ref) * b.inverse
        } else {
            rawToRec2020 = Self.xyzToRec2020 * Self.bradford(from: Self.d55, to: Self.d65) * (b * cm).inverse
        }
        guard (0..<3).allSatisfy({ i in (0..<3).allSatisfy { rawToRec2020[i][$0].isFinite } }) else {
            throw CalibrationError.singularMatrix
        }
    }

    /// The ImageIO DNG dictionary. Matrix tags contain row-major rationals exposed as numbers.
    public init(contentsOf url: URL) throws {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
            let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any],
            let tags = properties[kCGImagePropertyDNGDictionary as String] as? [String: Any]
        else {
            throw CalibrationError.invalidTag("DNG metadata")
        }
        try self.init(tags: tags)
    }

    public init(tags: [String: Any]) throws {
        func numbers(_ key: String, count: Int) throws -> [Double]? {
            guard let value = tags[key] else { return nil }
            guard let values = value as? [NSNumber], values.count == count,
                values.allSatisfy({ $0.doubleValue.isFinite })
            else { throw CalibrationError.invalidTag(key) }
            return values.map(\.doubleValue)
        }
        func matrix(_ name: String) throws -> simd_double3x3? {
            try numbers(name, count: 9).map { a in
                simd_double3x3(rows: [SIMD3(a[0], a[1], a[2]), SIMD3(a[3], a[4], a[5]), SIMD3(a[6], a[7], a[8])])
            }
        }
        func profile(_ i: Int) throws -> Profile {
            let name = "CalibrationIlluminant\(i)"
            let temperatures = [
                1: 5500.0, 2: 4150, 3: 2850, 4: 5500, 9: 5500, 10: 6500, 11: 7500,
                12: 6400, 13: 5050, 14: 4150, 15: 3525, 17: 2856, 18: 4874,
                19: 6774, 20: 5503, 21: 6504, 22: 7504, 23: 5003, 24: 3200,
            ]
            guard let id = tags[name] as? NSNumber, let kelvin = temperatures[id.intValue],
                let cm = try matrix("ColorMatrix\(i)")
            else { throw CalibrationError.invalidTag(name) }
            let matches =
                (tags["CameraCalibrationSignature"] as? String ?? "")
                == (tags["ProfileCalibrationSignature"] as? String ?? "")
            return try Profile(
                kelvin: kelvin, colorMatrix: cm,
                cameraCalibration: matches
                    ? matrix("CameraCalibration\(i)") ?? matrix_identity_double3x3 : matrix_identity_double3x3,
                forwardMatrix: matrix("ForwardMatrix\(i)"))
        }
        let ab = try numbers("AnalogBalance", count: 3) ?? [1, 1, 1]
        try self.init(
            first: profile(1), second: tags["ColorMatrix2"] == nil ? nil : profile(2), analogBalance: SIMD3(ab))
    }
}

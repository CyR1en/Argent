import Foundation
import Metal

public struct LinearFrame {
    public let image: PooledTexture
    public let decoderVersion: String
    public let scale: Float
    public let pins: DecodePins?
    public let readback: DecodeReadback?
    public let picture: MaskSpace?
    public let lens: ResolvedLensCorrection?

    public init(image: PooledTexture, decoderVersion: String, scale: Float,
                pins: DecodePins? = nil, readback: DecodeReadback? = nil, picture: MaskSpace? = nil,
                lens: ResolvedLensCorrection? = nil) {
        self.image = image
        self.decoderVersion = decoderVersion
        self.scale = scale
        self.pins = pins
        self.readback = readback
        self.picture = picture
        self.lens = lens
    }

    public var texture: MTLTexture { image.texture }
    public var width: Int { image.width }
    public var height: Int { image.height }
}

public struct DecodeOptions: Sendable {
    public var scale: Float = 1.0
    public var maxLongSide: Int? = nil
    public var fillsMaxLongSide = false
    public var lensCorrection = true
    public var luminanceNoiseReduction: Float? = nil
    public var learnedLuminanceNoiseReduction: Float? = nil
    public var colorNoiseReduction: Float = 0.5
    public var appleDecoder: AppleDecoderVersion = .classic
    public var tileSize: Int? = nil
    /// RAW 9's tile budget, expressed as a square side. A full-size develop can render
    /// strips within that pixel budget. The receipt keeps the requested side.
    public var learnedTileSize: Int? = nil

    public init() {}
}

public enum NoiseReduction {
    public static let lowISOLuminance: Float = 0.4
    public static let highISOLuminance: Float = 0.6
    public static let extremeISOLuminance: Float = 0.9

    public static func luminanceAmount(iso: Float?) -> Float {
        guard let iso, iso > 0 else { return lowISOLuminance }
        if iso < 1600 { return lowISOLuminance }
        if iso <= 6400 { return highISOLuminance }
        return extremeISOLuminance
    }

    public static let learnedLuminanceTable: [(iso: Float, amount: Float)] = [
        (640, 0.010000), (800, 0.012408), (1000, 0.023151), (1250, 0.041459), (1600, 0.069141), (2000, 0.099630),
        (2500, 0.134121), (3200, 0.175559), (4000, 0.214731), (5000, 0.254345), (6400, 0.297300), (8000, 0.334094),
        (10000, 0.367767), (12800, 0.400002), (16000, 0.423355), (20000, 0.440026), (25600, 0.449303), (32000, 0.450000),
    ]

    public static func learnedLuminanceAmount(iso: Float?) -> Float {
        let table = learnedLuminanceTable
        guard let first = table.first, let last = table.last else { return 0 }
        guard let iso, iso > first.iso else { return first.amount }
        guard iso < last.iso else { return last.amount }
        let upper = table.firstIndex { $0.iso >= iso }!
        let a = table[upper - 1], b = table[upper]
        let t = log2(iso / a.iso) / log2(b.iso / a.iso)
        return a.amount + (b.amount - a.amount) * t
    }
}

public struct DecodePins: Sendable, Codable, Equatable {
    public struct Chromaticity: Sendable, Codable, Equatable {
        public var x: Double
        public var y: Double

        public init(x: Double, y: Double) {
            self.x = x
            self.y = y
        }
    }

    public static let currentVersion = "2026-10-07-1"

    public var version: String
    public var decoderVersion: String
    public var baselineExposure: Float
    public var shadowBias: Float
    public var sharpness: Float
    public var boost: Float
    public var boostShadow: Float
    public var gamutMapping: Bool
    public var highlightRecovery: Bool
    public var extendedDynamicRange: Float
    public var neutralChromaticity: Chromaticity
    public var moireReduction: Float?
    public var contrast: Float
    public var detail: Float?
    public var anchorDecodedMidTone: Float
    public var anchorVersion: String
    public var exposureGainStops: Float
    public var luminanceNoiseReduction: Float
    public var colorNoiseReduction: Float?
    public var lensCorrection: Bool
    public var scale: Float
    public var draftMode: Bool
    public var rawMode: String?
    public var modeExposureStops: Float
    public var trimColumns: Int
    public var trimRows: Int
    public var tileSize: Int?
    /// `NoiseCeilingRepair` ran: true on every lossless M and S decode since 2026-12-22, absent on the rest.
    public var repairsNoiseCeiling: Bool?

    /// Whether a decode made now would have the same pixels. Before the repair, bright flat areas of a lossless M or S
    /// raw came out as one gray and dark edges beside blown ones black.
    public var isCurrent: Bool {
        version == Self.currentVersion
            && (repairsNoiseCeiling == true || !BodyProfile.all.contains { body in
                body.modes.contains { $0.name == rawMode && $0.encoding == .losslessYCbCr }
            })
    }

    public init(version: String, decoderVersion: String, baselineExposure: Float, shadowBias: Float, sharpness: Float,
                boost: Float, boostShadow: Float, gamutMapping: Bool, highlightRecovery: Bool,
                extendedDynamicRange: Float, neutralChromaticity: Chromaticity, moireReduction: Float?,
                contrast: Float, detail: Float?, anchorDecodedMidTone: Float, anchorVersion: String,
                exposureGainStops: Float, luminanceNoiseReduction: Float, colorNoiseReduction: Float?,
                lensCorrection: Bool, scale: Float, draftMode: Bool, rawMode: String? = nil,
                modeExposureStops: Float = 0, trimColumns: Int = 0, trimRows: Int = 0, tileSize: Int? = nil,
                repairsNoiseCeiling: Bool? = nil) {
        self.version = version
        self.decoderVersion = decoderVersion
        self.baselineExposure = baselineExposure
        self.shadowBias = shadowBias
        self.sharpness = sharpness
        self.boost = boost
        self.boostShadow = boostShadow
        self.gamutMapping = gamutMapping
        self.highlightRecovery = highlightRecovery
        self.extendedDynamicRange = extendedDynamicRange
        self.neutralChromaticity = neutralChromaticity
        self.moireReduction = moireReduction
        self.contrast = contrast
        self.detail = detail
        self.anchorDecodedMidTone = anchorDecodedMidTone
        self.anchorVersion = anchorVersion
        self.exposureGainStops = exposureGainStops
        self.luminanceNoiseReduction = luminanceNoiseReduction
        self.colorNoiseReduction = colorNoiseReduction
        self.lensCorrection = lensCorrection
        self.scale = scale
        self.draftMode = draftMode
        self.rawMode = rawMode
        self.modeExposureStops = modeExposureStops
        self.trimColumns = trimColumns
        self.trimRows = trimRows
        self.tileSize = tileSize
        self.repairsNoiseCeiling = repairsNoiseCeiling
    }
}

public struct DecodeReadback: Sendable, Codable, Equatable {
    public var asShotTemperature: Float
    public var asShotTint: Float
    public var neutralTemperature: Float
    public var neutralTint: Float

    public init(asShotTemperature: Float, asShotTint: Float, neutralTemperature: Float, neutralTint: Float) {
        self.asShotTemperature = asShotTemperature
        self.asShotTint = asShotTint
        self.neutralTemperature = neutralTemperature
        self.neutralTint = neutralTint
    }
}

public enum DecodeError: Error, CustomStringConvertible {
    case unsupportedFile(URL)
    case noOutput(URL)
    case emptyImage(URL, nativeSize: CGSize)
    case stopped(URL)
    case versionUnsupported(URL, version: String)
    case unreadable(URL, String)

    public var description: String {
        switch self {
        case .unsupportedFile(let url):
            return "The decoder could not open \(url.lastPathComponent)."
        case .noOutput(let url):
            return "The decoder produced no image for \(url.lastPathComponent)."
        case .emptyImage(let url, let size):
            return "The decoder opened \(url.lastPathComponent) but decoded nothing (native size \(Int(size.width))x\(Int(size.height))). The file is probably corrupt or not a supported raw."
        case .stopped(let url):
            return "The decode of \(url.lastPathComponent) was stopped."
        case .versionUnsupported(let url, let version):
            return "Apple's decoder offers no version \(version) for \(url.lastPathComponent)."
        case .unreadable(let url, let why):
            return "Could not read \(url.lastPathComponent): \(why)."
        }
    }
}

public protocol RawDecoder {
    func decode(_ url: URL, options: DecodeOptions) throws -> LinearFrame
}

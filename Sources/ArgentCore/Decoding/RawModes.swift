import Foundation

public struct RawMode: Sendable, Equatable {
    public var name: String
    public var encoding: ARWLayout.Encoding
    public var cropSize: ARWLayout.Size?
    public var exposureStops: Float
    public var decoderCropOrigin: ARWLayout.Point?
    public var learned: Bool
    public var clip: Float?

    public init(name: String, encoding: ARWLayout.Encoding, cropSize: ARWLayout.Size? = nil,
                exposureStops: Float = 0, decoderCropOrigin: ARWLayout.Point? = nil, learned: Bool = false,
                clip: Float? = nil) {
        self.name = name
        self.encoding = encoding
        self.cropSize = cropSize
        self.exposureStops = exposureStops
        self.decoderCropOrigin = decoderCropOrigin
        self.learned = learned
        self.clip = clip
    }

    public func trim(for layout: ARWLayout, scale: Float) -> (columns: Int, rows: Int) {
        guard let origin = decoderCropOrigin, let valid = layout.validSize else { return (0, 0) }
        let overrunX = origin.x + layout.cropSize.width - valid.width
        let overrunY = origin.y + layout.cropSize.height - valid.height
        guard overrunX > 0 || overrunY > 0 else { return (0, 0) }
        var columns = Int((Float(max(0, overrunX)) * scale).rounded(.up)) + Self.spill.columns
        var rows = Int((Float(max(0, overrunY)) * scale).rounded(.up)) + Self.spill.rows

        let unit = Self.aspectUnit(layout.cropSize)
        if unit.x <= 16, unit.y <= 16 {
            let k = max((columns + unit.x - 1) / unit.x, (rows + unit.y - 1) / unit.y)
            columns = k * unit.x
            rows = k * unit.y
        }
        return (columns, rows)
    }

    public static let spill = (columns: 4, rows: 2)

    public static let scaledSpillReach = 3.0

    public struct FilledPicture: Sendable, Equatable {
        public var scale: Float
        public var width: Int
        public var height: Int
        public var bottom: Int
        public var rowPhase: Double
        public var cleanWidth: Int
        public var cleanBottom: Int

        public init(scale: Float, width: Int, height: Int, bottom: Int, rowPhase: Double, cleanWidth: Int, cleanBottom: Int) {
            self.scale = scale
            self.width = width
            self.height = height
            self.bottom = bottom
            self.rowPhase = rowPhase
            self.cleanWidth = cleanWidth
            self.cleanBottom = cleanBottom
        }
    }

    public func filled(for layout: ARWLayout, longSide: Int) -> FilledPicture? {
        let full = trim(for: layout, scale: 1)
        guard full.columns > 0 || full.rows > 0, let origin = decoderCropOrigin, let valid = layout.validSize else {
            return nil
        }
        let kept = (width: layout.cropSize.width - full.columns, height: layout.cropSize.height - full.rows)
        let long = max(kept.width, kept.height)
        guard longSide < long else {
            return FilledPicture(scale: 1, width: kept.width, height: kept.height, bottom: full.rows, rowPhase: 0,
                                 cleanWidth: kept.width, cleanBottom: full.rows)
        }
        let scale = Float(max(1, longSide)) / Float(long)
        let s = Double(scale)
        let width = Int((Double(kept.width) * s).rounded()), height = Int((Double(kept.height) * s).rounded())
        let lowerEdge = Double(full.rows) * s + (Double(kept.height) * s - Double(height)) / 2
        let bottom = Int(lowerEdge.rounded())
        let overrunX = origin.x + layout.cropSize.width - valid.width
        let overrunY = origin.y + layout.cropSize.height - valid.height
        var cleanWidth = Int.max, cleanBottom = 0
        if overrunX > 0 {
            cleanWidth = Int((Double(layout.cropSize.width - overrunX) * s - Self.scaledSpillReach).rounded(.down))
        }
        if overrunY > 0 { cleanBottom = Int((Double(overrunY) * s + Self.scaledSpillReach).rounded(.up)) }
        return FilledPicture(scale: scale, width: width, height: height, bottom: bottom, rowPhase: lowerEdge - Double(bottom),
                             cleanWidth: max(1, cleanWidth), cleanBottom: min(cleanBottom, bottom + height - 1))
    }

    static func aspectUnit(_ size: ARWLayout.Size) -> (x: Int, y: Int) {
        var a = size.width, b = size.height
        while b != 0 { (a, b) = (b, a % b) }
        guard a > 0 else { return (Int.max, Int.max) }
        return (size.width / a, size.height / a)
    }
}

public struct BodyProfile: Sendable {
    public var model: String
    public var modes: [RawMode]
    public var noise: BodyNoise?

    public init(model: String, modes: [RawMode], noise: BodyNoise? = nil) {
        self.model = model
        self.modes = modes
        self.noise = noise
    }

    public func mode(for layout: ARWLayout) -> RawMode? {
        modes.first { $0.encoding == layout.encoding && ($0.cropSize == nil || $0.cropSize == layout.cropSize) }
    }

    public func clip(for layout: ARWLayout, iso: Double?) -> Float? {
        guard let clip = mode(for: layout)?.clip else { return nil }
        let lowISOStops = ExposureAnchor.gainStops(iso: iso.map(Float.init)) - ExposureAnchor.gainStops()
        return clip * exp2(lowISOStops)
    }

    public static func named(_ model: String) -> BodyProfile? {
        all.first { $0.model == model }
    }

    public static let all: [BodyProfile] = [a7IV]

    public static let a7IV = BodyProfile(model: "ILCE-7M4", modes: [
        RawMode(name: "uncompressed", encoding: .uncompressed, learned: true, clip: 2.26),
        RawMode(name: "compressed", encoding: .compressed, learned: true, clip: 2.26),
        RawMode(name: "lossless L", encoding: .losslessBayer, learned: true, clip: 2.26),
        RawMode(name: "lossless M", encoding: .losslessYCbCr, cropSize: .init(width: 4608, height: 3072),
                exposureStops: -0.26, decoderCropOrigin: .init(x: 4, y: 4), clip: 2.121),
        RawMode(name: "lossless S", encoding: .losslessYCbCr, cropSize: .init(width: 3504, height: 2336),
                exposureStops: -0.27, decoderCropOrigin: .init(x: 32, y: 22), clip: 2.109),
    ], noise: BodyNoise(
        shotAtISO100: 100 / 411.3,
        readLog2Electrons: [
            (100, 2.20), (200, 2.04), (320, 1.87), (400, 0.43), (800, 0.40), (1600, 0.40), (3200, 0.32),
            (6400, 0.29), (12800, 0.18), (25600, 0.15), (51200, 0.07),
        ],
        highGainISO: 400, unityGainISO: 411.3,
        decodedUnitsPerDN: SIMD3(3.5237e-4, 1.4227e-4, 2.2966e-4)))
}

/// For the a7 IV: `readLog2Electrons` is PhotonsToPhotos' published input-referred
/// read noise of the ILCE-7M4 (https://www.photonstophotos.net/Charts/RN_e.htm, read 2026-10-07;
/// reported), in digital numbers through that chart's unity gain at ISO 411 (its `unityEv` of
/// 7.04), with the switch to the high conversion gain at ISO 400 a step; `shotAtISO100` is the same
/// unity gain's conversion gain, 100 / 411.3 digital numbers an electron, proportional to the ISO
/// (the chart's full well, 65,432 electrons, is the clip at 0.2426).
public struct BodyNoise: Sendable {
    public var shotAtISO100: Double
    public var readLog2Electrons: [(iso: Double, log2e: Double)]
    public var highGainISO: Double
    public var unityGainISO: Double
    public var decodedUnitsPerDN: SIMD3<Float>

    public init(shotAtISO100: Double, readLog2Electrons: [(iso: Double, log2e: Double)], highGainISO: Double,
                unityGainISO: Double, decodedUnitsPerDN: SIMD3<Float>) {
        self.shotAtISO100 = shotAtISO100
        self.readLog2Electrons = readLog2Electrons
        self.highGainISO = highGainISO
        self.unityGainISO = unityGainISO
        self.decodedUnitsPerDN = decodedUnitsPerDN
    }

    public func sensorNoise(iso: Double) -> SensorNoise {
        let gainISO = max(iso, readLog2Electrons.first?.iso ?? iso)
        return SensorNoise(shot: shotAtISO100 * gainISO / 100, read: read(iso: gainISO))
    }

    public func read(iso: Double) -> Double {
        let table = readLog2Electrons
        guard let first = table.first, let last = table.last else { return 0 }
        var log2e = last.log2e
        if iso <= first.iso {
            log2e = first.log2e
        } else if let index = table.indices.dropFirst().first(where: { iso <= table[$0].iso }) {
            let a = table[index - 1], b = table[index]
            if a.iso < highGainISO, b.iso >= highGainISO {
                log2e = iso < highGainISO ? a.log2e : b.log2e
            } else {
                log2e = a.log2e + (b.log2e - a.log2e) * log2(iso / a.iso) / log2(b.iso / a.iso)
            }
        }
        let electrons = exp2(log2e), gain = iso / unityGainISO
        return electrons * electrons * gain * gain
    }
}

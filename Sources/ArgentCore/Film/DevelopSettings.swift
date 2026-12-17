import Foundation

public struct DevelopSettings: Sendable, Equatable, Hashable {
    public var ratedAt: Float?
    public var labBalance: SIMD3<Float>
    public var printExposure: Float
    public var grain: Float
    public var grainSeed: UInt32
    public var halation: Bool
    public var halationAmount: Float
    public var sharpen: Bool
    public var manual: ManualRenderSettings
    public var tone: PrintTone
    public var autoPresence: AutoPresence
    public var monochromeFilter: MonochromeFilter
    public var paperGrade: PaperGrade
    public var processID: String? = nil
    public var printMediumID: String? = nil
    public var filmFormat: FilmFormat = .mm35
    public var captureIlluminantID: String? = nil
    public var spatialOptics: Bool = false
    public var outputGamut: OutputGamut = .clip

    public init(ratedAt: Float? = nil, labBalance: SIMD3<Float> = .zero, printExposure: Float = 0,
                grain: Float = 0, grainSeed: UInt32 = 0, halation: Bool = false, halationAmount: Float = 1,
                sharpen: Bool = false, manual: ManualRenderSettings = .identity, tone: PrintTone = .identity,
                autoPresence: AutoPresence = .identity,
                monochromeFilter: MonochromeFilter = .none, paperGrade: PaperGrade = .normal) {
        self.halation = halation
        self.halationAmount = halationAmount
        self.sharpen = sharpen
        self.ratedAt = ratedAt
        self.labBalance = labBalance
        self.printExposure = printExposure
        self.grain = grain
        self.grainSeed = grainSeed
        self.manual = manual
        self.tone = tone
        self.autoPresence = autoPresence
        self.monochromeFilter = monochromeFilter
        self.paperGrade = paperGrade
    }

    public var lens: LensSettings { manual.adjustments.lens }
    public var geometry: GeometrySettings { manual.adjustments.geometry }

    public var choosesFilmLook: Bool {
        processID != nil || printMediumID != nil || filmFormat != .mm35 || captureIlluminantID != nil || spatialOptics
    }

    public var effectivePresence: Presence {
        autoPresence.isActive ? autoPresence.presence.combined(with: manual.adjustments.presence)
            : manual.adjustments.presence
    }

    public var presenceReferenceStops: Float {
        manual.adjustments.settingGeometry(.identity).isIdentity ? autoPresence.referenceStops : manual.referenceStops
    }

    public func exposureStops(boxSpeed: Float) -> Float {
        guard let ratedAt, ratedAt > 0, boxSpeed > 0 else { return 0 }
        return log2(boxSpeed / ratedAt)
    }

    public func printOffset(_ map: PrintExposureMap) -> SIMD3<Float> {
        map.offset(stops: SIMD3<Float>(repeating: printExposure) + labBalance)
    }

    public func printOffset(for stock: Stock) -> SIMD3<Float> {
        printOffset(stock.printExposureMap)
    }
}

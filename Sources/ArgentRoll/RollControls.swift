import ArgentCore
import Foundation
import simd

/// A roll's two controls besides the stock, in the spec's positions, and what they mean to the
/// render graph for a given stock.
public struct RollControls: Sendable, Equatable, Hashable, Codable {
    /// Stops of exposure the negative gets relative to box speed. Rated at half the box speed
    /// is one stop over: the photographer metered as if the film were slower.
    public enum RatedAt: Int, Sendable, CaseIterable, Codable {
        case boxSpeed = 0
        case oneStopOver = 1
        case oneStopUnder = -1
        case twoStopsUnder = -2

        public var stops: Int { rawValue }

        /// The speed this position rates a stock of `boxSpeed` at.
        public func iso(boxSpeed: Float) -> Int { Int((boxSpeed * exp2(-Float(rawValue))).rounded()) }

        public var title: String {
            switch self {
            case .boxSpeed: return "Box speed"
            case .oneStopOver: return "One stop over"
            case .oneStopUnder: return "One stop under"
            case .twoStopsUnder: return "Two stops under"
            }
        }
    }

    public enum LabBalance: String, Sendable, CaseIterable, Codable {
        /// Auto lab balance: each cluster of the roll is filtered to take out a share of its
        /// cast (`AutoBalance`).
        case auto
        case autoSceneColor
        case autoCommonPrint
        case autoMaterialPrint
        /// The daylight reference: a daylight gray prints gray, and other light keeps its cast.
        case neutral
        case warm
        case cool

        public var title: String {
            if self == .autoSceneColor { return "Auto · Scene Color" }
            if self == .autoCommonPrint { return "Auto · Common Print" }
            if self == .autoMaterialPrint { return "Auto · Material Print" }
            return rawValue.prefix(1).uppercased() + rawValue.dropFirst()
        }

        package var matchesScenes: Bool { self == .autoSceneColor || usesCommonPrint }

        package var usesCommonPrint: Bool { self == .autoCommonPrint || self == .autoMaterialPrint }

        package var base: Self { matchesScenes ? .auto : self }

        package static func choices(roll: Bool, current: Self, rollBalance: Self? = nil,
                                    commonPrint: Bool = false, materialPrint: Bool = false) -> [Self] {
            allCases.filter { choice in
                if choice == current || choice == rollBalance { return true }
                if choice == .autoMaterialPrint { return roll && materialPrint }
                if choice == .autoCommonPrint { return roll && commonPrint }
                return roll || !choice.matchesScenes
            }
        }

        /// Print exposure per channel in stops of paper exposure, red, green, blue.
        ///
        /// Warm and Cool move the print as a light 20 mired warmer or cooler would, one Wratten
        /// 81A or 82A (spec): the M1 white-balance spike measured 1.24 stops of red against blue
        /// for 130 mired through the D55 pin, and a negative's gamma of about 0.65 carries a scene
        /// stop into 0.65 of a paper stop, so 20 mired is about 0.124 paper stops of red against
        /// blue, split evenly (inference), to be judged on real rolls.
        public static let stepPaperStops: Float = 0.062

        public var printBalance: SIMD3<Float> {
            let step = Self.stepPaperStops
            switch self {
            case .auto, .autoSceneColor, .autoCommonPrint, .autoMaterialPrint, .neutral: return .zero
            case .warm: return SIMD3(step, 0, -step)
            case .cool: return SIMD3(-step, 0, step)
            }
        }
    }

    public var ratedAt: RatedAt
    public var labBalance: LabBalance
    public var monochromeFilter: MonochromeFilter?
    public var paperGrade: PaperGrade?
    /// The roll's schema 3 film look, one choice for the whole roll ("one roll, one look"): a process variant of the
    /// stock (`Stock.processVariants`), `nil` for its own development.
    public var processID: String? = nil
    /// A print medium variant (`Stock.printVariants`), `nil` for the stock's own print.
    public var printMediumID: String? = nil
    /// The film gate the roll is printed from, which sets the film-plane scale of structural grain, layer-space
    /// halation and emulsion optics.
    public var filmFormat: FilmFormat = .mm35
    /// A capture-light transform from the stock's `captureResponse`, `nil` for the stock's native light.
    public var captureIlluminantID: String? = nil
    /// Datasheet emulsion optics, where the stock has them (`Stock.optics`).
    public var spatialOptics: Bool = false

    public init(ratedAt: RatedAt = .boxSpeed, labBalance: LabBalance = .auto,
                monochromeFilter: MonochromeFilter? = nil, paperGrade: PaperGrade? = nil,
                processID: String? = nil, printMediumID: String? = nil, filmFormat: FilmFormat = .mm35,
                captureIlluminantID: String? = nil, spatialOptics: Bool = false) {
        self.ratedAt = ratedAt
        self.labBalance = labBalance
        self.monochromeFilter = monochromeFilter
        self.paperGrade = paperGrade
        self.processID = processID
        self.printMediumID = printMediumID
        self.filmFormat = filmFormat
        self.captureIlluminantID = captureIlluminantID
        self.spatialOptics = spatialOptics
    }

    private enum CodingKeys: String, CodingKey {
        case ratedAt, labBalance, monochromeFilter, paperGrade
        case processID, printMediumID, filmFormat, captureIlluminantID, spatialOptics
    }

    /// Controls written before the film look existed read as the stock's own process and print, on 35 mm, at its native
    /// light, without optics.
    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        ratedAt = try values.decode(RatedAt.self, forKey: .ratedAt)
        labBalance = try values.decode(LabBalance.self, forKey: .labBalance)
        monochromeFilter = try values.decodeIfPresent(MonochromeFilter.self, forKey: .monochromeFilter)
        paperGrade = try values.decodeIfPresent(PaperGrade.self, forKey: .paperGrade)
        processID = try values.decodeIfPresent(String.self, forKey: .processID)
        printMediumID = try values.decodeIfPresent(String.self, forKey: .printMediumID)
        filmFormat = try values.decodeIfPresent(FilmFormat.self, forKey: .filmFormat) ?? .mm35
        captureIlluminantID = try values.decodeIfPresent(String.self, forKey: .captureIlluminantID)
        spatialOptics = try values.decodeIfPresent(Bool.self, forKey: .spatialOptics) ?? false
    }

    /// Each film look choice only where it is not the default, so controls without one keep the bytes they had before it
    /// existed: in a recipe, a saved roll look and the agent's look revision.
    public func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(ratedAt, forKey: .ratedAt)
        try values.encode(labBalance, forKey: .labBalance)
        try values.encodeIfPresent(monochromeFilter, forKey: .monochromeFilter)
        try values.encodeIfPresent(paperGrade, forKey: .paperGrade)
        try values.encodeIfPresent(processID, forKey: .processID)
        try values.encodeIfPresent(printMediumID, forKey: .printMediumID)
        if filmFormat != .mm35 { try values.encode(filmFormat, forKey: .filmFormat) }
        try values.encodeIfPresent(captureIlluminantID, forKey: .captureIlluminantID)
        if spatialOptics { try values.encode(spatialOptics, forKey: .spatialOptics) }
    }

    /// The render settings for `stock`, for a frame whose light auto development measured as
    /// `analysis` (`nil` before it is measured).
    ///
    /// Rated at moves the exposure the negative gets. A lab printing a roll rated off box
    /// speed prints it back to a normal density, so the print exposure is set per channel to
    /// put a metered mid-gray where it lands at box speed: the frame keeps its brightness and
    /// colour, and what changes is the film's response around it, highlights compressing on
    /// the shoulder when over and, when under, shadows flattening in the toe on a floor the print
    /// lifts with them: L* 14 or so at two under against 5 at box speed
    /// (docs/research/auto/balance-research.md, section 4). Auto print exposure
    /// does the same for the frame's own level: the level it measured is printed as a metered
    /// gray would be, within `AutoPrint`'s bounds, on top of the rating.
    public func settings(for stock: Stock, analysis: ExposureAnalysis?) -> DevelopSettings {
        settings(for: stock, aim: AutoPrint.aim(analysis))
    }

    /// The render settings for `stock` with the print following `aim`: a frame's bounded
    /// level and its cast, or both after roll smoothing.
    ///
    /// With Lab balance on Auto the print brings a gray carrying a corrected share of the
    /// frame's cast (`AutoBalance.correction`) back to neutral density, as a lab's filtration
    /// does; Neutral prints the daylight reference, and Warm and Cool are a fixed step from it.
    public func settings(for stock: Stock, aim: PrintAim = PrintAim()) -> DevelopSettings {
        settings(for: stock, aim: aim, stockDigest: nil)
    }

    package var base: Self {
        var controls = self
        controls.labBalance = labBalance.base
        return controls
    }

    func settings(for stock: Stock, digest: String, aim: PrintAim) -> DevelopSettings {
        settings(for: stock, aim: aim, stockDigest: digest)
    }

    /// Every resolver reads the stock through the roll's film look: the choices `stock` offers (`filmLook(for:)`), with
    /// the gray compensation and filtration measured on the process and print they resolve to (`resolvedStock(_:)`), at
    /// the capture light they name. A schema 1 or 2 stock offers none, so it resolves exactly as it always did.
    func settings(for stock: Stock, aim: PrintAim, stockDigest: String? = nil) -> DevelopSettings {
        let look = filmLook(for: stock)
        let film = look.resolvedStock(stock)
        let light = look.captureIlluminantID
        let ratedISO = stock.boxSpeed * exp2(-Float(ratedAt.stops))
        if stock.monochrome != nil { return look.monochromeSettings(film: film, ratedISO: ratedISO, aim: aim) }
        let stockReference = Self.referenceCast(for: film, captureIlluminantID: light)
        let rawFiltration: SIMD3<Float>
        if labBalance.base == .auto || labBalance == .warm || labBalance == .cool {
            rawFiltration = NeutralAuto.isNeutral(stock)
                ? NeutralAuto.whiteBalanceCorrection(for: aim.cast, indoor: aim.indoorBalance)
                : stockReference + AutoBalance.correction(for: aim.cast - stockReference, indoor: aim.indoorBalance)
        } else {
            rawFiltration = stockReference
        }
        let filtration: SIMD3<Float>
        if labBalance.base == .auto || labBalance == .warm || labBalance == .cool, !NeutralAuto.isNeutral(stock) {
            filtration = Self.stockSafeFiltration(stock: film, baseLevel: Float(ratedAt.stops) + aim.level,
                                                  rawFiltration: rawFiltration, stockReference: stockReference,
                                                  sceneCast: aim.cast, captureIlluminantID: light)
        } else {
            filtration = AutoBalance.luminanceNormalized(rawFiltration)
        }
        return look.resolveDevelopSettings(stock: film, ratedISO: ratedISO, aim: aim, filtration: filtration,
                                           stockDigest: stockDigest, installed: stock)
    }

    func legacy2026_12_05_1Settings(for stock: Stock, aim: PrintAim, stockDigest: String? = nil) -> DevelopSettings {
        let look = filmLook(for: stock)
        let film = look.resolvedStock(stock)
        let ratedISO = stock.boxSpeed * exp2(-Float(ratedAt.stops))
        if stock.monochrome != nil { return look.monochromeSettings(film: film, ratedISO: ratedISO, aim: aim) }
        let stockReference = Self.referenceCast(for: film, captureIlluminantID: look.captureIlluminantID)
        let rawFiltration: SIMD3<Float>
        if labBalance.base == .auto || labBalance == .warm || labBalance == .cool {
            rawFiltration = NeutralAuto.isNeutral(stock)
                ? NeutralAuto.legacy2026_12_05_1WhiteBalanceCorrection(for: aim.cast, indoor: aim.indoorBalance)
                : stockReference + AutoBalance.legacy2026_12_05_1Correction(for: aim.cast - stockReference, indoor: aim.indoorBalance)
        } else {
            rawFiltration = stockReference
        }
        let filtration = AutoBalance.luminanceNormalized(rawFiltration)
        return look.resolveDevelopSettings(stock: film, ratedISO: ratedISO, aim: aim, filtration: filtration,
                                           stockDigest: stockDigest, installed: stock)
    }

    func legacySettings(for stock: Stock, aim: PrintAim, stockDigest: String? = nil,
                        neutralCorrection: (SIMD3<Float>) -> SIMD3<Float>) -> DevelopSettings {
        let look = filmLook(for: stock)
        let film = look.resolvedStock(stock)
        let ratedISO = stock.boxSpeed * exp2(-Float(ratedAt.stops))
        if stock.monochrome != nil { return look.monochromeSettings(film: film, ratedISO: ratedISO, aim: aim) }
        let filtration: SIMD3<Float>
        if labBalance.base == .auto {
            filtration = NeutralAuto.isNeutral(stock)
                ? neutralCorrection(aim.cast)
                : AutoBalance.legacyCorrection(for: aim.cast)
        } else {
            filtration = .zero
        }
        return look.resolveDevelopSettings(stock: film, ratedISO: ratedISO, aim: aim, filtration: filtration,
                                           stockDigest: stockDigest, installed: stock)
    }

    /// A monochrome stock's settings: a neutral gray compensated through `film`, and the film look.
    private func monochromeSettings(film: Stock, ratedISO: Float, aim: PrintAim) -> DevelopSettings {
        let stops = SIMD3<Float>(repeating: Float(ratedAt.stops) + aim.level)
        var settings = DevelopSettings(ratedAt: ratedAt == .boxSpeed ? nil : ratedISO,
                                       labBalance: Self.grayCompensation(film, exposureStops: stops,
                                                                         captureIlluminantID: captureIlluminantID),
                                       tone: aim.tone, monochromeFilter: monochromeFilter ?? .none,
                                       paperGrade: paperGrade ?? .normal)
        applyFilmLook(to: &settings)
        return settings
    }

    /// `stock` is the film the look resolves to and `installed` the stock as installed, whose own digest (`stockDigest`,
    /// hashed only when a scene-color residual or a common print asks for it) those record.
    private func resolveDevelopSettings(stock: Stock, ratedISO: Float, aim: PrintAim, filtration: SIMD3<Float>,
                                        stockDigest: String?, installed: Stock) -> DevelopSettings {
        let exposure = SIMD3<Float>(repeating: Float(ratedAt.stops) + aim.level) + filtration
        let balance = labBalance.printBalance
            + Self.grayCompensation(stock, exposureStops: exposure, captureIlluminantID: captureIlluminantID)
        let residual = aim.sceneColor.flatMap { residual in
            labBalance == .autoSceneColor && ratedAt == residual.ratedAt
                && residual.stockDigest == (stockDigest ?? installed.digest) ? residual : nil
        }
        var settings = DevelopSettings(ratedAt: ratedAt == .boxSpeed ? nil : ratedISO,
                                       labBalance: residual.map { balance + $0.paperStops } ?? balance,
                                       tone: aim.tone)
        settings.localPrintCast = residual?.localPrintCast
        if let common = aim.commonPrint, labBalance.usesCommonPrint, ratedAt == common.rating,
           common.stockDigest == (stockDigest ?? installed.digest) {
            settings.commonPrintDetail = CommonPrintDetail(labBalance: settings.labBalance, tone: settings.tone)
            if labBalance == .autoMaterialPrint { settings.materialPrint = common.material }
            settings.labBalance = common.labBalance
            settings.tone = common.tone
            settings.sceneInputStops = common.inputStops == 0 ? nil : common.inputStops
        }
        applyFilmLook(to: &settings)
        return settings
    }

    /// The render settings for `stock` with the print following `level` alone.
    public func settings(for stock: Stock, level: Float) -> DevelopSettings {
        settings(for: stock, aim: PrintAim(level: level))
    }

    /// Print exposure per channel, in paper stops, that brings a gray whose red, green and blue
    /// were each exposed `exposureStops` off a metered mid-gray back to a neutral mid-gray's dye
    /// amounts at box speed.
    public static func grayCompensation(_ stock: Stock, exposureStops: SIMD3<Float>) -> SIMD3<Float> {
        grayCompensation(stock, exposureStops: exposureStops, captureIlluminantID: nil)
    }

    /// `grayCompensation(_:exposureStops:)` at the capture light `captureIlluminantID` names (`nil` for the stock's
    /// native light).
    ///
    /// A schema 1 or 2 (`sceneLog`) stock reads the gray through its legacy `[0, 1]` encoding, from the daylight
    /// reference mid-gray, as it always did. A schema 3 `layerLog` stock reads it as the Negative pass does: the gray
    /// through the stock's exposure transform and soft floor, addressed once at raw `log2(max(E, f0) / g)` on the LUT's
    /// own domain, never through the legacy encoding; and its reference is the layer-neutral gray, `E = (g, g, g)`, at
    /// box speed. A native-reference tungsten stock's 3200 K gray already exposes its layers there, so the D55-only offset
    /// a `sceneLog` tungsten stock needs (`AutoBalance.stockReferenceCast`) is not added again (`referenceCast`).
    public static func grayCompensation(_ stock: Stock, exposureStops: SIMD3<Float>,
                                        captureIlluminantID: String?) -> SIMD3<Float> {
        let atBox: SIMD3<Float>
        if let layer = LayerExposure(stock: stock, captureIlluminantID: captureIlluminantID) {
            atBox = stock.negative.sample(encoded: layer.address(SIMD3(repeating: LayerExposure.midGray), lut: stock.negative))
        } else {
            guard exposureStops != .zero else { return .zero }
            let encoding = stock.negative.encoding
            atBox = stock.negative.sample(encoded: SIMD3(repeating: encoding.encode(encoding.midGray)))
        }
        let shifted = negativeDye(stock, exposureStops: exposureStops, captureIlluminantID: captureIlluminantID)
        // The Print LUT reads dye amounts plus an offset of stops * log10(2) / (perUnit * range)
        // (DevelopSettings.printOffset); more dye means a lighter print, so cancelling the extra
        // dye takes the negative of it in those units.
        return -(shifted - atBox) * stock.exposurePerUnit * stock.densityRange / Float(log10(2.0))
    }

    /// The dye amounts `stock`'s Negative LUT gives a gray whose channels were exposed `exposureStops` off a metered
    /// mid-gray: through the legacy encoding on a `sceneLog` stock, through the exposure transform at
    /// `captureIlluminantID` on a `layerLog` one.
    static func negativeDye(_ stock: Stock, exposureStops: SIMD3<Float>, captureIlluminantID: String?) -> SIMD3<Float> {
        if let layer = LayerExposure(stock: stock, captureIlluminantID: captureIlluminantID) {
            let scene = GamutCompression.compress(LayerExposure.midGray * SIMD3(exp2(exposureStops.x), exp2(exposureStops.y),
                                                                                exp2(exposureStops.z)))
            return stock.negative.sample(encoded: layer.address(layer.exposure(scene), lut: stock.negative))
        }
        let encoding = stock.negative.encoding
        let channels = GamutCompression.compress(encoding.midGray * SIMD3(exp2(exposureStops.x), exp2(exposureStops.y), exp2(exposureStops.z)))
        return stock.negative.sample(encoded: SIMD3(encoding.encode(channels.x), encoding.encode(channels.y),
                                                    encoding.encode(channels.z)))
    }

    /// The cast, red, green and blue stops summing to zero against the daylight-pinned decode, of the gray the stock is
    /// timed to print neutral: Auto's filtration corrects a frame's cast around it, and Neutral prints it.
    ///
    /// A `sceneLog` stock's is `AutoBalance.stockReferenceCast`, from its capture Kelvin: none for daylight, the 3200 K
    /// cast for tungsten. A `layerLog` stock's comes from its exposure transform alone, never from that Kelvin offset
    /// too: the scene gray `g' * K^-1 (1 / h)` whose layer exposure is neutral, which at the stock's native light is its
    /// `nativeReferenceGray` (none for daylight, the exact 3200 K camera gray for tungsten), and under a capture light
    /// the gray that exposes the layers as the native one would, so that light keeps its cast on Neutral.
    public static func referenceCast(for stock: Stock, captureIlluminantID: String? = nil) -> SIMD3<Float> {
        guard let layer = LayerExposure(stock: stock, captureIlluminantID: captureIlluminantID) else {
            return AutoBalance.stockReferenceCast(for: stock)
        }
        var gray = layer.cameraGray * (layer.matrix.inverse * (SIMD3<Float>(repeating: 1) / layer.targetGain))
        if !(gray.min() > 0 && gray.x.isFinite && gray.y.isFinite && gray.z.isFinite) { gray = layer.cameraGray }
        let stops = SIMD3(log2(gray.x), log2(gray.y), log2(gray.z))
        let cast = stops - SIMD3(repeating: stops.sum() / 3)
        return simd_abs(cast).max() < 1e-6 ? .zero : cast
    }

    static func stockSafeFiltration(stock: Stock, baseLevel: Float,
                                    rawFiltration: SIMD3<Float>, stockReference: SIMD3<Float>,
                                    sceneCast: SIMD3<Float>, captureIlluminantID: String? = nil) -> SIMD3<Float> {
        let (rb, gm) = AutoBalance.axes(rawFiltration)
        let floorRB = max(stockReference.x - stockReference.z, AutoBalance.redBlueLimit)
        guard rb > floorRB else { return AutoBalance.luminanceNormalized(rawFiltration) }
        let locus = GrayGamut.locusGreenMagenta(redBlue: rb)
        let locusShare: Float = locus > 0 ? min(max(gm, 0), locus) : 0
        let duv = gm - locusShare
        func scaled(_ scale: Float) -> SIMD3<Float> {
            AutoBalance.luminanceNormalized(AutoBalance.cast(redBlue: rb * scale, greenMagenta: locusShare * scale + duv))
        }
        let units = DevelopSettings.printUnits(densityRange: stock.densityRange, exposurePerUnit: stock.exposurePerUnit)
        func printed(_ exposure: SIMD3<Float>, labBalance: SIMD3<Float>) -> SIMD3<Float> {
            let neg = negativeDye(stock, exposureStops: exposure, captureIlluminantID: captureIlluminantID)
            return stock.print.sample(encoded: (neg + labBalance * units).clamped(lowerBound: .zero, upperBound: SIMD3(repeating: 1)))
        }
        let baseVec = SIMD3<Float>(repeating: baseLevel)
        let baseBalance = grayCompensation(stock, exposureStops: baseVec, captureIlluminantID: captureIlluminantID)
        let baseBlack = printed(baseVec - SIMD3(repeating: 4.5), labBalance: baseBalance)
        let orangeOffset = SIMD3<Float>(0.8, -0.2, -2.5)
        let baseOrange = printed(baseVec + orangeOffset, labBalance: baseBalance)
        let maxOrangeRatio = min(max(baseOrange.z / max(baseOrange.y, 1e-4) + 0.30, 0.52), 0.68)
        let sceneWarm = AutoBalance.luminanceNormalized(AutoBalance.axes(sceneCast).redBlue > rb ? sceneCast : rawFiltration)
        func isSafe(_ scale: Float) -> Bool {
            let filt = scaled(scale)
            let balance = grayCompensation(stock, exposureStops: baseVec + filt, captureIlluminantID: captureIlluminantID)
            let shadow = printed(baseVec - SIMD3(repeating: 4.5) + sceneWarm, labBalance: balance)
            if shadow.z > baseBlack.z + 0.016 || shadow.z - max(shadow.x, shadow.y) > 0.016 { return false }
            let orange = printed(baseVec + sceneWarm + orangeOffset, labBalance: balance)
            if orange.z / max(orange.y, 1e-4) > maxOrangeRatio { return false }
            return true
        }
        if isSafe(1) { return scaled(1) }
        var lo = min(floorRB / rb, 1), hi: Float = 1
        for _ in 0..<8 {
            let mid = (lo + hi) * 0.5
            if isSafe(mid) { lo = mid } else { hi = mid }
        }
        return scaled(lo)
    }
}

// MARK: The roll's film look

extension RollControls {
    /// Whether the controls choose anything a schema 3 film look adds: a process, print medium, film format, capture
    /// light or emulsion optics.
    public var choosesFilmLook: Bool {
        processID != nil || printMediumID != nil || filmFormat != .mm35 || captureIlluminantID != nil || spatialOptics
    }

    /// The film gates whose scale `stock` renders: 35 mm always, and 120 where its structural grain, its emulsion
    /// optics or its layer-space halation scale with the gate. A schema 1 or 2 stock renders the same from either.
    public static func filmFormats(for stock: Stock) -> [FilmFormat] {
        let scales = stock.structuralGrain != nil || offersOptics(stock)
            || (stock.negativeCoordinateSpace == .layerLog && stock.halation != nil)
        return scales ? FilmFormat.allCases : [.mm35]
    }

    /// Whether `stock` has emulsion optics the render applies: datasheet optics on a layer-log negative.
    public static func offersOptics(_ stock: Stock) -> Bool {
        stock.optics != nil && stock.negativeCoordinateSpace == .layerLog
    }

    /// The capture lights `stock` offers besides its native one, by id, in display order.
    public static func captureIlluminants(for stock: Stock) -> [(id: String, displayName: String)] {
        guard let response = stock.captureResponse else { return [] }
        return response.illuminants.filter { $0.key != response.nativeIlluminant }
            .map { (id: $0.key, displayName: $0.value.displayName) }
            .sorted { ($0.displayName, $0.id) < ($1.displayName, $1.id) }
    }

    /// Whether `stock` offers any film look choice beyond its own: a process, a print medium, a capture light, 120 or optics.
    public static func offersFilmLook(_ stock: Stock) -> Bool {
        !stock.processVariants.isEmpty || !stock.printVariants.isEmpty || stock.captureResponse != nil
            || filmFormats(for: stock).count > 1 || offersOptics(stock)
    }

    /// The controls with each film look choice `stock` does not offer put back to the stock's own: an unknown process,
    /// print medium or capture light to `nil`, a film format it does not scale to 35 mm, and optics off where it has none.
    /// Every other control is kept, so switching stock keeps the roll's Rated at and Lab balance and drops only what the
    /// new stock cannot render.
    public func filmLook(for stock: Stock) -> RollControls {
        var look = self
        if let id = processID, stock.processVariant(id) == nil { look.processID = nil }
        if let id = printMediumID, stock.printVariant(id) == nil { look.printMediumID = nil }
        if let id = captureIlluminantID, stock.captureResponse?.illuminants[id] == nil { look.captureIlluminantID = nil }
        if !Self.filmFormats(for: stock).contains(filmFormat) { look.filmFormat = .mm35 }
        if spatialOptics, !Self.offersOptics(stock) { look.spatialOptics = false }
        return look
    }

    /// `stock` resolved to the controls' process and print medium (`Stock.resolved`); the stock itself for a choice it
    /// does not offer, which `filmLook(for:)` drops.
    public func resolvedStock(_ stock: Stock) -> Stock {
        guard processID != nil || printMediumID != nil else { return stock }
        return (try? stock.resolved(processID: processID, printMediumID: printMediumID)) ?? stock
    }

    /// Writes the film look into `settings`, as the render graph and the recipe's render keep it.
    func applyFilmLook(to settings: inout DevelopSettings) {
        settings.processID = processID
        settings.printMediumID = printMediumID
        settings.filmFormat = filmFormat
        settings.captureIlluminantID = captureIlluminantID
        settings.spatialOptics = spatialOptics
    }
}

/// Schema 3's scene-to-layer exposure as the Negative pass applies it (`LayerExposureParameters` in the render graph), for
/// the predictions made on the CPU: `E = h * K (v' / g')` after gamut compression, then the exact-reference `hypot` soft
/// floor, in Float32 (docs/film-emulation-plan.md, section 2.1). `nil` for a `sceneLog` stock.
struct LayerExposure {
    /// `g`, the scene-linear mid-gray every layer-log domain is in stops of.
    static let midGray: Float = 0.18

    let matrix: simd_float3x3
    let cameraGray: SIMD3<Float>
    let targetGain: SIMD3<Float>
    let epsilon: Float

    init?(stock: Stock, captureIlluminantID: String?) {
        guard stock.negativeCoordinateSpace == .layerLog else { return nil }
        let native = stock.exposureTransform
        let light = captureIlluminantID.flatMap { stock.captureResponse?.illuminants[$0] }
        matrix = light?.matrix ?? native?.matrix ?? matrix_identity_float3x3
        cameraGray = light?.cameraGray ?? native?.nativeReferenceGray ?? SIMD3(repeating: 1)
        targetGain = light?.targetGain ?? SIMD3(repeating: 1)
        epsilon = native?.softFloorEpsilon ?? 0.02
    }

    /// The layers' exposure, in scene units where the native mid-gray is `g`, of the compressed scene light `v`.
    func exposure(_ v: SIMD3<Float>) -> SIMD3<Float> {
        let e = targetGain * (matrix * (v / cameraGray))
        let b = targetGain * (max(0, simd_dot(v, Rec2020.luma)) / max(simd_dot(cameraGray, Rec2020.luma), 1e-12))
        var result = e
        for c in 0..<3 {
            result[c] = max(0, e[c] + hypot(e[c], epsilon * b[c])) / (1 + hypot(1, epsilon))
        }
        return result
    }

    /// The raw stops `log2(max(E, f0) / g)` that address `lut` on its own domain once, with the ray-preserving common
    /// ceiling past its top.
    func address(_ e: SIMD3<Float>, lut: LUT3D) -> SIMD3<Float> {
        let g = Self.midGray
        var scale: Float = 1
        for c in 0..<3 { scale = min(scale, g * exp2(lut.domainMax[c]) / max(e[c], 1e-12)) }
        var raw = e
        for c in 0..<3 { raw[c] = log2(max(e[c] * scale, g * exp2(lut.domainMin[c])) / g) }
        return raw
    }
}

/// Auto print exposure: where the print aims a frame, in scene stops against mid-gray.
///
/// Since analysis `2026-10-18-1` the aim is `FittedPlacement`'s, fitted on FiveK's five experts
/// (docs/M3-auto.md sections 42 and 43), within `bound` either way: the research's bound of one and
/// a half scene stops at the Negative LUT's input, past which the negative is the problem and the
/// look should show it. The metered rule it replaced (docs/M3-auto.md, "Exposure placement") is
/// removed from the tree; the code is in `2a6e696`.
public enum AutoPrint {
    /// The fitted aim's bound either way, the spec's one and a half scene stops, for every frame.
    public static let bound: Float = 1.5
    /// A bright frame is printed down by at most this many scene stops.
    public static let darkenLimit: Float = 1.5
    /// The faces' skin share of the frame below which `SkinBalance` ignores it: the research's 1 to
    /// 1.7 percent of skin.
    public static let minimumFaceArea: Float = 0.015

    /// The level, in scene stops against mid-gray, that the print treats as the frame's
    /// metered gray: `FittedPlacement`'s aim within `bound`; 0 before the frame is measured.
    public static func levelStops(_ analysis: ExposureAnalysis?) -> Float {
        guard let analysis else { return 0 }
        return FittedPlacement.aim(analysis)
    }

    /// A frame's whole print aim, from its measurement alone: its level, its cast and its tone step;
    /// the neutral aim before the frame is measured.
    public static func aim(_ analysis: ExposureAnalysis?) -> PrintAim {
        guard let analysis else { return PrintAim() }
        let tone = FittedTone.strengths(analysis)
        return PrintAim(level: FittedPlacement.aim(analysis), cast: AutoBalance.cast(analysis),
                        burn: tone.burn, dodge: tone.dodge, indoorBalance: AutoBalance.indoorWeight(analysis))
    }
}

/// Auto's aim since analysis `2026-11-05-1`: a linear function of what the analysis already
/// measures, fitted with `FittedTone` to Lightroom's Auto on 154 a7 IV frames and 200 FiveK photos, with
/// FiveK's own intercept, so its cameras stop setting the a7 IV's level (docs/research/auto/balance-research.md,
/// section 7d). It reads the frame's level and how far its light reaches: Lightroom prints a frame with a very bright
/// top a little down, and the burn holds the rest of the range. The face terms stay those fitted on FiveK's experts in
/// `2026-10-19-1` (docs/research/auto/fivek-face-fit.md, candidate C). It has no branch, threshold or
/// fallback, so the aim moves continuously with every input; only `AutoPrint.bound` clamps it.
public enum FittedPlacement {
    /// The faces' share of the frame at which their weight is full: 0.25 %.
    public static let fullFaceArea: Float = 0.0025
    /// The reach of a measurement with no histogram: about the middle of the fit's frames.
    public static let noReach: Float = 2.75

    /// What the aim reads of a frame's measurement.
    public struct Features: Sendable, Equatable {
        /// `meanStops`.
        public var level: Float
        /// How far the frame's light reaches: the histogram's 99th percentile, `noReach` without a histogram.
        public var reach: Float
        /// The histogram's median less its 10th percentile, and its 90th percentile less its median.
        public var shadowSpread: Float
        public var highlightSpread: Float
        /// The histogram's share at or above +2.5 stops, and at or below -3.
        public var bright: Float
        public var dark: Float
        /// min(1, sqrt(face area / `fullFaceArea`)), 0 without faces; that weight times the faces'
        /// area-weighted level less the frame's; and that weight times the frame's level, so a frame
        /// with faces follows its own level by its own slope.
        public var faceWeight: Float
        public var faceOffset: Float
        public var faceFrameLevel: Float

        public init(_ analysis: ExposureAnalysis) {
            level = analysis.meanStops
            let histogram = analysis.histogram.count == ExposureAnalysis.histogramBins ? analysis.histogram : []
            let total = histogram.reduce(0, +)
            // Linear within the half-stop bins of the cumulative share.
            func quantile(_ p: Float) -> Float {
                var below: Float = 0
                for (index, share) in histogram.enumerated() where share > 0 {
                    if below + share >= p * total {
                        return ExposureAnalysis.histogramLowStops
                            + ExposureAnalysis.histogramBinStops * (Float(index) + (p * total - below) / share)
                    }
                    below += share
                }
                return -ExposureAnalysis.histogramLowStops
            }
            let q10 = quantile(0.1), q50 = quantile(0.5), q90 = quantile(0.9)
            shadowSpread = q50 - q10
            highlightSpread = q90 - q50
            reach = histogram.isEmpty ? FittedPlacement.noReach : quantile(0.99)
            let share = total > 0 ? total : 1
            bright = histogram.isEmpty ? 0 : histogram[15...].reduce(0, +) / share
            dark = histogram.isEmpty ? 0 : histogram[..<4].reduce(0, +) / share
            let area = analysis.faceArea
            faceWeight = area > 0 ? min(1, (area / FittedPlacement.fullFaceArea).squareRoot()) : 0
            faceOffset = faceWeight * ((analysis.faceLevelStops ?? analysis.meanStops) - analysis.meanStops)
            faceFrameLevel = faceWeight * analysis.meanStops
        }

        var vector: [Float] {
            [1, level, reach, faceWeight, faceOffset, faceFrameLevel]
        }
    }

    /// The frozen coefficients, in `Features.vector`'s order (docs/research/auto/balance-research.md,
    /// section 7d; the last three from docs/research/auto/fivek-face-fit.md, candidate C).
    public static let coefficients: [Float] = [-0.398, 0.356, 0.181, -0.089, 0.362, 0.148]

    /// The frame's print aim in scene stops against mid-gray, within `AutoPrint.bound`.
    public static func aim(_ analysis: ExposureAnalysis) -> Float {
        let raw = zip(coefficients, Features(analysis).vector).reduce(0) { $0 + $1.0 * $1.1 }
        guard raw.isFinite else { return 0 }
        return min(max(raw, -AutoPrint.bound), AutoPrint.bound)
    }
}

/// Auto's tone step for a frame (`PrintTone`): how much its print's highlights are burned and its
/// shadows dodged, in paper stops, as linear functions of what the analysis already measures, fitted with
/// `FittedPlacement` to Lightroom's Auto (docs/research/auto/balance-research.md, section 7d). Like the
/// aim they have no branch, and a frame whose light reaches further gets more burn. Lightroom's Highlights and Shadows act on
/// every one of the frames it was run on, so every frame gets a little.
public enum FittedTone {
    /// The most a frame's burn or dodge can be, where the fit's frames stop reaching. At the burn's limit, the curve's
    /// steepest point keeps a fifth of the print's own contrast: it falls 0.4 paper stop for each scene stop, and a paper stop is two.
    public static let burnLimit: Float = 1.25
    public static let dodgeLimit: Float = 0.5
    /// Constant, reach, bright share, level.
    public static let burnCoefficients: [Float] = [-0.080, 0.176, 0.787, -0.212]
    /// Constant, highlight spread, level, shadow spread, dark share.
    public static let dodgeCoefficients: [Float] = [-0.046, 0.043, -0.023, 0.043, -0.115]

    public static func strengths(_ analysis: ExposureAnalysis) -> (burn: Float, dodge: Float) {
        let f = FittedPlacement.Features(analysis)
        let burn = zip(burnCoefficients, [1, f.reach, f.bright, f.level]).reduce(0) { $0 + $1.0 * $1.1 }
        let dodge = zip(dodgeCoefficients, [1, f.highlightSpread, f.level, f.shadowSpread, f.dark]).reduce(0) { $0 + $1.0 * $1.1 }
        return (burn.isFinite ? min(max(burn, 0), burnLimit) : 0, dodge.isFinite ? min(max(dodge, 0), dodgeLimit) : 0)
    }
}

/// Where auto development aims a frame's print: its level in scene stops against mid-gray, its
/// cast as red, green and blue stops summing to zero, and its tone step's burn and dodge in paper stops.
public struct PrintAim: Sendable, Equatable, Hashable {
    public var level: Float
    public var cast: SIMD3<Float>
    public var burn: Float
    public var dodge: Float
    public var indoorBalance: Float
    package var sceneColor: SceneColorFiltration?
    package var commonPrint: CommonPrint?

    public init(level: Float = 0, cast: SIMD3<Float> = .zero, burn: Float = 0, dodge: Float = 0,
                indoorBalance: Float = 0) {
        self.level = level
        self.cast = cast
        self.burn = burn
        self.dodge = dodge
        self.indoorBalance = indoorBalance
    }

    /// The tone step this aim prints with, counted from its own level; identity without a burn or a dodge.
    public var tone: PrintTone {
        burn == 0 && dodge == 0 ? .identity : PrintTone(burn: burn, dodge: dodge, referenceStops: level)
    }
}

/// Auto lab balance: the print filtration a careful lab would choose, which trims a cast and
/// never removes it (spec, Auto development; docs/M3-research.md, section 2).
///
/// The cast is the colour of the frame's shades-of-gray estimate (`ExposureAnalysis
/// .grayEstimate`), in scene stops at the Negative LUT's input. Through the D55 pin, 130 mired
/// is 1.24 stops of red against blue (M1 white-balance spike), so the spec's bound of 60 mired
/// either way is 0.57 stops of red against blue, and green against magenta gets half that.
/// The lab corrects 0.7 of the cast within those bounds: a 3200 K scene on daylight film keeps
/// about half its warmth.
public enum AutoBalance {
    public static let correctionShare: Float = 0.7
    public static let indoorCorrectionShare: Float = 0.82
    public static let stopsPerMired: Float = 1.24 / 130
    public static let boundMired: Float = 60
    public static let indoorRedBlueLimit: Float = 3.4
    static let legacy2026_12_05_1IndoorRedBlueLimit: Float = 1.95
    public static var redBlueLimit: Float { boundMired * stopsPerMired }
    public static var greenMagentaLimit: Float { redBlueLimit / 2 }

    /// The frame's cast, red, green and blue stops summing to zero; zero when unmeasured. The
    /// shades-of-gray estimate, its green against magenta moved by the faces' skin at `skinWeight`
    /// where it would leave them greener or more magenta than skin (`SkinBalance`).
    public static func cast(_ analysis: ExposureAnalysis?, skinWeight: Float = SkinBalance.weight) -> SIMD3<Float> {
        guard let analysis, analysis.grayEstimate.count == 3, analysis.grayEstimate.allSatisfy(\.isFinite) else { return .zero }
        let gray = analysis.grayEstimate
        let v = SIMD3(gray[0], gray[1], gray[2])
        let estimate = v - SIMD3(repeating: v.sum() / 3)
        guard skinWeight > 0, let pull = SkinBalance.pull(analysis, cast: estimate) else { return estimate }
        let (redBlue, greenMagenta) = axes(estimate)
        return Self.cast(redBlue: redBlue, greenMagenta: greenMagenta + skinWeight * pull)
    }

    public static func indoorWeight(_ analysis: ExposureAnalysis?, sceneEV100: Float? = nil) -> Float {
        guard let analysis else { return 0 }
        let ev = analysis.sceneEV100 ?? sceneEV100
        let darkShift: Float = analysis.meanStops.isFinite ? min(analysis.meanStops, 0) : 0
        let effectiveEV = ev.map { $0 + darkShift }
        let redBlue = axes(cast(analysis)).redBlue
        var tempSignal: Float = 0
        if let temp = analysis.asShotTemperature, temp.isFinite, temp > 0 {
            let warmCamera = smoothstep(1e6 / 4300, 1e6 / 3300, 1e6 / temp)
            let warmPixels = smoothstep(0.15, 0.55, redBlue)
            let notSunlit = effectiveEV.map { 1 - smoothstep(9.5, 11.5, $0) } ?? 1
            tempSignal = warmCamera * warmPixels * notSunlit
        }
        var dimSignal: Float = 0
        if let effectiveEV, effectiveEV.isFinite {
            dimSignal = (1 - smoothstep(6.5, 9.0, effectiveEV)) * smoothstep(0.75, 1.25, redBlue)
        }
        return min(max(max(tempSignal, dimSignal), 0), 1)
    }

    public static func illuminantCast(kelvin: Float) -> SIMD3<Float> {
        guard kelvin.isFinite, kelvin > 0, abs(kelvin - 5503) > 1 else { return .zero }
        if abs(kelvin - 3200) < 1 {
            return cast(redBlue: 1.4571, greenMagenta: 0.2448)
        }
        let mired = 1e6 / kelvin - 1e6 / 5503
        let redBlue = mired * 0.01114
        return cast(redBlue: redBlue, greenMagenta: GrayGamut.locusGreenMagenta(redBlue: redBlue))
    }

    static func stockReferenceCast(for stock: Stock) -> SIMD3<Float> {
        guard let kelvin = stock.captureIlluminantKelvin, abs(kelvin - 5503) > 50 else { return .zero }
        return illuminantCast(kelvin: kelvin)
    }

    public static func luminanceNormalized(_ stops: SIMD3<Float>) -> SIMD3<Float> {
        guard stops != .zero else { return .zero }
        let gain = exp2(stops.x) * Rec2020.luma.x + exp2(stops.y) * Rec2020.luma.y + exp2(stops.z) * Rec2020.luma.z
        guard gain > 0, gain.isFinite else { return stops }
        return stops - SIMD3(repeating: log2(gain))
    }

    /// Red against blue and green against magenta, in stops; positive is warm and green.
    public static func axes(_ cast: SIMD3<Float>) -> (redBlue: Float, greenMagenta: Float) {
        (cast.x - cast.z, cast.y - (cast.x + cast.z) / 2)
    }

    /// The zero-sum cast with these two axes.
    public static func cast(redBlue: Float, greenMagenta: Float) -> SIMD3<Float> {
        SIMD3(redBlue / 2 - greenMagenta / 3, 2 * greenMagenta / 3, -redBlue / 2 - greenMagenta / 3)
    }

    /// The share of `cast` the print takes out, bounded on each axis.
    public static func correction(for cast: SIMD3<Float>, indoor: Float = 0) -> SIMD3<Float> {
        let (redBlue, greenMagenta) = axes(cast)
        guard redBlue.isFinite, greenMagenta.isFinite else { return .zero }
        let weight = min(max(indoor.isFinite ? indoor : 0, 0), 1)
        let share = correctionShare + (indoorCorrectionShare - correctionShare) * weight
        let rbLimit = redBlueLimit + (indoorRedBlueLimit - redBlueLimit) * weight
        let rb = redBlue >= 0
            ? min(share * redBlue, rbLimit)
            : max(correctionShare * redBlue, -redBlueLimit)
        let locus = GrayGamut.locusGreenMagenta(redBlue: redBlue)
        let locusShare: Float = locus > 0 ? min(max(greenMagenta, 0), locus)
            : locus < 0 ? max(min(greenMagenta, 0), locus) : 0
        let duv = greenMagenta - locusShare
        let planckGM = redBlue != 0 ? (rb / redBlue) * locusShare : 0
        let duvGM = min(max(share * duv, -greenMagentaLimit), greenMagentaLimit)
        return Self.cast(redBlue: rb, greenMagenta: planckGM + duvGM)
    }

    static func legacy2026_12_05_1Correction(for cast: SIMD3<Float>, indoor: Float = 0) -> SIMD3<Float> {
        let (redBlue, greenMagenta) = axes(cast)
        guard redBlue.isFinite, greenMagenta.isFinite else { return .zero }
        let weight = min(max(indoor.isFinite ? indoor : 0, 0), 1)
        let share = correctionShare + (indoorCorrectionShare - correctionShare) * weight
        let rbLimit = redBlueLimit + (legacy2026_12_05_1IndoorRedBlueLimit - redBlueLimit) * weight
        let rb = min(max(share * redBlue, -rbLimit), rbLimit)
        let locus = GrayGamut.locusGreenMagenta(redBlue: redBlue)
        let locusShare: Float = locus > 0 ? min(max(greenMagenta, 0), locus)
            : locus < 0 ? max(min(greenMagenta, 0), locus) : 0
        let duv = greenMagenta - locusShare
        let planckGM = redBlue != 0 ? (rb / redBlue) * locusShare : 0
        let duvGM = min(max(share * duv, -greenMagentaLimit), greenMagentaLimit)
        return Self.cast(redBlue: rb, greenMagenta: planckGM + duvGM)
    }

    static func legacyCorrection(for cast: SIMD3<Float>) -> SIMD3<Float> {
        let (redBlue, greenMagenta) = axes(cast)
        return Self.cast(redBlue: min(max(correctionShare * redBlue, -redBlueLimit), redBlueLimit),
                         greenMagenta: min(max(correctionShare * greenMagenta, -greenMagentaLimit), greenMagentaLimit))
    }

    /// A red-against-blue cast in mired against the daylight reference.
    public static func mired(_ cast: SIMD3<Float>) -> Float { axes(cast).redBlue / stopsPerMired }

    private static func smoothstep(_ edge0: Float, _ edge1: Float, _ x: Float) -> Float {
        let t = min(max((x - edge0) / (edge1 - edge0), 0), 1)
        return t * t * (3 - 2 * t)
    }
}

/// Skin as auto lab balance's second estimate of the light (spec, Auto development: "a skin
/// estimate at half weight when faces exist"; docs/M3-research.md section 2: weight 0.5 or less),
/// on green against magenta only (docs/M3-auto.md section 16).
///
/// Skin varies from person to person along red against blue and hardly at all along green against
/// magenta. Under the reference light, through the D55 pin, NIST's 100 forearm reflectances sit
/// from +0.58 to +1.35 stops of red against blue, red rising about half a stop for each stop darker,
/// but within -0.12 to +0.11 of green against magenta; the ColorChecker's light and dark skin sit at
/// +1.00 and +1.18, and -0.07 and -0.06 (computed, `bake/tools/skin_locus.py`). So a face's red
/// against blue cannot tell a warmer light from a darker person, and a single skin aim would mis-cast
/// someone; its green against magenta can, for every tone. Nor is every face skin: Cube++'s faces
/// over 1 percent of the frame are a poster, a mural, a bronze bust and a silver statue, and on red
/// against blue the poster moved the estimate 2.2 degrees from the measured light (measured).
///
/// The estimate's green against magenta is moved by `weight` of the way toward the nearest light
/// under which the faces' skin, metered over their insets, would sit inside `greenMagenta`, and not
/// at all while it already does: a bound, not an aim.
public enum SkinBalance {
    /// Where skin sits on green against magenta under the reference light, in stops: NIST's
    /// forearms (-0.12 to +0.11) and the faces of Cube++ under their measured light (-0.09 to +0.24,
    /// 22 faces, some of them artworks; measured), with about 0.08 to spare either way.
    public static let greenMagenta: ClosedRange<Float> = -0.2...0.3
    /// The spec's half weight, the research's upper bound.
    public static let weight: Float = 0.5

    /// The faces' skin colour, red against blue and green against magenta in stops, over the faces
    /// whose skin was metered, weighted by its area; `nil` when that skin covers less than
    /// `AutoPrint.minimumFaceArea` of the frame.
    public static func skin(_ analysis: ExposureAnalysis) -> (redBlue: Float, greenMagenta: Float, area: Float)? {
        var sum = SIMD3<Float>(repeating: 0), area: Float = 0
        for face in analysis.faces {
            guard let skin = face.skin, skin.count == 3, skin.allSatisfy({ $0 > 0 && $0.isFinite }), let a = face.skinArea, a > 0 else { continue }
            sum += SIMD3(skin[0], skin[1], skin[2]) * a
            area += a
        }
        guard area >= AutoPrint.minimumFaceArea else { return nil }
        let rgb = sum / area
        let (redBlue, greenMagenta) = AutoBalance.axes(SIMD3(log2(rgb.x), log2(rgb.y), log2(rgb.z)))
        return (redBlue, greenMagenta, area)
    }

    /// How far the estimated `cast` would have to move on green against magenta for the faces'
    /// skin to sit inside `greenMagenta` under the light it leaves; `nil` without faces whose skin
    /// counts.
    public static func pull(_ analysis: ExposureAnalysis, cast: SIMD3<Float>) -> Float? {
        guard let skin = skin(analysis) else { return nil }
        // The skin's green against magenta with the estimated light taken out.
        let u = skin.greenMagenta - AutoBalance.axes(cast).greenMagenta
        return u - min(max(u, greenMagenta.lowerBound), greenMagenta.upperBound)
    }
}

/// A frame's own stock, Rated at, Lab balance, grain and halation, set from the frame view.
///
/// Each control is overridden on its own: `nil` means the frame follows the roll, so a frame
/// given its own Lab balance still moves with the roll's Rated at. Choosing the roll's value
/// for a control clears that control's override. An override stays when the roll is later
/// set to the same value, because it records a decision about the frame.
public struct FrameControls: Sendable, Equatable, Hashable, Codable {
    public var ratedAt: RollControls.RatedAt?
    public var labBalance: RollControls.LabBalance?
    /// The frame's own stock, by id; `nil` develops it through the roll's. Absent from recipes
    /// written before a frame could have one.
    public var stock: String?
    /// The frame's own grain; `nil` takes the roll's, the Develop page's choice.
    public var grain: OutputSettings.Grain?
    /// The frame's own Halation, 0 to 200 (`OutputSettings.halation`); `nil` takes the roll's. Absent from recipes
    /// written before a frame could have one.
    public var halation: Int?
    public var monochromeFilter: MonochromeFilter?
    public var paperGrade: PaperGrade?

    public init(ratedAt: RollControls.RatedAt? = nil, labBalance: RollControls.LabBalance? = nil,
                stock: String? = nil, grain: OutputSettings.Grain? = nil, halation: Int? = nil,
                monochromeFilter: MonochromeFilter? = nil, paperGrade: PaperGrade? = nil) {
        self.ratedAt = ratedAt
        self.labBalance = labBalance
        self.stock = stock
        self.grain = grain
        self.halation = halation
        self.monochromeFilter = monochromeFilter
        self.paperGrade = paperGrade
    }

    package var sceneColorMatch: SceneColorSelection?

    /// True when the frame follows the roll in every control.
    public var isEmpty: Bool {
        !hasCopyableControls && sceneColorMatch == nil
    }

    public var hasCopyableControls: Bool {
        ratedAt != nil || labBalance != nil || stock != nil || grain != nil || halation != nil
            || monochromeFilter != nil || paperGrade != nil
    }

    /// Gives the frame its own stock, by id, or follows the roll for `nil` or the roll's stock.
    public mutating func setStock(_ id: String?, roll: String?) {
        stock = id == roll ? nil : id
        sceneColorMatch = nil
    }

    /// Gives the frame its own grain, or follows the roll for `nil` or the roll's grain.
    public mutating func setGrain(_ value: OutputSettings.Grain?, roll: OutputSettings.Grain) {
        grain = value == roll ? nil : value
    }

    /// Gives the frame its own Halation, held to `OutputSettings.halationRange`, or follows the roll for `nil` or the roll's value.
    public mutating func setHalation(_ value: Int?, roll: Int) {
        let range = OutputSettings.halationRange
        let held = value.map { min(max($0, range.lowerBound), range.upperBound) }
        halation = held == roll ? nil : held
    }

    /// What the frame develops with on a roll set to `roll`: its own controls where it has them, and the roll's film
    /// look, which is the roll's alone ("one roll, one look"); a frame on its own stock takes what of it that stock
    /// offers (`RollControls.filmLook(for:)`).
    public func applied(to roll: RollControls) -> RollControls {
        var controls = roll
        controls.ratedAt = ratedAt ?? roll.ratedAt
        controls.labBalance = labBalance ?? roll.labBalance
        controls.monochromeFilter = monochromeFilter ?? roll.monochromeFilter
        controls.paperGrade = paperGrade ?? roll.paperGrade
        return controls
    }

    /// Gives the frame its own Rated at, or follows the roll for `nil` or the roll's value.
    public mutating func setRatedAt(_ value: RollControls.RatedAt?, roll: RollControls) {
        ratedAt = value == roll.ratedAt ? nil : value
        sceneColorMatch = nil
    }

    /// Gives the frame its own Lab balance, or follows the roll for `nil` or the roll's value.
    public mutating func setLabBalance(_ value: RollControls.LabBalance?, roll: RollControls) {
        labBalance = value == roll.labBalance ? nil : value
        sceneColorMatch = nil
    }

    package func matchingSceneColor(_ aim: PrintAim, stock: Stock, digest: String, roll: RollControls,
                                    decoderVersion: String, sha256: String?) -> PrintAim {
        guard let sceneColorMatch, self.stock == nil, ratedAt == nil, labBalance == nil,
              SceneColorSelection.compatibleStock(stock) else { return aim }
        return sceneColorMatch.aim(aim, digest: digest, controls: roll, decoderVersion: decoderVersion, sha256: sha256)
    }
}

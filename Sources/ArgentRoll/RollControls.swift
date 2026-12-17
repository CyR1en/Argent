import ArgentCore
import Foundation
import simd

public struct RollControls: Sendable, Equatable, Hashable, Codable {
    public enum RatedAt: Int, Sendable, CaseIterable, Codable {
        case boxSpeed = 0
        case oneStopOver = 1
        case oneStopUnder = -1
        case twoStopsUnder = -2

        public var stops: Int { rawValue }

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
        case auto
        case neutral
        case warm
        case cool

        public init(from decoder: any Decoder) throws {
            let container = try decoder.singleValueContainer()
            let raw = try container.decode(String.self)
            switch raw {
            case "auto", "autoSceneColor", "autoCommonPrint", "autoMaterialPrint": self = .auto
            case "neutral": self = .neutral
            case "warm": self = .warm
            case "cool": self = .cool
            default:
                throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unknown lab balance: \(raw)")
            }
        }

        public var title: String {
            rawValue.prefix(1).uppercased() + rawValue.dropFirst()
        }

        public static let stepPaperStops: Float = 0.062

        public var printBalance: SIMD3<Float> {
            let step = Self.stepPaperStops
            switch self {
            case .auto, .neutral: return .zero
            case .warm: return SIMD3(step, 0, -step)
            case .cool: return SIMD3(-step, 0, step)
            }
        }
    }

    public var ratedAt: RatedAt
    public var labBalance: LabBalance
    public var monochromeFilter: MonochromeFilter?
    public var paperGrade: PaperGrade?
    public var processID: String? = nil
    public var printMediumID: String? = nil
    public var filmFormat: FilmFormat = .mm35
    public var captureIlluminantID: String? = nil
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

    public func settings(for stock: Stock, analysis: ExposureAnalysis?) -> DevelopSettings {
        settings(for: stock, aim: AutoPrint.aim(analysis))
    }

    public func settings(for stock: Stock, aim: PrintAim = PrintAim()) -> DevelopSettings {
        let look = filmLook(for: stock)
        let film = look.resolvedStock(stock)
        let light = look.captureIlluminantID
        let ratedISO = stock.boxSpeed * exp2(-Float(ratedAt.stops))
        if stock.monochrome != nil { return look.monochromeSettings(film: film, ratedISO: ratedISO, aim: aim) }
        let stockReference = Self.referenceCast(for: film, captureIlluminantID: light)
        let rawFiltration: SIMD3<Float>
        if labBalance == .auto || labBalance == .warm || labBalance == .cool {
            rawFiltration = NeutralAuto.isNeutral(stock)
                ? NeutralAuto.whiteBalanceCorrection(for: aim.cast, indoor: aim.indoorBalance)
                : stockReference + AutoBalance.correction(for: aim.cast - stockReference, indoor: aim.indoorBalance)
        } else {
            rawFiltration = stockReference
        }
        let filtration: SIMD3<Float>
        if labBalance == .auto || labBalance == .warm || labBalance == .cool, !NeutralAuto.isNeutral(stock) {
            filtration = Self.stockSafeFiltration(stock: film, baseLevel: Float(ratedAt.stops) + aim.level,
                                                  rawFiltration: rawFiltration, stockReference: stockReference,
                                                  sceneCast: aim.cast, captureIlluminantID: light)
        } else {
            filtration = AutoBalance.luminanceNormalized(rawFiltration)
        }
        return look.resolveDevelopSettings(stock: film, ratedISO: ratedISO, aim: aim, filtration: filtration)
    }

    func legacy2026_12_05_1Settings(for stock: Stock, aim: PrintAim) -> DevelopSettings {
        let look = filmLook(for: stock)
        let film = look.resolvedStock(stock)
        let ratedISO = stock.boxSpeed * exp2(-Float(ratedAt.stops))
        if stock.monochrome != nil { return look.monochromeSettings(film: film, ratedISO: ratedISO, aim: aim) }
        let stockReference = Self.referenceCast(for: film, captureIlluminantID: look.captureIlluminantID)
        let rawFiltration: SIMD3<Float>
        if labBalance == .auto || labBalance == .warm || labBalance == .cool {
            rawFiltration = NeutralAuto.isNeutral(stock)
                ? NeutralAuto.legacy2026_12_05_1WhiteBalanceCorrection(for: aim.cast, indoor: aim.indoorBalance)
                : stockReference + AutoBalance.legacy2026_12_05_1Correction(for: aim.cast - stockReference, indoor: aim.indoorBalance)
        } else {
            rawFiltration = stockReference
        }
        let filtration = AutoBalance.luminanceNormalized(rawFiltration)
        return look.resolveDevelopSettings(stock: film, ratedISO: ratedISO, aim: aim, filtration: filtration)
    }

    func legacySettings(for stock: Stock, aim: PrintAim,
                        neutralCorrection: (SIMD3<Float>) -> SIMD3<Float>) -> DevelopSettings {
        let look = filmLook(for: stock)
        let film = look.resolvedStock(stock)
        let ratedISO = stock.boxSpeed * exp2(-Float(ratedAt.stops))
        if stock.monochrome != nil { return look.monochromeSettings(film: film, ratedISO: ratedISO, aim: aim) }
        let filtration: SIMD3<Float>
        if labBalance == .auto {
            filtration = NeutralAuto.isNeutral(stock)
                ? neutralCorrection(aim.cast)
                : AutoBalance.legacyCorrection(for: aim.cast)
        } else {
            filtration = .zero
        }
        return look.resolveDevelopSettings(stock: film, ratedISO: ratedISO, aim: aim, filtration: filtration)
    }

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

    private func resolveDevelopSettings(stock: Stock, ratedISO: Float, aim: PrintAim, filtration: SIMD3<Float>) -> DevelopSettings {
        let exposure = SIMD3<Float>(repeating: Float(ratedAt.stops) + aim.level) + filtration
        let balance = labBalance.printBalance
            + Self.grayCompensation(stock, exposureStops: exposure, captureIlluminantID: captureIlluminantID)
        var settings = DevelopSettings(ratedAt: ratedAt == .boxSpeed ? nil : ratedISO,
                                       labBalance: balance, tone: aim.tone)
        applyFilmLook(to: &settings)
        return settings
    }

    public func settings(for stock: Stock, level: Float) -> DevelopSettings {
        settings(for: stock, aim: PrintAim(level: level))
    }

    public static func grayCompensation(_ stock: Stock, exposureStops: SIMD3<Float>) -> SIMD3<Float> {
        grayCompensation(stock, exposureStops: exposureStops, captureIlluminantID: nil)
    }

    public static func grayCompensation(_ stock: Stock, exposureStops: SIMD3<Float>,
                                        captureIlluminantID: String?) -> SIMD3<Float> {
        let layer = LayerExposure(stock: stock, captureIlluminantID: captureIlluminantID)
        if layer == nil && exposureStops == .zero { return .zero }
        let atBox = boxDye(stock.negative, layer: layer)
        let shifted = negativeDye(stock.negative, exposureStops: exposureStops, layer: layer)
        return stock.printExposureMap.stops(offset: -(shifted - atBox))
    }

    private static func boxDye(_ negative: LUT3D, layer: LayerExposure?) -> SIMD3<Float> {
        if let layer {
            return negative.sample(encoded: layer.address(SIMD3(repeating: LayerExposure.midGray), lut: negative))
        }
        let encoding = negative.encoding
        return negative.sample(encoded: SIMD3(repeating: encoding.encode(encoding.midGray)))
    }

    static func negativeDye(_ stock: Stock, exposureStops: SIMD3<Float>, captureIlluminantID: String?) -> SIMD3<Float> {
        negativeDye(stock.negative, exposureStops: exposureStops,
                    layer: LayerExposure(stock: stock, captureIlluminantID: captureIlluminantID))
    }

    private static func negativeDye(_ negative: LUT3D, exposureStops: SIMD3<Float>, layer: LayerExposure?) -> SIMD3<Float> {
        let encoding = negative.encoding
        let midGray = layer == nil ? encoding.midGray : LayerExposure.midGray
        let channels = GamutCompression.compress(midGray * SIMD3(exp2(exposureStops.x), exp2(exposureStops.y), exp2(exposureStops.z)))
        if let layer { return negative.sample(encoded: layer.address(layer.exposure(channels), lut: negative)) }
        return negative.sample(encoded: SIMD3(encoding.encode(channels.x), encoding.encode(channels.y), encoding.encode(channels.z)))
    }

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
        let map = stock.printExposureMap
        let layer = LayerExposure(stock: stock, captureIlluminantID: captureIlluminantID)
        let atBox = boxDye(stock.negative, layer: layer)
        func dye(_ stops: SIMD3<Float>) -> SIMD3<Float> {
            negativeDye(stock.negative, exposureStops: stops, layer: layer)
        }
        func offset(_ stops: SIMD3<Float>) -> SIMD3<Float> {
            if layer == nil && stops == .zero { return .zero }
            return map.offset(along: map.stops(offset: -(dye(stops) - atBox)))
        }
        func printed(_ amounts: SIMD3<Float>) -> SIMD3<Float> {
            stock.print.sample(encoded: amounts.clamped(lowerBound: .zero, upperBound: SIMD3(repeating: 1)))
        }
        let baseVec = SIMD3<Float>(repeating: baseLevel)
        let baseOffset = offset(baseVec)
        let shadowStops = baseVec - SIMD3(repeating: 4.5)
        let baseBlack = printed(dye(shadowStops) + baseOffset)
        let orangeOffset = SIMD3<Float>(0.8, -0.2, -2.5)
        let baseOrange = printed(dye(baseVec + orangeOffset) + baseOffset)
        let maxOrangeRatio = min(max(baseOrange.z / max(baseOrange.y, 1e-4) + 0.30, 0.52), 0.68)
        let sceneWarm = AutoBalance.luminanceNormalized(AutoBalance.axes(sceneCast).redBlue > rb ? sceneCast : rawFiltration)
        let shadowDye = dye(shadowStops + sceneWarm)
        let orangeDye = dye(baseVec + sceneWarm + orangeOffset)
        func isSafe(_ filtration: SIMD3<Float>) -> Bool {
            let balance = offset(baseVec + filtration)
            let shadow = printed(shadowDye + balance)
            if shadow.z > baseBlack.z + 0.016 || shadow.z - max(shadow.x, shadow.y) > 0.016 { return false }
            let orange = printed(orangeDye + balance)
            return !(orange.z / max(orange.y, 1e-4) > maxOrangeRatio)
        }
        let full = scaled(1)
        if isSafe(full) { return full }
        var lo = min(floorRB / rb, 1), hi: Float = 1
        for _ in 0..<8 {
            let mid = (lo + hi) * 0.5
            if isSafe(scaled(mid)) { lo = mid } else { hi = mid }
        }
        return scaled(lo)
    }

    struct LevelPlan: Sendable {
        let isMonochrome: Bool
        let ratedStops: Float
        let labPrintBalance: SIMD3<Float>
        let map: PrintExposureMap
        let encoding: LogEncoding
        let layer: LayerExposure?
        let negDomainMin: SIMD3<Float>
        let negDomainMax: SIMD3<Float>
        let atBox: SIMD3<Float>
        let needsSafeFiltration: Bool
        let fixedFiltration: SIMD3<Float>
        let rb: Float
        let floorRB: Float
        let locusShare: Float
        let duv: Float
        let sceneWarm: SIMD3<Float>

        @inline(__always)
        private func dye(_ stops: SIMD3<Float>, negative: LUT3D.Sampler) -> SIMD3<Float> {
            let midGray = layer == nil ? encoding.midGray : LayerExposure.midGray
            let channels = GamutCompression.compress(midGray * SIMD3(exp2(stops.x), exp2(stops.y), exp2(stops.z)))
            if let layer {
                return negative.sample(encoded: layer.address(layer.exposure(channels),
                                                              domainMin: negDomainMin, domainMax: negDomainMax))
            }
            return negative.sample(encoded: SIMD3(encoding.encode(channels.x), encoding.encode(channels.y), encoding.encode(channels.z)))
        }

        @inline(__always)
        private func grayComp(_ stops: SIMD3<Float>, negative: LUT3D.Sampler) -> SIMD3<Float> {
            if layer == nil && stops == .zero { return .zero }
            let shifted = dye(stops, negative: negative)
            return map.stops(offset: -(shifted - atBox))
        }

        @inline(__always)
        func resolve(level: Float, negative: LUT3D.Sampler, print: LUT3D.Sampler) -> (labBalance: SIMD3<Float>, printOffset: SIMD3<Float>) {
            let baseLevel = ratedStops + level
            if isMonochrome {
                let stops = SIMD3<Float>(repeating: baseLevel)
                let balance = grayComp(stops, negative: negative)
                return (balance, map.offset(stops: balance))
            }
            let filtration: SIMD3<Float>
            if needsSafeFiltration {
                @inline(__always) func scaled(_ scale: Float) -> SIMD3<Float> {
                    AutoBalance.luminanceNormalized(AutoBalance.cast(redBlue: rb * scale, greenMagenta: locusShare * scale + duv))
                }
                @inline(__always) func offset(_ stops: SIMD3<Float>) -> SIMD3<Float> {
                    if layer == nil && stops == .zero { return .zero }
                    return map.offset(along: map.stops(offset: -(dye(stops, negative: negative) - atBox)))
                }
                @inline(__always) func printed(_ amounts: SIMD3<Float>) -> SIMD3<Float> {
                    print.sample(encoded: amounts.clamped(lowerBound: .zero, upperBound: SIMD3(repeating: 1)))
                }
                let baseVec = SIMD3<Float>(repeating: baseLevel)
                let baseOffset = offset(baseVec)
                let shadowStops = baseVec - SIMD3(repeating: 4.5)
                let baseBlack = printed(dye(shadowStops, negative: negative) + baseOffset)
                let orangeOffset = SIMD3<Float>(0.8, -0.2, -2.5)
                let baseOrange = printed(dye(baseVec + orangeOffset, negative: negative) + baseOffset)
                let maxOrangeRatio = min(max(baseOrange.z / max(baseOrange.y, 1e-4) + 0.30, 0.52), 0.68)
                let shadowDye = dye(shadowStops + sceneWarm, negative: negative)
                let orangeDye = dye(baseVec + sceneWarm + orangeOffset, negative: negative)
                @inline(__always) func isSafe(_ f: SIMD3<Float>) -> Bool {
                    let balance = offset(baseVec + f)
                    let shadow = printed(shadowDye + balance)
                    if shadow.z > baseBlack.z + 0.016 || shadow.z - max(shadow.x, shadow.y) > 0.016 { return false }
                    let orange = printed(orangeDye + balance)
                    return !(orange.z / max(orange.y, 1e-4) > maxOrangeRatio)
                }
                let full = scaled(1)
                if isSafe(full) {
                    filtration = full
                } else {
                    var lo = min(floorRB / rb, 1), hi: Float = 1
                    for _ in 0..<8 {
                        let mid = (lo + hi) * 0.5
                        if isSafe(scaled(mid)) { lo = mid } else { hi = mid }
                    }
                    filtration = scaled(lo)
                }
            } else {
                filtration = fixedFiltration
            }
            let exposure = SIMD3<Float>(repeating: baseLevel) + filtration
            let balance = labPrintBalance + grayComp(exposure, negative: negative)
            return (balance, map.offset(stops: balance))
        }
    }

    func levelPlan(for stock: Stock, resolved: Stock, aim: PrintAim) -> LevelPlan {
        let look = filmLook(for: stock)
        let light = look.captureIlluminantID
        let ratedStops = Float(ratedAt.stops)
        let layer = LayerExposure(stock: resolved, captureIlluminantID: light)
        let atBox = Self.boxDye(resolved.negative, layer: layer)
        let map = resolved.printExposureMap
        let encoding = resolved.negative.encoding
        let negDomainMin = resolved.negative.domainMin
        let negDomainMax = resolved.negative.domainMax
        if stock.monochrome != nil {
            return LevelPlan(isMonochrome: true, ratedStops: ratedStops, labPrintBalance: .zero,
                             map: map, encoding: encoding, layer: layer,
                             negDomainMin: negDomainMin, negDomainMax: negDomainMax, atBox: atBox,
                             needsSafeFiltration: false, fixedFiltration: .zero,
                             rb: 0, floorRB: 0, locusShare: 0, duv: 0, sceneWarm: .zero)
        }
        let stockReference = Self.referenceCast(for: resolved, captureIlluminantID: light)
        let rawFiltration: SIMD3<Float>
        if labBalance == .auto || labBalance == .warm || labBalance == .cool {
            rawFiltration = NeutralAuto.isNeutral(stock)
                ? NeutralAuto.whiteBalanceCorrection(for: aim.cast, indoor: aim.indoorBalance)
                : stockReference + AutoBalance.correction(for: aim.cast - stockReference, indoor: aim.indoorBalance)
        } else {
            rawFiltration = stockReference
        }
        let checkSafe = (labBalance == .auto || labBalance == .warm || labBalance == .cool) && !NeutralAuto.isNeutral(stock)
        let (rb, gm) = AutoBalance.axes(rawFiltration)
        let floorRB = max(stockReference.x - stockReference.z, AutoBalance.redBlueLimit)
        if checkSafe && rb > floorRB {
            let locus = GrayGamut.locusGreenMagenta(redBlue: rb)
            let locusShare: Float = locus > 0 ? min(max(gm, 0), locus) : 0
            let duv = gm - locusShare
            let sceneWarm = AutoBalance.luminanceNormalized(AutoBalance.axes(aim.cast).redBlue > rb ? aim.cast : rawFiltration)
            return LevelPlan(isMonochrome: false, ratedStops: ratedStops, labPrintBalance: look.labBalance.printBalance,
                             map: map, encoding: encoding, layer: layer,
                             negDomainMin: negDomainMin, negDomainMax: negDomainMax, atBox: atBox,
                             needsSafeFiltration: true, fixedFiltration: .zero,
                             rb: rb, floorRB: floorRB, locusShare: locusShare, duv: duv, sceneWarm: sceneWarm)
        }
        return LevelPlan(isMonochrome: false, ratedStops: ratedStops, labPrintBalance: look.labBalance.printBalance,
                         map: map, encoding: encoding, layer: layer,
                         negDomainMin: negDomainMin, negDomainMax: negDomainMax, atBox: atBox,
                         needsSafeFiltration: false, fixedFiltration: AutoBalance.luminanceNormalized(rawFiltration),
                         rb: rb, floorRB: floorRB, locusShare: 0, duv: 0, sceneWarm: .zero)
    }

    struct StockLevelContext: Sendable {
        let look: RollControls
        let resolved: Stock
        let ratedISO: Float
        let ratedStops: Float
        let isMonochrome: Bool
        let isNeutral: Bool
        let layer: LayerExposure?
        let atBox: SIMD3<Float>
        let map: PrintExposureMap
        let encoding: LogEncoding
        let negDomainMin: SIMD3<Float>
        let negDomainMax: SIMD3<Float>
        let stockReference: SIMD3<Float>
        let labPrintBalance: SIMD3<Float>

        init(controls: RollControls, stock: Stock, resolved: Stock) {
            let look = controls.filmLook(for: stock)
            let light = look.captureIlluminantID
            self.look = look
            self.resolved = resolved
            self.ratedISO = stock.boxSpeed * exp2(-Float(controls.ratedAt.stops))
            self.ratedStops = Float(controls.ratedAt.stops)
            self.isMonochrome = stock.monochrome != nil
            self.isNeutral = NeutralAuto.isNeutral(stock)
            let layer = LayerExposure(stock: resolved, captureIlluminantID: light)
            self.layer = layer
            self.atBox = RollControls.boxDye(resolved.negative, layer: layer)
            self.map = resolved.printExposureMap
            self.encoding = resolved.negative.encoding
            self.negDomainMin = resolved.negative.domainMin
            self.negDomainMax = resolved.negative.domainMax
            self.stockReference = isMonochrome ? .zero : RollControls.referenceCast(for: resolved, captureIlluminantID: light)
            self.labPrintBalance = isMonochrome ? .zero : look.labBalance.printBalance
        }

        @inline(__always)
        func fastBaseSettings(aim: PrintAim) -> DevelopSettings {
            var settings: DevelopSettings
            if isMonochrome {
                settings = DevelopSettings(ratedAt: look.ratedAt == .boxSpeed ? nil : ratedISO,
                                           labBalance: .zero,
                                           tone: aim.tone,
                                           monochromeFilter: look.monochromeFilter ?? .none,
                                           paperGrade: look.paperGrade ?? .normal)
            } else {
                settings = DevelopSettings(ratedAt: look.ratedAt == .boxSpeed ? nil : ratedISO,
                                           labBalance: .zero,
                                           tone: aim.tone)
            }
            look.applyFilmLook(to: &settings)
            return settings
        }

        @inline(__always)
        func levelPlan(aim: PrintAim) -> LevelPlan {
            if isMonochrome {
                return LevelPlan(isMonochrome: true, ratedStops: ratedStops, labPrintBalance: .zero,
                                 map: map, encoding: encoding, layer: layer,
                                 negDomainMin: negDomainMin, negDomainMax: negDomainMax, atBox: atBox,
                                 needsSafeFiltration: false, fixedFiltration: .zero,
                                 rb: 0, floorRB: 0, locusShare: 0, duv: 0, sceneWarm: .zero)
            }
            let rawFiltration: SIMD3<Float>
            let balance = look.labBalance
            if balance == .auto || balance == .warm || balance == .cool {
                rawFiltration = isNeutral
                    ? NeutralAuto.whiteBalanceCorrection(for: aim.cast, indoor: aim.indoorBalance)
                    : stockReference + AutoBalance.correction(for: aim.cast - stockReference, indoor: aim.indoorBalance)
            } else {
                rawFiltration = stockReference
            }
            let checkSafe = (balance == .auto || balance == .warm || balance == .cool) && !isNeutral
            let (rb, gm) = AutoBalance.axes(rawFiltration)
            let floorRB = max(stockReference.x - stockReference.z, AutoBalance.redBlueLimit)
            if checkSafe && rb > floorRB {
                let locus = GrayGamut.locusGreenMagenta(redBlue: rb)
                let locusShare: Float = locus > 0 ? min(max(gm, 0), locus) : 0
                let duv = gm - locusShare
                let sceneWarm = AutoBalance.luminanceNormalized(AutoBalance.axes(aim.cast).redBlue > rb ? aim.cast : rawFiltration)
                return LevelPlan(isMonochrome: false, ratedStops: ratedStops, labPrintBalance: labPrintBalance,
                                 map: map, encoding: encoding, layer: layer,
                                 negDomainMin: negDomainMin, negDomainMax: negDomainMax, atBox: atBox,
                                 needsSafeFiltration: true, fixedFiltration: .zero,
                                 rb: rb, floorRB: floorRB, locusShare: locusShare, duv: duv, sceneWarm: sceneWarm)
            }
            return LevelPlan(isMonochrome: false, ratedStops: ratedStops, labPrintBalance: labPrintBalance,
                             map: map, encoding: encoding, layer: layer,
                             negDomainMin: negDomainMin, negDomainMax: negDomainMax, atBox: atBox,
                             needsSafeFiltration: false, fixedFiltration: AutoBalance.luminanceNormalized(rawFiltration),
                             rb: rb, floorRB: floorRB, locusShare: 0, duv: 0, sceneWarm: .zero)
        }
    }
}

extension RollControls {
    public var choosesFilmLook: Bool {
        processID != nil || printMediumID != nil || filmFormat != .mm35 || captureIlluminantID != nil || spatialOptics
    }

    public static func filmFormats(for stock: Stock) -> [FilmFormat] {
        let scales = stock.structuralGrain != nil || offersOptics(stock)
            || (stock.negativeCoordinateSpace == .layerLog && stock.halation != nil)
        return scales ? FilmFormat.allCases : [.mm35]
    }

    public static func offersOptics(_ stock: Stock) -> Bool {
        stock.optics != nil && stock.negativeCoordinateSpace == .layerLog
    }

    public static func captureIlluminants(for stock: Stock) -> [(id: String, displayName: String)] {
        guard let response = stock.captureResponse else { return [] }
        return response.illuminants.filter { $0.key != response.nativeIlluminant }
            .map { (id: $0.key, displayName: $0.value.displayName) }
            .sorted { ($0.displayName, $0.id) < ($1.displayName, $1.id) }
    }

    public static func offersFilmLook(_ stock: Stock) -> Bool {
        !stock.processVariants.isEmpty || !stock.printVariants.isEmpty || stock.captureResponse != nil
            || filmFormats(for: stock).count > 1 || offersOptics(stock)
    }

    public func offeredFilmLook(for stock: Stock) -> RollControls {
        var look = self
        if let id = processID, stock.processVariant(id) == nil { look.processID = nil }
        if let id = printMediumID, stock.printVariant(id) == nil { look.printMediumID = nil }
        if let id = captureIlluminantID, stock.captureResponse?.illuminants[id] == nil { look.captureIlluminantID = nil }
        if !Self.filmFormats(for: stock).contains(filmFormat) { look.filmFormat = .mm35 }
        if spatialOptics, !Self.offersOptics(stock) { look.spatialOptics = false }
        return look
    }

    public func filmLook(for stock: Stock) -> RollControls {
        var look = offeredFilmLook(for: stock)
        look.captureIlluminantID = stock.captureIlluminant(captureIlluminantID)
        return look
    }

    public func resolvedStock(_ stock: Stock) -> Stock {
        guard processID != nil || printMediumID != nil else { return stock }
        return (try? stock.resolved(processID: processID, printMediumID: printMediumID)) ?? stock
    }

    func applyFilmLook(to settings: inout DevelopSettings) {
        settings.processID = processID
        settings.printMediumID = printMediumID
        settings.filmFormat = filmFormat
        settings.captureIlluminantID = captureIlluminantID
        settings.spatialOptics = spatialOptics
    }
}

struct LayerExposure {
    static let midGray: Float = 0.18

    let matrix: simd_float3x3
    let cameraGray: SIMD3<Float>
    let targetGain: SIMD3<Float>
    let epsilon: Float

    init?(stock: Stock, captureIlluminantID: String?) {
        guard stock.negativeCoordinateSpace == .layerLog else { return nil }
        let native = stock.exposureTransform
        let light = stock.captureTransform(captureIlluminantID)
        matrix = light?.matrix ?? native?.matrix ?? matrix_identity_float3x3
        cameraGray = light?.cameraGray ?? native?.nativeReferenceGray ?? SIMD3(repeating: 1)
        targetGain = light?.targetGain ?? SIMD3(repeating: 1)
        epsilon = native?.softFloorEpsilon ?? 0.02
    }

    func exposure(_ v: SIMD3<Float>) -> SIMD3<Float> {
        let e = targetGain * (matrix * (v / cameraGray))
        let b = targetGain * (max(0, simd_dot(v, Rec2020.luma)) / max(simd_dot(cameraGray, Rec2020.luma), 1e-12))
        let normalizer = 1 + hypot(1, epsilon)
        var result = e
        for c in 0..<3 {
            result[c] = max(0, e[c] + hypot(e[c], epsilon * b[c])) / normalizer
        }
        return result
    }

    func address(_ e: SIMD3<Float>, lut: LUT3D) -> SIMD3<Float> {
        address(e, domainMin: lut.domainMin, domainMax: lut.domainMax)
    }

    @inline(__always)
    func address(_ e: SIMD3<Float>, domainMin: SIMD3<Float>, domainMax: SIMD3<Float>) -> SIMD3<Float> {
        let g = Self.midGray
        var scale: Float = 1
        for c in 0..<3 { scale = min(scale, g * exp2(domainMax[c]) / max(e[c], 1e-12)) }
        var raw = e
        for c in 0..<3 { raw[c] = log2(max(e[c] * scale, g * exp2(domainMin[c])) / g) }
        return raw
    }
}

public enum AutoPrint {
    public static let bound: Float = 1.5
    public static let darkenLimit: Float = 1.5
    public static let minimumFaceArea: Float = 0.015

    public static func levelStops(_ analysis: ExposureAnalysis?) -> Float {
        guard let analysis else { return 0 }
        return FittedPlacement.aim(analysis)
    }

    public static func aim(_ analysis: ExposureAnalysis?) -> PrintAim {
        guard let analysis else { return PrintAim() }
        return aim(analysis, sceneEV100: nil)
    }

    static func aim(_ analysis: ExposureAnalysis, sceneEV100: Float?) -> PrintAim {
        let features = FittedPlacement.Features(analysis)
        let tone = FittedTone.strengths(features)
        let cast = AutoBalance.cast(analysis)
        return PrintAim(level: FittedPlacement.aim(features), cast: cast, burn: tone.burn, dodge: tone.dodge,
                        indoorBalance: AutoBalance.indoorWeight(analysis, cast: cast, sceneEV100: sceneEV100))
    }
}

public enum FittedPlacement {
    public static let fullFaceArea: Float = 0.0025
    public static let noReach: Float = 2.75

    public struct Features: Sendable, Equatable {
        public var level: Float
        public var reach: Float
        public var shadowSpread: Float
        public var highlightSpread: Float
        public var bright: Float
        public var dark: Float
        public var faceWeight: Float
        public var faceOffset: Float
        public var faceFrameLevel: Float

        public init(_ analysis: ExposureAnalysis) {
            level = analysis.meanStops
            let histogram = analysis.histogram.count == ExposureAnalysis.histogramBins ? analysis.histogram : []
            let total = histogram.reduce(0, +)
            if total > 0, total.isFinite {
                let targets = SIMD4<Float>(0.1, 0.5, 0.9, 0.99) * total
                let minimum = 0.005 * total
                var below: Float = 0
                var bins = SIMD4<Float>.zero
                for weight in histogram {
                    let width = max(weight, minimum)
                    let start = below - 0.5 * (width - weight)
                    bins += simd_clamp((targets - start) / width, .zero, SIMD4(repeating: 1))
                    below += weight
                }
                let q = ExposureAnalysis.histogramLowStops + ExposureAnalysis.histogramBinStops * bins
                shadowSpread = q.y - q.x
                highlightSpread = q.z - q.y
                reach = q.w
            } else {
                shadowSpread = 0
                highlightSpread = 0
                reach = FittedPlacement.noReach
            }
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

    public static let coefficients: [Float] = [-0.398, 0.356, 0.181, -0.089, 0.362, 0.148]

    public static func aim(_ analysis: ExposureAnalysis) -> Float {
        aim(Features(analysis))
    }

    static func aim(_ f: Features) -> Float {
        let c = coefficients
        let raw = c[0] + c[1] * f.level + c[2] * f.reach + c[3] * f.faceWeight
            + c[4] * f.faceOffset + c[5] * f.faceFrameLevel
        guard raw.isFinite else { return 0 }
        return min(max(raw, -AutoPrint.bound), AutoPrint.bound)
    }
}

public enum FittedTone {
    public static let burnLimit: Float = 1.25
    public static let dodgeLimit: Float = 0.5
    public static let burnCoefficients: [Float] = [-0.080, 0.176, 0.787, -0.212]
    public static let dodgeCoefficients: [Float] = [-0.046, 0.043, -0.023, 0.043, -0.115]

    public static func strengths(_ analysis: ExposureAnalysis) -> (burn: Float, dodge: Float) {
        strengths(FittedPlacement.Features(analysis))
    }

    static func strengths(_ f: FittedPlacement.Features) -> (burn: Float, dodge: Float) {
        let b = burnCoefficients, d = dodgeCoefficients
        let burn = b[0] + b[1] * f.reach + b[2] * f.bright + b[3] * f.level
        let dodge = d[0] + d[1] * f.highlightSpread + d[2] * f.level + d[3] * f.shadowSpread + d[4] * f.dark
        return (burn.isFinite ? min(max(burn, 0), burnLimit) : 0, dodge.isFinite ? min(max(dodge, 0), dodgeLimit) : 0)
    }
}

public struct PrintAim: Sendable, Equatable, Hashable {
    public var level: Float
    public var cast: SIMD3<Float>
    public var burn: Float
    public var dodge: Float
    public var indoorBalance: Float

    public init(level: Float = 0, cast: SIMD3<Float> = .zero, burn: Float = 0, dodge: Float = 0,
                indoorBalance: Float = 0) {
        self.level = level
        self.cast = cast
        self.burn = burn
        self.dodge = dodge
        self.indoorBalance = indoorBalance
    }

    public var tone: PrintTone {
        burn == 0 && dodge == 0 ? .identity : PrintTone(burn: burn, dodge: dodge, referenceStops: level)
    }
}

public enum AutoBalance {
    public static let correctionShare: Float = 0.7
    public static let indoorCorrectionShare: Float = 0.82
    public static let stopsPerMired: Float = 1.24 / 130
    public static let boundMired: Float = 60
    public static let indoorRedBlueLimit: Float = 3.4
    static let legacy2026_12_05_1IndoorRedBlueLimit: Float = 1.95
    public static var redBlueLimit: Float { boundMired * stopsPerMired }
    public static var greenMagentaLimit: Float { redBlueLimit / 2 }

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
        return indoorWeight(analysis, cast: cast(analysis), sceneEV100: sceneEV100)
    }

    static func indoorWeight(_ analysis: ExposureAnalysis, cast: SIMD3<Float>, sceneEV100: Float?) -> Float {
        let ev = analysis.sceneEV100 ?? sceneEV100
        let darkShift: Float = analysis.meanStops.isFinite ? min(analysis.meanStops, 0) : 0
        let effectiveEV = ev.map { $0 + darkShift }
        let redBlue = axes(cast).redBlue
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

    public static func axes(_ cast: SIMD3<Float>) -> (redBlue: Float, greenMagenta: Float) {
        (cast.x - cast.z, cast.y - (cast.x + cast.z) / 2)
    }

    public static func cast(redBlue: Float, greenMagenta: Float) -> SIMD3<Float> {
        SIMD3(redBlue / 2 - greenMagenta / 3, 2 * greenMagenta / 3, -redBlue / 2 - greenMagenta / 3)
    }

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

    public static func mired(_ cast: SIMD3<Float>) -> Float { axes(cast).redBlue / stopsPerMired }

    private static func smoothstep(_ edge0: Float, _ edge1: Float, _ x: Float) -> Float {
        let t = min(max((x - edge0) / (edge1 - edge0), 0), 1)
        return t * t * (3 - 2 * t)
    }
}

public enum SkinBalance {
    public static let greenMagenta: ClosedRange<Float> = -0.2...0.3
    public static let weight: Float = 0.5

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

    public static func pull(_ analysis: ExposureAnalysis, cast: SIMD3<Float>) -> Float? {
        guard let skin = skin(analysis) else { return nil }
        let u = skin.greenMagenta - AutoBalance.axes(cast).greenMagenta
        return u - min(max(u, greenMagenta.lowerBound), greenMagenta.upperBound)
    }
}

public struct FrameControls: Sendable, Equatable, Hashable, Codable {
    public var ratedAt: RollControls.RatedAt?
    public var labBalance: RollControls.LabBalance?
    public var stock: String?
    public var grain: OutputSettings.Grain?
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

    public var isEmpty: Bool {
        !hasCopyableControls && sceneColorMatch == nil
    }

    public var hasCopyableControls: Bool {
        ratedAt != nil || labBalance != nil || stock != nil || grain != nil || halation != nil
            || monochromeFilter != nil || paperGrade != nil
    }

    public mutating func setStock(_ id: String?, roll: String?) {
        stock = id == roll ? nil : id
        sceneColorMatch = nil
    }

    public mutating func setGrain(_ value: OutputSettings.Grain?, roll: OutputSettings.Grain) {
        grain = value == roll ? nil : value
    }

    public mutating func setHalation(_ value: Int?, roll: Int) {
        let range = OutputSettings.halationRange
        let held = value.map { min(max($0, range.lowerBound), range.upperBound) }
        halation = held == roll ? nil : held
    }

    public func applied(to roll: RollControls) -> RollControls {
        var controls = roll
        controls.ratedAt = ratedAt ?? roll.ratedAt
        controls.labBalance = labBalance ?? roll.labBalance
        controls.monochromeFilter = monochromeFilter ?? roll.monochromeFilter
        controls.paperGrade = paperGrade ?? roll.paperGrade
        return controls
    }

    public mutating func setRatedAt(_ value: RollControls.RatedAt?, roll: RollControls) {
        ratedAt = value == roll.ratedAt ? nil : value
        sceneColorMatch = nil
    }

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

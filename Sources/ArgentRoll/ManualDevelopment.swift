import ArgentCore
import Foundation

extension PrintAim: Codable {
    private enum CodingKeys: String, CodingKey { case level, cast, burn, dodge, indoorBalance }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let level = try values.decode(Float.self, forKey: .level)
        let cast = try values.decode([Float].self, forKey: .cast)
        let burn = try values.decodeIfPresent(Float.self, forKey: .burn) ?? 0
        let dodge = try values.decodeIfPresent(Float.self, forKey: .dodge) ?? 0
        let indoorBalance = try values.decodeIfPresent(Float.self, forKey: .indoorBalance) ?? 0
        guard level.isFinite, cast.count == 3, cast.allSatisfy(\.isFinite) else {
            throw DecodingError.dataCorruptedError(forKey: .cast, in: values, debugDescription: "Automatic aim must contain finite RGB values.")
        }
        guard burn.isFinite, dodge.isFinite, burn >= 0, dodge >= 0 else {
            throw DecodingError.dataCorruptedError(forKey: .burn, in: values, debugDescription: "Automatic aim's tone step must be finite, zero or more.")
        }
        guard indoorBalance.isFinite, (0...1).contains(indoorBalance) else {
            throw DecodingError.dataCorruptedError(forKey: .indoorBalance, in: values, debugDescription: "Invalid indoor balance weight.")
        }
        self.init(level: level, cast: SIMD3(cast[0], cast[1], cast[2]), burn: burn, dodge: dodge, indoorBalance: indoorBalance)
    }

    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(level, forKey: .level)
        try values.encode([cast.x, cast.y, cast.z], forKey: .cast)
        if burn != 0 { try values.encode(burn, forKey: .burn) }
        if dodge != 0 { try values.encode(dodge, forKey: .dodge) }
        if indoorBalance != 0 { try values.encode(indoorBalance, forKey: .indoorBalance) }
    }
}

public struct AutomaticBaseline: Sendable, Equatable, Codable {
    public enum Origin: String, Sendable, Codable, CaseIterable {
        case auto
        case original
    }

    public var sourceSHA256: String
    public var stockID: String
    public var stockDigest: String
    public var controls: RollControls
    public var aim: PrintAim
    public var analysisVersion: String
    public var resolverVersion: String
    public var baseRender: Recipe.Render
    public var origin: Origin

    public init(sourceSHA256: String, stockID: String, stockDigest: String, controls: RollControls,
                aim: PrintAim, analysisVersion: String, resolverVersion: String = DevelopmentResolver.currentVersion,
                baseRender: Recipe.Render, origin: Origin = .auto) {
        self.sourceSHA256 = sourceSHA256
        self.stockID = stockID
        self.stockDigest = stockDigest
        self.controls = controls
        self.aim = aim
        self.analysisVersion = analysisVersion
        self.resolverVersion = resolverVersion
        var render = baseRender
        render.halationAmount = nil
        if origin == .original { render.autoPresence = nil }
        render.outputGamut = nil
        self.baseRender = render
        self.origin = origin
    }

    public static func original(sourceSHA256: String, stockID: String, stockDigest: String, controls: RollControls,
                                baseRender: Recipe.Render) -> AutomaticBaseline {
        AutomaticBaseline(sourceSHA256: sourceSHA256, stockID: stockID, stockDigest: stockDigest, controls: controls,
                          aim: PrintAim(), analysisVersion: ExposureAnalysis.currentVersion, baseRender: baseRender,
                          origin: .original)
    }

    public var isConsistent: Bool { origin == .auto || (aim == PrintAim() && baseRender.autoPresence == nil) }

    private enum CodingKeys: String, CodingKey {
        case sourceSHA256, stockID, stockDigest, controls, aim, analysisVersion, resolverVersion, baseRender, origin
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        sourceSHA256 = try values.decode(String.self, forKey: .sourceSHA256)
        stockID = try values.decode(String.self, forKey: .stockID)
        stockDigest = try values.decode(String.self, forKey: .stockDigest)
        controls = try values.decode(RollControls.self, forKey: .controls)
        aim = try values.decode(PrintAim.self, forKey: .aim)
        analysisVersion = try values.decode(String.self, forKey: .analysisVersion)
        resolverVersion = try values.decode(String.self, forKey: .resolverVersion)
        baseRender = try values.decode(Recipe.Render.self, forKey: .baseRender)
        origin = try values.decodeIfPresent(Origin.self, forKey: .origin) ?? .auto
    }

    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(sourceSHA256, forKey: .sourceSHA256)
        try values.encode(stockID, forKey: .stockID)
        try values.encode(stockDigest, forKey: .stockDigest)
        try values.encode(controls, forKey: .controls)
        try values.encode(aim, forKey: .aim)
        try values.encode(analysisVersion, forKey: .analysisVersion)
        try values.encode(resolverVersion, forKey: .resolverVersion)
        try values.encode(baseRender, forKey: .baseRender)
        if origin != .auto { try values.encode(origin, forKey: .origin) }
    }
}

public struct ManualEdit: Sendable, Equatable, Codable {
    public var adjustments: ManualAdjustments {
        didSet { maskNotes = maskNotes.keeping(adjustments.masks) }
    }
    public var baseline: AutomaticBaseline
    public var curveVersion: String
    public var maskNotes: MaskNotes

    public init(adjustments: ManualAdjustments, baseline: AutomaticBaseline,
                curveVersion: String = ManualRenderSettings.currentVersion, maskNotes: MaskNotes = .none) {
        self.adjustments = adjustments
        self.baseline = baseline
        self.curveVersion = curveVersion
        self.maskNotes = maskNotes.keeping(adjustments.masks)
    }

    private enum CodingKeys: String, CodingKey { case adjustments, baseline, curveVersion, maskNotes }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        adjustments = try values.decode(ManualAdjustments.self, forKey: .adjustments)
        baseline = try values.decode(AutomaticBaseline.self, forKey: .baseline)
        curveVersion = try values.decode(String.self, forKey: .curveVersion)
        maskNotes = (try values.decodeIfPresent(MaskNotes.self, forKey: .maskNotes) ?? .none).keeping(adjustments.masks)
    }

    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(adjustments, forKey: .adjustments)
        try values.encode(baseline, forKey: .baseline)
        try values.encode(curveVersion, forKey: .curveVersion)
        if !maskNotes.isEmpty { try values.encode(maskNotes, forKey: .maskNotes) }
    }

    public var isEmpty: Bool { adjustments.isIdentity && baseline.origin == .auto }
}

public enum DevelopmentResolver {
    public static let currentVersion = "2026-12-05-2"

    public enum Failure: Error, LocalizedError, Equatable {
        case unsupportedResolver(String)
        case stockChanged(String)
        case retiredBaseline
        case invalidBaseline

        public var errorDescription: String? {
            switch self {
            case .unsupportedResolver(let version):
                return "This edit needs automatic resolver \(version). Update Automatic Baseline to use the current resolver."
            case .stockChanged(let stock):
                return "The \(stock) stock has changed since editing began. Update Automatic Baseline before changing this edit."
            case .retiredBaseline:
                return "This edit was pinned to a retired lab-balance correction. Update Automatic Baseline to use current Auto."
            case .invalidBaseline:
                return "This edit's automatic baseline is invalid. Update Automatic Baseline to continue."
            }
        }
    }

    public static func resolve(stock: Stock, stockDigest: String, controls: RollControls, aim: PrintAim,
                               manual: ManualEdit?, grain: Float, halation: Float = 1, grainSeed: UInt32,
                               sharpen: Bool = true, origin: AutomaticBaseline.Origin = .auto,
                               isStockTrial: Bool = false) throws -> DevelopSettings {
        var settings: DevelopSettings
        if let edit = manual {
            let baseline = edit.baseline
            guard baseline.aim.level.isFinite, baseline.aim.cast.x.isFinite, baseline.aim.cast.y.isFinite,
                  baseline.aim.cast.z.isFinite, baseline.isConsistent, baseline.baseRender.labBalance.count == 3,
                  baseline.baseRender.labBalance.allSatisfy(\.isFinite), baseline.baseRender.printExposure.isFinite else {
                throw Failure.invalidBaseline
            }
            if baseline.baseRender.hasRetiredPrintCorrections {
                throw Failure.retiredBaseline
            }
            if !isStockTrial && baseline.stockID == stock.id && baseline.stockDigest != stockDigest {
                throw Failure.stockChanged(stock.displayName)
            }
            if baseline.stockID == stock.id && baseline.stockDigest == stockDigest && baseline.controls == controls {
                settings = baseline.baseRender.settings
            } else {
                switch baseline.resolverVersion {
                case currentVersion: settings = controls.settings(for: stock, aim: baseline.aim)
                case "2026-12-05-1":
                    settings = controls.legacy2026_12_05_1Settings(for: stock, aim: baseline.aim)
                case "2026-11-28-1":
                    settings = controls.legacySettings(for: stock, aim: baseline.aim,
                                                       neutralCorrection: NeutralAuto.legacy2026_11_28WhiteBalanceCorrection)
                case "2026-10-09-1":
                    settings = controls.legacySettings(for: stock, aim: baseline.aim,
                                                       neutralCorrection: NeutralAuto.legacyWhiteBalanceCorrection)
                default: throw Failure.unsupportedResolver(baseline.resolverVersion)
                }
                if let recorded = baseline.baseRender.tone, settings.tone.isActive { settings.tone.version = recorded.version }
                if baseline.origin == .auto,
                   baseline.stockID != stock.id || baseline.baseRender.autoPresence != nil {
                    settings.autoPresence = NeutralAuto.autoPresence(for: stock, referenceStops: baseline.aim.level)
                    if let recorded = baseline.baseRender.autoPresence, settings.autoPresence.isActive {
                        settings.autoPresence.presence = try Presence(
                            Dictionary(uniqueKeysWithValues: Presence.Control.allCases.map {
                                ($0, settings.autoPresence.presence.value(for: $0))
                            }), version: recorded.presence.version)
                    }
                }
            }
            if baseline.origin == .original { settings.autoPresence = .identity }
            if stock.monochrome == nil, !edit.adjustments.balance.isNeutral {
                settings.labBalance += edit.adjustments.balance.paperStops
            }
            settings.manual = try ManualRenderSettings(adjustments: edit.adjustments,
                                                       referenceStops: baseline.aim.level, version: edit.curveVersion)
        } else {
            settings = controls.settings(for: stock, aim: aim)
            settings.manual = .identity
            settings.autoPresence = origin == .auto ? NeutralAuto.autoPresence(for: stock, referenceStops: aim.level) : .identity
        }
        settings.grain = grain
        settings.grainSeed = grainSeed
        settings.halation = stock.halation != nil
        settings.halationAmount = settings.halation ? halation : 1
        settings.sharpen = sharpen
        return settings
    }
}

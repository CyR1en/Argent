import Foundation

public struct PrintBalance: Sendable, Equatable, Hashable, Codable {
    public enum Control: String, CaseIterable, Sendable, Hashable {
        case warmth, magenta

        public var title: String {
            switch self {
            case .warmth: "Warmth"
            case .magenta: "Magenta"
            }
        }

        public var range: ClosedRange<Float> { PrintBalance.range }
        public var step: Float { 1 }
    }

    public static let range: ClosedRange<Float> = -100...100
    public static let neutral = PrintBalance()
    public static let warmthAxis = SIMD3<Float>(1, 0, -1) * (0.310 / 100)
    public static let magentaAxis = SIMD3<Float>(0.5, -1, 0.5) * (0.186 / 100)

    public var warmth: Float
    public var magenta: Float

    public var isNeutral: Bool { warmth == 0 && magenta == 0 }

    public var paperStops: SIMD3<Float> {
        Self.warmthAxis * warmth + Self.magentaAxis * magenta
    }

    public init(warmth: Float = 0, magenta: Float = 0) {
        self.warmth = warmth == 0 ? 0 : warmth
        self.magenta = magenta == 0 ? 0 : magenta
    }

    public func value(for control: Control) -> Float {
        switch control {
        case .warmth: warmth
        case .magenta: magenta
        }
    }

    public func setting(_ control: Control, to value: Float) throws -> Self {
        guard value.isFinite, Self.range.contains(value) else {
            throw ManualDevelopmentError.invalidBalance(control, value)
        }
        var copy = self
        let normalized: Float = value == 0 ? 0 : value
        switch control {
        case .warmth: copy.warmth = normalized
        case .magenta: copy.magenta = normalized
        }
        return copy
    }

    private enum CodingKeys: String, CodingKey { case warmth, magenta }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let warmth = try c.decodeIfPresent(Float.self, forKey: .warmth) ?? 0
        let magenta = try c.decodeIfPresent(Float.self, forKey: .magenta) ?? 0
        guard warmth.isFinite, Self.range.contains(warmth) else {
            throw ManualDevelopmentError.invalidBalance(.warmth, warmth)
        }
        guard magenta.isFinite, Self.range.contains(magenta) else {
            throw ManualDevelopmentError.invalidBalance(.magenta, magenta)
        }
        self.init(warmth: warmth, magenta: magenta)
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        if warmth != 0 { try c.encode(warmth, forKey: .warmth) }
        if magenta != 0 { try c.encode(magenta, forKey: .magenta) }
    }
}

public struct ManualAdjustments: Sendable, Equatable, Hashable, Codable {
    public private(set) var exposureEV: Float
    public private(set) var contrast: Float
    public private(set) var highlights: Float
    public private(set) var shadows: Float
    public private(set) var whites: Float
    public private(set) var blacks: Float
    public private(set) var balance: PrintBalance
    public private(set) var curves: ToneCurves
    public private(set) var masks: MaskSet
    public private(set) var presence: Presence
    public private(set) var lens: LensSettings
    public private(set) var geometry: GeometrySettings

    public enum Control: String, CaseIterable, Sendable {
        case exposure, contrast, highlights, shadows, whites, blacks

        public var title: String {
            switch self {
            case .exposure: "Exposure"
            case .contrast: "Contrast"
            case .highlights: "Highlights"
            case .shadows: "Shadows"
            case .whites: "Whites"
            case .blacks: "Blacks"
            }
        }
        public var range: ClosedRange<Float> { self == .exposure ? -5...5 : -100...100 }
        public var step: Float { self == .exposure ? 0.01 : 1 }
    }

    public static let identity = try! ManualAdjustments()
    public var isIdentity: Bool { self == Self.identity }

    public init(exposureEV: Float = 0, contrast: Float = 0, highlights: Float = 0,
                shadows: Float = 0, whites: Float = 0, blacks: Float = 0, balance: PrintBalance = .neutral,
                curves: ToneCurves = .identity, masks: MaskSet = .empty, presence: Presence = .identity,
                lens: LensSettings = .default, geometry: GeometrySettings = .identity) throws {
        self.exposureEV = try Self.validated(exposureEV, for: .exposure)
        self.contrast = try Self.validated(contrast, for: .contrast)
        self.highlights = try Self.validated(highlights, for: .highlights)
        self.shadows = try Self.validated(shadows, for: .shadows)
        self.whites = try Self.validated(whites, for: .whites)
        self.blacks = try Self.validated(blacks, for: .blacks)
        guard balance.warmth.isFinite, PrintBalance.range.contains(balance.warmth) else {
            throw ManualDevelopmentError.invalidBalance(.warmth, balance.warmth)
        }
        guard balance.magenta.isFinite, PrintBalance.range.contains(balance.magenta) else {
            throw ManualDevelopmentError.invalidBalance(.magenta, balance.magenta)
        }
        self.balance = PrintBalance(warmth: balance.warmth, magenta: balance.magenta)
        self.curves = curves
        self.masks = masks
        self.presence = presence
        self.lens = lens
        self.geometry = geometry
    }

    public func settingBalance(_ balance: PrintBalance) -> Self {
        var result = self
        result.balance = balance
        return result
    }

    public func settingCurves(_ curves: ToneCurves) -> Self {
        var result = self
        result.curves = curves
        return result
    }

    public func settingMasks(_ masks: MaskSet) -> Self {
        var result = self
        result.masks = masks
        return result
    }

    public func settingPresence(_ presence: Presence) -> Self {
        var result = self
        result.presence = presence
        return result
    }

    public func settingLens(_ lens: LensSettings) -> Self {
        var result = self
        result.lens = lens.carryingRemovals(self.lens.removals)
        return result
    }

    public func settingGeometry(_ geometry: GeometrySettings) -> Self {
        var result = self
        result.geometry = geometry
        return result
    }

    public var removals: [Removal] { lens.removals }

    public func settingRemovals(_ removals: [Removal]) throws -> Self {
        var result = self
        result.lens = try lens.settingRemovals(removals)
        return result
    }

    public var withoutRemovals: Self {
        var result = self
        result.lens = lens.carryingRemovals([])
        return result
    }

    var ignoringInactiveState: Self {
        settingLens(lens.ignoringInactiveHue).settingGeometry(geometry.ignoringInactiveState)
    }

    public func forAnotherPicture(freshIDs: Bool, geometry: LensGeometry? = nil) throws -> Self {
        settingMasks(try masks.forAnotherPicture(freshIDs: freshIDs, geometry: geometry)).withoutRemovals
    }

    public func value(for control: Control) -> Float {
        switch control {
        case .exposure: exposureEV
        case .contrast: contrast
        case .highlights: highlights
        case .shadows: shadows
        case .whites: whites
        case .blacks: blacks
        }
    }

    public func setting(_ control: Control, to value: Float) throws -> Self {
        let value = try Self.validated(value, for: control)
        var result = self
        switch control {
        case .exposure: result.exposureEV = value
        case .contrast: result.contrast = value
        case .highlights: result.highlights = value
        case .shadows: result.shadows = value
        case .whites: result.whites = value
        case .blacks: result.blacks = value
        }
        return result
    }

    private static func validated(_ value: Float, for control: Control) throws -> Float {
        guard value.isFinite, control.range.contains(value) else {
            throw ManualDevelopmentError.invalidControl(control, value)
        }
        return value == 0 ? 0 : value
    }

    private enum CodingKeys: String, CodingKey {
        case exposureEV, contrast, highlights, shadows, whites, blacks, balance, curves, masks, presence, lens, geometry
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(exposureEV: values.decode(Float.self, forKey: .exposureEV),
                      contrast: values.decode(Float.self, forKey: .contrast),
                      highlights: values.decode(Float.self, forKey: .highlights),
                      shadows: values.decode(Float.self, forKey: .shadows),
                      whites: values.decode(Float.self, forKey: .whites),
                      blacks: values.decode(Float.self, forKey: .blacks),
                      balance: values.decodeIfPresent(PrintBalance.self, forKey: .balance) ?? .neutral,
                      curves: values.decodeIfPresent(ToneCurves.self, forKey: .curves) ?? .identity,
                      masks: values.decodeIfPresent(MaskSet.self, forKey: .masks) ?? .empty,
                      presence: values.decodeIfPresent(Presence.self, forKey: .presence) ?? .identity,
                      lens: values.decodeIfPresent(LensSettings.self, forKey: .lens) ?? .default,
                      geometry: values.decodeIfPresent(GeometrySettings.self, forKey: .geometry) ?? .identity)
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(exposureEV, forKey: .exposureEV); try c.encode(contrast, forKey: .contrast)
        try c.encode(highlights, forKey: .highlights); try c.encode(shadows, forKey: .shadows)
        try c.encode(whites, forKey: .whites); try c.encode(blacks, forKey: .blacks)
        if !balance.isNeutral { try c.encode(balance, forKey: .balance) }
        if !curves.isIdentity { try c.encode(curves, forKey: .curves) }
        if !masks.isEmpty { try c.encode(masks, forKey: .masks) }
        if !presence.isIdentity { try c.encode(presence, forKey: .presence) }
        if !lens.isDefault { try c.encode(lens, forKey: .lens) }
        if geometry != .identity { try c.encode(geometry, forKey: .geometry) }
    }
}

extension ManualAdjustments {
    public enum Slider: Hashable, Sendable {
        case light(Control)
        case balance(PrintBalance.Control)
        case presence(Presence.Control)
        case lens(LensSettings.Control)
        case geometry(GeometrySettings.Control)

        public static let allCases: [Slider] = Control.allCases.map(Slider.light)
            + PrintBalance.Control.allCases.map(Slider.balance)
            + Presence.Control.allCases.map(Slider.presence)
            + LensSettings.Control.allCases.map(Slider.lens)
            + GeometrySettings.Control.allCases.map(Slider.geometry)

        public var title: String {
            switch self {
            case .light(let control): control.title
            case .balance(let control): control.title
            case .presence(let control): control.title
            case .lens(let control): control.title
            case .geometry(let control): control.title
            }
        }
        public var range: ClosedRange<Float> {
            switch self {
            case .light(let control): control.range
            case .balance(let control): control.range
            case .presence(let control): control.range
            case .lens(let control): control.range
            case .geometry(let control): control.range
            }
        }
        public var name: String {
            switch self {
            case .light(let control): control.rawValue
            case .balance(let control): control.rawValue
            case .presence(let control): control.rawValue
            case .lens(let control): control.rawValue
            case .geometry(let control): control.rawValue
            }
        }
        public init?(name: String) {
            guard let found = Self.allCases.first(where: { $0.name == name }) else { return nil }
            self = found
        }
    }

    public func value(for slider: Slider) -> Float {
        switch slider {
        case .light(let control): value(for: control)
        case .balance(let control): balance.value(for: control)
        case .presence(let control): presence.value(for: control)
        case .lens(let control): lens.value(for: control)
        case .geometry(let control): geometry.value(for: control)
        }
    }

    public func setting(_ slider: Slider, to value: Float) throws -> Self {
        switch slider {
        case .light(let control): try setting(control, to: value)
        case .balance(let control): settingBalance(try balance.setting(control, to: value))
        case .presence(let control): settingPresence(try presence.setting(control, to: value))
        case .lens(let control): settingLens(try lens.setting(control, to: value))
        case .geometry(let control): settingGeometry(try geometry.setting(control, to: value))
        }
    }

    public struct Parts: OptionSet, Hashable, Sendable {
        public let rawValue: Int
        public init(rawValue: Int) { self.rawValue = rawValue }
        public static let light = Parts(rawValue: 1 << 0)
        public static let presence = Parts(rawValue: 1 << 1)
        public static let curves = Parts(rawValue: 1 << 2)
        public static let lens = Parts(rawValue: 1 << 3)
        public static let balance = Parts(rawValue: 1 << 4)
        public static let geometry = Parts(rawValue: 1 << 5)
        public static let sliders: Parts = [.light, .balance, .presence, .lens, .geometry]
    }

    public func setting(_ parts: Parts, from other: ManualAdjustments) -> Self {
        var result = self
        if parts.contains(.light) {
            result.exposureEV = other.exposureEV; result.contrast = other.contrast; result.highlights = other.highlights
            result.shadows = other.shadows; result.whites = other.whites; result.blacks = other.blacks
        }
        if parts.contains(.balance) { result.balance = other.balance }
        if parts.contains(.presence) { result.presence = other.presence }
        if parts.contains(.lens) { result.lens = other.lens.carryingRemovals(lens.removals) }
        if parts.contains(.curves) { result.curves = other.curves }
        if parts.contains(.geometry) { result.geometry = other.geometry }
        return result
    }

    public func clearing(_ parts: Parts) -> Self { setting(parts, from: .identity) }

    public var heldParts: Parts {
        var parts: Parts = []
        if Control.allCases.contains(where: { value(for: $0) != 0 }) { parts.insert(.light) }
        if !balance.isNeutral { parts.insert(.balance) }
        if !presence.isIdentity { parts.insert(.presence) }
        if !lens.hasDefaultValues { parts.insert(.lens) }
        if !curves.isIdentity { parts.insert(.curves) }
        if geometry != .identity { parts.insert(.geometry) }
        return parts
    }

    public func keepingVersions(_ parts: Parts, of other: ManualAdjustments) throws -> Self {
        var result = self
        if parts.contains(.curves) {
            result.curves = try ToneCurves(tone: curves.tone, red: curves.red, green: curves.green, blue: curves.blue,
                                           version: other.curves.version)
        }
        if parts.contains(.presence) {
            result.presence = try Presence(Dictionary(uniqueKeysWithValues: Presence.Control.allCases.map { ($0, presence.value(for: $0)) }),
                                           version: other.presence.version)
        }
        return result
    }

    public func updatingVersions() throws -> Self {
        settingCurves(try curves.updatingVersion()).settingMasks(try masks.updatingVersion())
            .settingPresence(try presence.updatingVersion())
    }
}

public enum ManualDevelopmentError: Error, Sendable, LocalizedError {
    case invalidControl(ManualAdjustments.Control, Float)
    case invalidBalance(PrintBalance.Control, Float)
    case invalidPresence(Presence.Control, Float)
    case invalidLens(String)
    case invalidGeometry(String)
    case invalidReference(Float)
    case unsupportedVersion(String)

    public var errorDescription: String? {
        switch self {
        case .invalidControl(let control, let value):
            return "\(control.title) value \(value) is outside its supported range."
        case .invalidBalance(let control, let value):
            return "\(control.title) value \(value) is outside its supported range."
        case .invalidPresence(let control, let value):
            return "\(control.title) value \(value) is outside its supported range."
        case .invalidLens(let reason): return reason
        case .invalidGeometry(let reason): return reason
        case .invalidReference:
            return "The automatic tonal reference is invalid. Update Automatic Baseline to continue."
        case .unsupportedVersion(let version):
            return "Manual-development version \(version) is unavailable. Update Automatic Baseline to continue."
        }
    }
}

extension ManualRenderSettings {
    public func ignoringInactiveLensHue() -> Self {
        try! Self(recordedAdjustments: adjustments.ignoringInactiveState, referenceStops: referenceStops, version: version)
    }

    public var isFilmIdentity: Bool { adjustments.ignoringInactiveState.settingGeometry(.identity).isIdentity }

    public func digestingMasks() -> ManualRenderSettings {
        guard !adjustments.masks.isEmpty, !adjustments.masks.isDigestOnly,
              let digested = try? ManualRenderSettings(recordedAdjustments: adjustments.settingMasks(adjustments.masks.digestOnly),
                                                       referenceStops: referenceStops, version: version) else { return self }
        return digested
    }
}

/// `2026-11-06-1`, current, acts on scene light alone and
/// follows Lightroom's Basic panel: Exposure as a scene gain, Highlights and Shadows at each pixel's
/// local base before that Exposure, then Whites, Blacks and Contrast at its light after it, as scene
/// gains that land on Lightroom's lightness changes through the stock's print (`ManualToneTables`).
/// `2026-10-29-1` is the same but for one read: Highlights and Shadows take the base after Exposure, so
/// Exposure moves which tones they act on, as Lightroom's do not.
public struct ManualRenderSettings: Sendable, Equatable, Hashable, Codable {
    public static let currentVersion = "2026-11-06-1"
    public static let exposedBaseVersion = "2026-10-29-1"
    public static let regionsVersion = "2026-10-09-1"
    public static let identity = try! ManualRenderSettings(adjustments: .identity, referenceStops: 0)

    public let adjustments: ManualAdjustments
    public let referenceStops: Float
    public let version: String
    public var isIdentity: Bool { adjustments.ignoringInactiveState.isIdentity }

    public init(adjustments: ManualAdjustments, referenceStops: Float,
                version: String = Self.currentVersion) throws {
        guard Self.supports(version: version) else { throw ManualDevelopmentError.unsupportedVersion(version) }
        try adjustments.masks.requireRenderable(lightCompiler: version)
        try self.init(recordedAdjustments: adjustments, referenceStops: referenceStops, version: version)
    }

    private init(recordedAdjustments adjustments: ManualAdjustments, referenceStops: Float, version: String) throws {
        guard referenceStops.isFinite, (-32...32).contains(referenceStops) else {
            throw ManualDevelopmentError.invalidReference(referenceStops)
        }
        self.adjustments = adjustments
        self.referenceStops = adjustments.isIdentity ? 0 : (referenceStops == 0 ? 0 : referenceStops)
        self.version = adjustments.isIdentity ? Self.currentVersion : version
    }

    public static func supports(version: String) -> Bool {
        version == currentVersion || version == exposedBaseVersion || version == regionsVersion
    }

    var usesGainTables: Bool { version == Self.currentVersion || version == Self.exposedBaseVersion }

    public var needsToneTables: Bool {
        let a = adjustments
        return usesGainTables && (a.contrast != 0 || a.highlights != 0 || a.shadows != 0
            || a.whites != 0 || a.blacks != 0)
    }

    public var needsToneBase: Bool {
        usesGainTables && (adjustments.highlights != 0 || adjustments.shadows != 0
            || adjustments.masks.masks.contains { $0.scaledValue(for: .highlights) != 0 || $0.scaledValue(for: .shadows) != 0 })
    }

    public var hasEffectiveMasks: Bool {
        adjustments.masks.masks.contains { mask in
            !mask.scaledBalance.isNeutral || ManualAdjustments.Control.allCases.contains { mask.scaledValue(for: $0) != 0 }
        }
    }

    public func toneTables(stock: Stock, settings: DevelopSettings) throws -> ManualToneTables? {
        try validateSupportedVersion()
        guard needsToneTables else { return nil }
        return ManualToneTables(adjustments: adjustments, referenceStops: referenceStops, stock: stock, settings: settings)
    }

    public func validateSupportedVersion() throws {
        guard isIdentity || Self.supports(version: version) else {
            throw ManualDevelopmentError.unsupportedVersion(version)
        }
        try adjustments.curves.validateSupportedVersion()
        try adjustments.masks.requireRenderable(lightCompiler: version)
        try adjustments.presence.validateSupportedVersion()
    }

    private enum CodingKeys: String, CodingKey { case adjustments, referenceStops, version }
    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(recordedAdjustments: values.decode(ManualAdjustments.self, forKey: .adjustments),
                      referenceStops: values.decode(Float.self, forKey: .referenceStops),
                      version: values.decode(String.self, forKey: .version))
    }

    public func applyingScene(to rgb: SIMD3<Float>) throws -> SIMD3<Float> {
        try applyingScene(to: rgb, baseLog2: Self.guideLog2(rgb), tables: nil)
    }

    public func applyingScene(to rgb: SIMD3<Float>, baseLog2: Float, tables: ManualToneTables?) throws -> SIMD3<Float> {
        precondition(tables != nil || !needsToneTables, "\(version)'s tone controls need their tables")
        return applyingScene(to: rgb, baseLog2: baseLog2, tables: tables, parameters: try parameters(tables: tables))
    }

    func applyingScene(to rgb: SIMD3<Float>, baseLog2: Float, tables: ManualToneTables?,
                       parameters p: ManualCurveParameters) -> SIMD3<Float> {
        guard p.sceneActive != 0 else { return rgb }
        let exposed = rgb * p.exposureGain
        if p.sceneTables != 0 {
            guard let tables, p.localActive != 0 || p.globalActive != 0 else { return exposed }
            let local = p.localActive != 0 ? tables.value(tables.local, at: baseLog2 + p.baseOffset) : 0
            let global = p.globalActive != 0 ? tables.value(tables.global, at: Self.guideLog2(rgb) + p.guideOffset + local) : 0
            return exposed * exp2(local + global)
        }
        guard p.highlights != 0 || p.shadows != 0 else { return exposed }
        let luminance = Self.luminance(exposed)
        let guarded = sqrt(luminance * luminance + Self.sceneEpsilon * Self.sceneEpsilon)
        let stops = log2(guarded / p.sceneReference)
        let shift = p.highlights * Self.logistic((stops - 1) * 0.5)
            + p.shadows * Self.logistic(-(stops + 1) * 0.5)
        return exposed * exp2(shift)
    }

    public func applyingPrint(to rgb: SIMD3<Float>) throws -> SIMD3<Float> {
        let curves = adjustments.curves.hasEffect ? try adjustments.curves.compiled() : nil
        return applyingPrint(to: rgb, parameters: try parameters, curves: curves)
    }

    func applyingPrint(to rgb: SIMD3<Float>, parameters p: ManualCurveParameters,
                       curves: CompiledToneCurves?) -> SIMD3<Float> {
        guard p.printActive != 0 else {
            return curves?.applying(to: rgb) ?? rgb
        }
        let luminance = Self.luminance(rgb)
        let curve = Self.contrastCurve(luminance, exponent: p.contrastSlope)
        let span = p.whiteEndpoint - p.blackEndpoint
        let mapped = p.blackEndpoint + span * curve
        let contrastGain = Self.contrastGain(luminance, exponent: p.contrastSlope)
        let blend: Float = luminance > 0
            ? Self.smoothstep(0, 0.02, p.blackEndpoint < 0 ? max(mapped, 0) : luminance) : 0
        let endpointGain: Float = luminance > 0 ? p.blackEndpoint * blend / luminance : 0
        let print = rgb * (span * contrastGain + endpointGain)
            + SIMD3<Float>(repeating: p.blackEndpoint * (1 - blend))
        return curves?.applying(to: print) ?? print
    }

    public static func luminance(_ rgb: SIMD3<Float>) -> Float {
        rgb.x * Rec2020.luma.x + rgb.y * Rec2020.luma.y + rgb.z * Rec2020.luma.z
    }

    public static func guideLog2(_ rgb: SIMD3<Float>) -> Float { ToneBaseField.guide(rgb) }

    static let sceneEpsilon: Float = 1e-6
    private static func logistic(_ x: Float) -> Float { 1 / (1 + exp(-x)) }
    private static func smoothstep(_ low: Float, _ high: Float, _ value: Float) -> Float {
        let t = min(max((value - low) / (high - low), 0), 1)
        return t * t * (3 - 2 * t)
    }
    private static func contrastCurve(_ luminance: Float, exponent k: Float) -> Float {
        if k == 1 { return luminance }
        if luminance <= 0 { return luminance / k }
        if luminance >= 1 { return 1 + (luminance - 1) / k }
        let pivot: Float = 0.18
        if luminance <= pivot {
            let t = luminance / pivot
            return pivot * t / (k + (1 - k) * t)
        }
        let t = (1 - luminance) / (1 - pivot)
        return 1 - (1 - pivot) * t / (k + (1 - k) * t)
    }

    private static func contrastGain(_ luminance: Float, exponent k: Float) -> Float {
        if k == 1 { return 1 }
        if luminance <= 0 { return 1 / k }
        if luminance <= 0.18 { return 1 / (k + (1 - k) * luminance / 0.18) }
        return contrastCurve(luminance, exponent: k) / luminance
    }

    var parameters: ManualCurveParameters { get throws { try parameters(tables: nil) } }

    func parameters(tables: ManualToneTables?) throws -> ManualCurveParameters {
        try validateSupportedVersion()
        let a = adjustments
        var p = ManualCurveParameters(exposureGain: exp2(a.exposureEV), sceneReference: 0.18 * exp2(-referenceStops))
        guard usesGainTables else {
            p.highlights = a.highlights * 0.015; p.shadows = a.shadows * 0.015
            p.contrastSlope = exp2(a.contrast * 0.01)
            p.whiteEndpoint = 1 + a.whites * 0.002
            p.blackEndpoint = a.blacks * 0.0004
            p.sceneActive = a.exposureEV != 0 || a.highlights != 0 || a.shadows != 0 ? 1 : 0
            p.printActive = a.contrast != 0 || a.whites != 0 || a.blacks != 0 ? 1 : 0
            return p
        }
        p.sceneTables = 1
        p.sceneActive = a.exposureEV != 0 || needsToneTables ? 1 : 0
        if let tables {
            p.globalActive = tables.globalActive ? 1 : 0
            p.localActive = tables.localActive ? 1 : 0
            p.tableCount = UInt32(tables.global.count)
            p.tableStart = tables.start
            p.tableScale = 1 / tables.step
        }
        p.guideOffset = a.exposureEV + referenceStops - log2(Float(0.18))
        p.baseOffset = version == Self.exposedBaseVersion ? p.guideOffset : referenceStops - log2(Float(0.18))
        return p
    }
}

struct ManualCurveParameters: Sendable {
    var exposureGain: Float
    var sceneReference: Float
    var highlights: Float = 0
    var shadows: Float = 0
    var contrastSlope: Float = 1
    var whiteEndpoint: Float = 1
    var blackEndpoint: Float = 0
    var sceneActive: UInt32 = 0
    var printActive: UInt32 = 0
    var sceneTables: UInt32 = 0
    var localActive: UInt32 = 0
    var globalActive: UInt32 = 0
    var tableCount: UInt32 = 0
    var tableStart: Float = 0
    var tableScale: Float = 0
    var guideOffset: Float = 0
    var baseOffset: Float = 0
}

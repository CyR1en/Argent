import Foundation

/// What a pixel's masks add up to, for each of the six Light controls: the sum over the masks of
/// coverage × Amount × value (`sX = Σ c·A·V`, docs/masking-plan.md section 4). Lightroom's law, measured
/// bit-exact: partial coverage and Amount scale the slider, overlapping masks add sliders, and the
/// tone function is evaluated once on the sum. So the sum is all the evaluation ever sees.
public struct LocalSliders: Sendable, Equatable, Hashable {
    public var exposureEV: Float
    public var contrast: Float
    public var highlights: Float
    public var shadows: Float
    public var whites: Float
    public var blacks: Float

    public static let zero = LocalSliders()
    public var isZero: Bool { self == .zero }

    public init(exposureEV: Float = 0, contrast: Float = 0, highlights: Float = 0, shadows: Float = 0,
                whites: Float = 0, blacks: Float = 0) {
        self.exposureEV = exposureEV
        self.contrast = contrast
        self.highlights = highlights
        self.shadows = shadows
        self.whites = whites
        self.blacks = blacks
    }

    public mutating func add(_ mask: LocalSliders, coverage: Float, amount: Float) {
        exposureEV += coverage * (amount * mask.exposureEV)
        contrast += coverage * (amount * mask.contrast)
        highlights += coverage * (amount * mask.highlights)
        shadows += coverage * (amount * mask.shadows)
        whites += coverage * (amount * mask.whites)
        blacks += coverage * (amount * mask.blacks)
    }

    public init(summing masks: [(mask: LocalSliders, coverage: Float, amount: Float)]) {
        self.init()
        for entry in masks { add(entry.mask, coverage: entry.coverage, amount: entry.amount) }
    }
}

/// - Contrast, Whites and Blacks are `LightroomLocalToneTargets`' rows, not the panel's: a mask's are
///   fixed curves of lightness and the panel's adapt to the frame (3 to 10 rms L* apart).
/// - Highlights and Shadows are the panel's own gain times k(|s|), by control and sign: Lightroom's
///   are the panel's at ±100 and stronger between. They read the unexposed base, whatever the panel's
///   compiler does, and clamp at ±100, where they saturate.
/// - A panel and a mask on Highlights or Shadows move along one row, from the panel's value to the
///   sum, as Lightroom adds their sliders. Two tables added would fall: where the base follows the
///   pixel, panel −50 and mask −50 reverse smooth highlights by 3.8 L* on Portra 160.
/// - Whites with Blacks below 0 is one levels stretch in lightness, black point from Blacks and white
///   point from Whites: Lightroom's own form, 0.63 rms against 2.88 for the two tables in sequence.
///   Otherwise the two tables in sequence are what was measured: a single control keeps its measured
///   curve (a stretch is only within ±1 L* of it), and Blacks above 0 is Whites, then a lift.
public struct LocalScene: Sendable, Equatable {
    public enum Layout {
        public static let samples = ManualToneTables.sampleCount
        public static let knots = 17
        public static let tableFloats = knots * samples
        public static let highlights = 0
        public static let shadows = highlights + tableFloats
        public static let contrast = shadows + tableFloats
        public static let whites = contrast + tableFloats
        public static let blacks = whites + tableFloats
        public static let regularized = blacks + tableFloats
        public static let inverse = regularized + samples
        public static let inverseCount = 1401
        public static let inverseStart: Float = -20
        public static let inverseScale: Float = 10
        public static let blackPoint = inverse + inverseCount
        public static let outputFloor = blackPoint + knots
        public static let whitePoint = outputFloor + knots
        public static let count = whitePoint + knots
    }

    public struct Axis: Sendable, Equatable {
        public let start: Float
        public let spacing: Float
        public var last: Float { start + spacing * Float(Layout.knots - 1) }
        public func value(atKnot knot: Int) -> Float { start + spacing * Float(knot) }

        @inline(__always) func position(_ value: Float) -> (low: Int, high: Int, fraction: Float) {
            let scaled = (value - start) / spacing
            let position = scaled.isNaN ? 0 : min(max(scaled, 0), Float(Layout.knots - 1))
            let low = Int(position)
            return (low, min(low + 1, Layout.knots - 1), position - Float(low))
        }
    }

    public static let saturatingAxis = Axis(start: -100, spacing: 12.5)
    public static let extendingAxis = Axis(start: -200, spacing: 25)

    public enum Table: CaseIterable, Sendable {
        case highlights, shadows, contrast, whites, blacks

        public var offset: Int {
            switch self {
            case .highlights: Layout.highlights
            case .shadows: Layout.shadows
            case .contrast: Layout.contrast
            case .whites: Layout.whites
            case .blacks: Layout.blacks
            }
        }
        public var axis: Axis {
            switch self {
            case .highlights, .shadows: LocalScene.saturatingAxis
            case .contrast, .whites, .blacks: LocalScene.extendingAxis
            }
        }
    }

    /// The summed Exposure's limit in stops. Sixteen masks at ±5 EV and Amount 2 sum to ±160, past
    /// `Float`'s range as a gain, and a zero channel times an infinite gain is NaN. The film's whole
    /// range is under 21 stops, so a limit this far out changes nothing a print can show.
    public static let exposureLimit: Float = 32
    public static let gainLimit: Float = 8
    public static let stretchBlendWidth: Float = 25
    private static let logMidGray = log2(Float(0.18))

    public let tables: [Float]
    public let referenceStops: Float
    public let start: Float
    public let step: Float

    public var byteCount: Int { tables.count * MemoryLayout<Float>.stride }
    public var referenceOffset: Float { referenceStops - Self.logMidGray }

    public init(referenceStops: Float, stock: Stock, settings: DevelopSettings) {
        let neutral = ManualToneTables.Transfer(referenceStops: referenceStops, stock: stock, settings: settings)
        self.referenceStops = referenceStops
        start = neutral.start
        step = neutral.step

        let samples = Layout.samples
        tables = [Float](unsafeUninitializedCapacity: Layout.count) { outBuf, initialized in
            let dst = outBuf.baseAddress!
            neutral.regularized.withUnsafeBufferPointer { regBuf in
                neutral.xs.withUnsafeBufferPointer { xsBuf in
                    var cursor = 0
                    let local: [(rows: [[Float]], negative: [Float], positive: [Float])] = [
                        (LightroomToneTargets.highlights, LightroomLocalToneTargets.highlightsScaleNegative, LightroomLocalToneTargets.highlightsScalePositive),
                        (LightroomToneTargets.shadows, LightroomLocalToneTargets.shadowsScaleNegative, LightroomLocalToneTargets.shadowsScalePositive),
                    ]
                    for control in local {
                        for knot in 0..<Layout.knots {
                            let value = Self.saturatingAxis.value(atKnot: knot)
                            if let target = ManualToneTables.Target(control.rows, value: value) {
                                let k = Self.scale(at: value, negative: control.negative, positive: control.positive)
                                ManualToneTables.writeGains(target: target, scale: k, regularized: regBuf, xs: xsBuf,
                                                            step: neutral.step, into: dst.advanced(by: cursor))
                            } else {
                                dst.advanced(by: cursor).initialize(repeating: 0, count: samples)
                            }
                            cursor += samples
                        }
                    }
                    for rows in [LightroomLocalToneTargets.contrast, LightroomLocalToneTargets.whites, LightroomLocalToneTargets.blacks] {
                        for knot in 0..<Layout.knots {
                            let value = Self.extendingAxis.value(atKnot: knot)
                            if let target = ManualToneTables.Target(rows, value: value,
                                                                    values: LightroomLocalToneTargets.values,
                                                                    lightness: LightroomLocalToneTargets.lightness) {
                                ManualToneTables.writeGains(target: target, scale: 1, regularized: regBuf, xs: xsBuf,
                                                            step: neutral.step, into: dst.advanced(by: cursor))
                            } else {
                                dst.advanced(by: cursor).initialize(repeating: 0, count: samples)
                            }
                            cursor += samples
                        }
                    }
                    dst.advanced(by: cursor).initialize(from: regBuf.baseAddress!, count: samples)
                    cursor += samples

                    let tPtr = regBuf.baseAddress!
                    let last = samples - 1
                    let t0 = tPtr[0], tLast = tPtr[last]
                    let nStart = neutral.start, nStep = neutral.step
                    let minSlope = ManualToneTables.minimumSlope
                    var low = 0
                    for i in 0..<Layout.inverseCount {
                        let lightness = Layout.inverseStart + Float(i) / Layout.inverseScale
                        let inv: Float
                        if lightness <= t0 {
                            inv = nStart + (lightness - t0) / minSlope
                        } else if lightness >= tLast {
                            inv = nStart + Float(last) * nStep + (lightness - tLast) / minSlope
                        } else {
                            while low < last &- 1 && tPtr[low &+ 1] <= lightness { low &+= 1 }
                            inv = nStart + (Float(low) + (lightness - tPtr[low]) / (tPtr[low &+ 1] - tPtr[low])) * nStep
                        }
                        dst[cursor] = inv
                        cursor += 1
                    }
                    for row in [LightroomLocalToneTargets.blackPoint, LightroomLocalToneTargets.outputFloor, LightroomLocalToneTargets.whitePoint] {
                        row.withUnsafeBufferPointer { rowBuf in
                            dst.advanced(by: cursor).initialize(from: rowBuf.baseAddress!, count: rowBuf.count)
                            cursor += rowBuf.count
                        }
                    }
                }
            }
            initialized = Layout.count
        }
    }

    init(_ scene: LocalScene, tables: [Float]) {
        self.tables = tables
        referenceStops = scene.referenceStops
        start = scene.start
        step = scene.step
    }

    static func scale(at value: Float, negative: [Float], positive: [Float]) -> Float {
        let scales = value < 0 ? negative : positive, sizes = LightroomLocalToneTargets.scaleMagnitudes
        let size = abs(value)
        if size <= sizes[0] { return scales[0] }
        let upper = sizes.firstIndex { $0 >= size } ?? sizes.count - 1
        let t = (size - sizes[upper - 1]) / (sizes[upper] - sizes[upper - 1])
        return scales[upper - 1] + (scales[upper] - scales[upper - 1]) * t
    }

    public func gain(_ table: Table, at level: Float, value: Float) -> Float {
        let row = table.axis.position(value)
        let (low, fraction) = levelPosition(level)
        let first = table.offset + row.low * Layout.samples + low
        let second = table.offset + row.high * Layout.samples + low
        let a = tables[first] + (tables[first + 1] - tables[first]) * fraction
        let b = tables[second] + (tables[second + 1] - tables[second]) * fraction
        return a + (b - a) * row.fraction
    }

    @inline(__always) private func levelPosition(_ level: Float) -> (low: Int, fraction: Float) {
        let last = Float(Layout.samples - 1)
        let scaled = (level - start) * (1 / step)
        let position = scaled.isNaN ? 0 : min(max(scaled, 0), last)
        let low = min(Int(position), Layout.samples - 2)
        return (low, position - Float(low))
    }

    func lightness(at level: Float) -> Float {
        let (low, fraction) = levelPosition(level)
        let a = tables[Layout.regularized + low], b = tables[Layout.regularized + low + 1]
        let inside = min(max(level, start), start + Float(Layout.samples - 1) * step)
        return a + (b - a) * fraction + (level - inside) * ManualToneTables.minimumSlope
    }

    func stops(atLightness lightness: Float) -> Float {
        let scaled = (lightness - Layout.inverseStart) * Layout.inverseScale
        let position = scaled.isNaN ? 0 : min(max(scaled, 0), Float(Layout.inverseCount - 1))
        let low = min(Int(position), Layout.inverseCount - 2)
        let a = tables[Layout.inverse + low], b = tables[Layout.inverse + low + 1]
        return a + (b - a) * (position - Float(low))
    }

    private func row(_ offset: Int, at value: Float) -> Float {
        let p = Self.extendingAxis.position(value)
        let a = tables[offset + p.low], b = tables[offset + p.high]
        return a + (b - a) * p.fraction
    }

    public func stretchGain(at level: Float, whites: Float, blacks: Float) -> Float {
        let black = row(Layout.blackPoint, at: blacks), white = row(Layout.whitePoint, at: whites)
        let v = (lightness(at: level) - black) / (white - black)
        let c = min(max(v, 0), 1)
        let aim = 100 * c + 100 * ManualToneTables.minimumTargetSlope * (v - c)
        return ManualToneTables.limited(stops(atLightness: aim) - level)
    }

    public func jointGain(at level: Float, whites: Float, blacks: Float) -> Float {
        let stretch = stretchGain(at: level, whites: whites, blacks: blacks)
        let size = min(abs(whites), abs(blacks))
        guard size < Self.stretchBlendWidth else { return stretch }
        let first = gain(.whites, at: level, value: whites)
        let sequence = first + gain(.blacks, at: level + first, value: blacks)
        let u = size / Self.stretchBlendWidth
        return sequence + (stretch - sequence) * (u * u * (3 - 2 * u))
    }

    /// A mask's Highlights or Shadows over the panel's: `G(level, P + s) − G(level, P) · (1 − w + w / k(P))`,
    /// `w = clamp(|s| / |P|, 0, 1)`, written with `fade = 1 / k(P) − 1`. The axis clamps the sum, so past
    /// ±100 it saturates, as Lightroom's does. With no panel value it is the row at the mask's value
    /// and reads nothing more.
    private func move(_ table: Table, at level: Float, panel: Float, fade: Float, mask: Float) -> Float {
        let moved = gain(table, at: level, value: panel + mask)
        guard panel != 0 else { return moved }
        return moved - gain(table, at: level, value: panel) * (1 + min(abs(mask) / abs(panel), 1) * fade)
    }

    public struct Panel: Sendable, Equatable {
        public let exposureEV: Float
        public let exposureGain: Float
        public let highlights: Float
        public let shadows: Float
        public let highlightsFade: Float
        public let shadowsFade: Float
        public let tables: ManualToneTables?
        let localActive: Bool
        let globalActive: Bool

        public static let none = Panel(exposureEV: 0, exposureGain: 1, highlights: 0, shadows: 0, tables: nil, localActive: false, globalActive: false)

        private init(exposureEV: Float, exposureGain: Float, highlights: Float, shadows: Float,
                     tables: ManualToneTables?, localActive: Bool, globalActive: Bool) {
            self.exposureEV = exposureEV
            self.exposureGain = exposureGain
            self.highlights = highlights
            self.shadows = shadows
            highlightsFade = highlights == 0 ? 0 : 1 / LocalScene.scale(at: highlights, negative: LightroomLocalToneTargets.highlightsScaleNegative,
                                                                        positive: LightroomLocalToneTargets.highlightsScalePositive) - 1
            shadowsFade = shadows == 0 ? 0 : 1 / LocalScene.scale(at: shadows, negative: LightroomLocalToneTargets.shadowsScaleNegative,
                                                                  positive: LightroomLocalToneTargets.shadowsScalePositive) - 1
            self.tables = tables
            self.localActive = localActive
            self.globalActive = globalActive
        }

        public init(_ manual: ManualRenderSettings, tables: ManualToneTables?) throws {
            let p = try manual.parameters(tables: tables)
            guard manual.isIdentity || p.sceneTables != 0 else { throw ManualDevelopmentError.unsupportedVersion(manual.version) }
            precondition(tables != nil || !manual.needsToneTables, "\(manual.version)'s tone controls need their tables")
            self.init(exposureEV: manual.adjustments.exposureEV, exposureGain: p.exposureGain,
                      highlights: manual.adjustments.highlights, shadows: manual.adjustments.shadows, tables: tables,
                      localActive: p.localActive != 0, globalActive: p.globalActive != 0)
        }
    }

    public func gain(x: Float, xb: Float, sliders s: LocalSliders, panel: Panel) -> Float {
        precondition(panel.tables.map { $0.start == start && $0.step == step } ?? true, "the panel's tables are for another transfer")
        let levelOffset = panel.exposureEV + referenceStops - Self.logMidGray
        let u = x + levelOffset + Self.exposure(s)
        let ub = xb + referenceOffset
        var t: Float = 0
        if panel.localActive, let tables = panel.tables { t = tables.value(tables.local, at: ub) }
        if s.highlights != 0 { t += move(.highlights, at: ub, panel: panel.highlights, fade: panel.highlightsFade, mask: s.highlights) }
        if s.shadows != 0 { t += move(.shadows, at: ub, panel: panel.shadows, fade: panel.shadowsFade, mask: s.shadows) }
        if panel.globalActive, let tables = panel.tables { t += tables.value(tables.global, at: u + t) }
        if s.contrast != 0 { t += gain(.contrast, at: u + t, value: s.contrast) }
        if s.whites != 0 && s.blacks < 0 {
            t += jointGain(at: u + t, whites: s.whites, blacks: s.blacks)
        } else {
            if s.whites != 0 { t += gain(.whites, at: u + t, value: s.whites) }
            if s.blacks != 0 { t += gain(.blacks, at: u + t, value: s.blacks) }
        }
        return min(max(t, -Self.gainLimit), Self.gainLimit)
    }

    public func applying(to rgb: SIMD3<Float>, baseLog2: Float, sliders: LocalSliders, panel: Panel) -> SIMD3<Float> {
        let t = gain(x: ManualRenderSettings.guideLog2(rgb), xb: baseLog2, sliders: sliders, panel: panel)
        return rgb * panel.exposureGain * exp2(Self.exposure(sliders)) * exp2(t)
    }

    @inline(__always) private static func exposure(_ s: LocalSliders) -> Float {
        min(max(s.exposureEV, -exposureLimit), exposureLimit)
    }
}

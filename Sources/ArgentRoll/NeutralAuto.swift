import ArgentCore
import Foundation

/// Auto-development rules specific to the Neutral digital stock (`argent-neutral`):
///
/// - Mood-preserving white balance: removes unwanted green/magenta and cool casts, trims mild
///   warmth, and leaves the red-blue balance of strongly warm light (such as sunsets) alone.
/// - Subtle social-ready polish: adds a small Vibrance (+12) and Clarity (+8) lift when Neutral
///   develops in Auto mode; `PresencePrint` protects skin tones via its Oklab skin-hue mask.
public enum NeutralAuto {
    public static let stockID = "argent-neutral"

    /// Small green-against-magenta shifts within `greenMagentaDeadband` stops (~6 mired) are
    /// normal scene/foliage bounce and left untouched so neutral walls and skin never turn pink.
    public static let greenMagentaDeadband: Float = 0.06
    /// Share of green-against-magenta cast above the deadband removed (fluorescent / LED tint).
    public static let greenMagentaShare: Float = 0.60
    /// Bound on green-against-magenta correction, in stops (~26 mired).
    public static let greenMagentaLimit: Float = 0.25
    /// Small red-against-blue shifts within `redBlueDeadband` stops (~12 mired) are normal
    /// daylight/sky variance and left untouched so blue skies and neutral walls keep camera color.
    public static let redBlueDeadband: Float = 0.12
    /// Share of cool (blue) cast above the deadband removed, bounded by `coolLimit` stops so
    /// bright blue skies do not warm sunny landscapes into yellow.
    public static let coolShare: Float = 0.45
    public static let coolLimit: Float = 0.35
    /// Mild warm casts up to `warmMoodKnee` stops are trimmed at `mildWarmShare`. The correction
    /// fades to zero at `warmMoodThreshold` stops so strong golden-hour and sunset light keeps
    /// its red-blue balance.
    public static let mildWarmShare: Float = 0.55
    public static let warmMoodKnee: Float = 0.45
    public static let warmMoodThreshold: Float = 0.75
    public static let indoorWarmShare: Float = 0.85
    public static let indoorWarmLimit: Float = 3.5
    static let legacy2026_12_05_1IndoorWarmLimit: Float = 2.1

    /// Subtle auto polish applied to Neutral in Auto mode, kept apart from manual edits so user
    /// Presence adjustments stack cleanly on top of Auto without losing the polish.
    public static let polishVibrance: Float = 12
    public static let polishClarity: Float = 8
    public static let polishPresence: Presence = try! Presence([
        .vibrance: polishVibrance,
        .clarity: polishClarity,
    ])

    public static func isNeutral(_ stock: Stock) -> Bool {
        stock.id == stockID
    }

    /// The share of `cast` Neutral's Auto white balance takes out: ignores minor foliage/daylight
    /// variance inside its deadbands, cleans genuine fluorescent and cold casts gently without
    /// warming blue skies, trims mild indoor warmth, and preserves golden-hour / sunset warmth.
    public static func whiteBalanceCorrection(for cast: SIMD3<Float>, indoor: Float = 0) -> SIMD3<Float> {
        whiteBalanceCorrection(for: cast, indoor: indoor, indoorWarmLimit: indoorWarmLimit)
    }

    static func legacy2026_12_05_1WhiteBalanceCorrection(for cast: SIMD3<Float>, indoor: Float = 0) -> SIMD3<Float> {
        whiteBalanceCorrection(for: cast, indoor: indoor, indoorWarmLimit: legacy2026_12_05_1IndoorWarmLimit)
    }

    private static func whiteBalanceCorrection(for cast: SIMD3<Float>, indoor: Float,
                                               indoorWarmLimit: Float) -> SIMD3<Float> {
        let (redBlue, greenMagenta) = AutoBalance.axes(cast)
        guard redBlue.isFinite, greenMagenta.isFinite else { return .zero }
        let locus = GrayGamut.locusGreenMagenta(redBlue: redBlue)
        let locusShare: Float = locus > 0 ? min(max(greenMagenta, 0), locus)
            : locus < 0 ? max(min(greenMagenta, 0), locus) : 0
        let duv = greenMagenta - locusShare
        let gmExcess = max(abs(duv) - greenMagentaDeadband, 0)
        let gmSign: Float = duv >= 0 ? 1 : -1
        let duvGM = gmSign * min(greenMagentaShare * gmExcess, greenMagentaLimit)
        let moodRB: Float
        if abs(redBlue) <= redBlueDeadband {
            moodRB = 0
        } else if redBlue < 0 {
            let coolExcess = -redBlue - redBlueDeadband
            moodRB = -min(coolShare * coolExcess, coolLimit)
        } else if redBlue <= warmMoodKnee {
            moodRB = mildWarmShare * (redBlue - redBlueDeadband)
        } else if redBlue < warmMoodThreshold {
            let base = mildWarmShare * (warmMoodKnee - redBlueDeadband)
            let t = (warmMoodThreshold - redBlue) / (warmMoodThreshold - warmMoodKnee)
            moodRB = base * t * t * (3 - 2 * t)
        } else {
            moodRB = 0
        }
        let weight = min(max(indoor.isFinite ? indoor : 0, 0), 1)
        let indoorRB: Float = redBlue > redBlueDeadband
            ? min(indoorWarmShare * (redBlue - redBlueDeadband), indoorWarmLimit) : moodRB
        let rb = moodRB + (indoorRB - moodRB) * weight
        let planckGM = redBlue != 0 ? (rb / redBlue) * locusShare : 0
        return AutoBalance.cast(redBlue: rb, greenMagenta: planckGM + duvGM)
    }

    static func legacy2026_11_28WhiteBalanceCorrection(for cast: SIMD3<Float>) -> SIMD3<Float> {
        let (redBlue, greenMagenta) = AutoBalance.axes(cast)
        let gmExcess = max(abs(greenMagenta) - greenMagentaDeadband, 0)
        let gmSign: Float = greenMagenta >= 0 ? 1 : -1
        let gm = gmSign * min(greenMagentaShare * gmExcess, greenMagentaLimit)
        let rb: Float
        if abs(redBlue) <= redBlueDeadband {
            rb = 0
        } else if redBlue < 0 {
            let coolExcess = -redBlue - redBlueDeadband
            rb = -min(coolShare * coolExcess, coolLimit)
        } else if redBlue <= warmMoodKnee {
            rb = mildWarmShare * (redBlue - redBlueDeadband)
        } else if redBlue < warmMoodThreshold {
            let base = mildWarmShare * (warmMoodKnee - redBlueDeadband)
            let t = (warmMoodThreshold - redBlue) / (warmMoodThreshold - warmMoodKnee)
            rb = base * t * t * (3 - 2 * t)
        } else {
            rb = 0
        }
        return AutoBalance.cast(redBlue: rb, greenMagenta: gm)
    }

    /// Filtration and tuning frozen for edits pinned to the 2026-10-09-1 resolver.
    static func legacyWhiteBalanceCorrection(for cast: SIMD3<Float>) -> SIMD3<Float> {
        let greenMagentaDeadband: Float = 0.06
        let greenMagentaShare: Float = 0.60
        let greenMagentaLimit: Float = 0.25
        let redBlueDeadband: Float = 0.12
        let coolShare: Float = 0.45
        let coolLimit: Float = 0.35
        let mildWarmShare: Float = 0.55
        let warmMoodKnee: Float = 0.45
        let warmMoodLimit: Float = 0.32

        let (redBlue, greenMagenta) = AutoBalance.axes(cast)
        let gmExcess = max(abs(greenMagenta) - greenMagentaDeadband, 0)
        let gmSign: Float = greenMagenta >= 0 ? 1 : -1
        let gm = gmSign * min(greenMagentaShare * gmExcess, greenMagentaLimit)
        let rb: Float
        if abs(redBlue) <= redBlueDeadband {
            rb = 0
        } else if redBlue < 0 {
            let coolExcess = -redBlue - redBlueDeadband
            rb = -min(coolShare * coolExcess, coolLimit)
        } else if redBlue <= warmMoodKnee {
            rb = mildWarmShare * (redBlue - redBlueDeadband)
        } else {
            let base = mildWarmShare * (warmMoodKnee - redBlueDeadband)
            let headroom = max(warmMoodLimit - base, 0)
            let excess = redBlue - warmMoodKnee
            let soft = headroom > 0 ? headroom * (excess / (excess + headroom / mildWarmShare)) : 0
            rb = min(base + soft, warmMoodLimit)
        }
        return AutoBalance.cast(redBlue: rb, greenMagenta: gm)
    }

    /// Automatic Presence finish for `stock` in Auto mode: subtle skin-protected vibrance and
    /// clarity for Neutral, identity for all film stocks.
    public static func autoPresence(for stock: Stock, referenceStops: Float) -> AutoPresence {
        guard isNeutral(stock) else { return .identity }
        return AutoPresence(presence: polishPresence, referenceStops: referenceStops)
    }
}

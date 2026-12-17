import ArgentCore
import Foundation

public enum NeutralAuto {
    public static let stockID = "argent-neutral"

    public static let greenMagentaDeadband: Float = 0.06
    public static let greenMagentaShare: Float = 0.60
    public static let greenMagentaLimit: Float = 0.25
    public static let redBlueDeadband: Float = 0.12
    public static let coolShare: Float = 0.45
    public static let coolLimit: Float = 0.35
    public static let mildWarmShare: Float = 0.55
    public static let warmMoodKnee: Float = 0.45
    public static let warmMoodThreshold: Float = 0.75
    public static let indoorWarmShare: Float = 0.85
    public static let indoorWarmLimit: Float = 3.5
    static let legacy2026_12_05_1IndoorWarmLimit: Float = 2.1

    public static let polishVibrance: Float = 12
    public static let polishClarity: Float = 8
    public static let polishPresence: Presence = try! Presence([
        .vibrance: polishVibrance,
        .clarity: polishClarity,
    ])

    public static func isNeutral(_ stock: Stock) -> Bool {
        stock.id == stockID
    }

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

    public static func autoPresence(for stock: Stock, referenceStops: Float) -> AutoPresence {
        guard isNeutral(stock) else { return .identity }
        return AutoPresence(presence: polishPresence, referenceStops: referenceStops)
    }
}

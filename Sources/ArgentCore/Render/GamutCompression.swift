import Foundation

/// ACES Reference Gamut Compression v1.0's curve, with Argent's scene threshold and limits.
/// See https://github.com/ampas/aces-dev/blob/v1.3/transforms/ctl/lmt/LMT.Academy.ReferenceGamutCompress.ctl.
/// Limits come from the CIE 1931 2-degree locus in Rec.2020, derived and pinned in
/// bake/argent_bake/gamut.py. Applied before Negative LUT log encoding, never to the print.
public enum GamutCompression {
    public static let threshold: Float = 0.90
    public static let power: Float = 1.2
    public static let limits = SIMD3<Float>(1.3964, 1.1686, 1.0246)

    // The shoulder scale depends on the channel limits alone. Pay for the nested powers once.
    private static let scales: SIMD3<Float> = {
        var result = SIMD3<Float>.zero
        for c in 0..<3 {
            let width = limits[c] - threshold
            result[c] = width / pow(pow((1 - threshold) / width, -power) - 1, 1 / power)
        }
        return result
    }()

    public static func compress(_ rgb: SIMD3<Float>) -> SIMD3<Float> {
        let ach = rgb.max()
        guard ach > 0 else { return rgb }
        // Channels above one eighth of the peak have distance at most 0.875
        // to rounding, safely inside the 0.90 knee even for very dark samples.
        if rgb.min() > ach * 0.125 { return rgb }
        let distance = (ach - rgb) / ach
        guard any(distance .> threshold) else { return rgb }
        var result = rgb
        for channel in 0..<3 where distance[channel] > threshold {
            let scale = scales[channel]
            let nd = (distance[channel] - threshold) / scale
            let cd = threshold + scale * nd / pow(1 + pow(nd, power), 1 / power)
            result[channel] = ach - cd * ach
        }
        return result
    }
}

import Foundation

/// Sony meters middle gray about 3.6 stops under saturation of the green channel,
/// and Apple's linear decode at `baselineExposure` 0 puts a metered mid-tone near 0.080.
///
/// The a7 IV states its ISO as a recommended exposure index (Sony's specification; Exif
/// SensitivityType 2 in every file), which CIPA DC-004 defines by an average focal-plane
/// exposure of 10/ISO lux-seconds for a uniform subject. At DXOMARK's measured saturation, ISO 68
/// at a setting of 100, and the decode's green full scale of 1.0035, that puts a metered mid-tone
/// at 0.088.
public enum ExposureAnchor {
    public static let decodedMidTone: Float = 0.080
    public static let filmMidGray: Float = 0.18

    /// Below ISO 100 the sensor keeps ISO 100's gain, so the same metering leaves a raw
    /// value brighter by 100/ISO: ISO 100 is the a7 IV's lowest standard setting and 50 an
    /// extended one in Sony's specification.
    public static func gainStops(baselineExposure: Float = 0, iso: Float? = nil) -> Float {
        var lowISOStops: Float = 0
        if let iso, iso > 0 {
            lowISOStops = max(0, log2(100 / iso))
        }
        return log2(filmMidGray / decodedMidTone) - baselineExposure - lowISOStops
    }
}

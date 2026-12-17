import ArgentCore
import Foundation

public enum RollSmoothing {
    public static let pull: Float = 0.5
    public static let maximumDeviation: Float = 1.0 / 3
    public static let maximumToneDeviation: Float = 0.2
    public static let timeGap: TimeInterval = 120
    public static let evJump: Double = 1
    public static let histogramDistance: Float = 0.5
    public static let whiteBalanceMired: Float = 20

    public static func clusters(_ frames: [Frame], analyses: [URL: ExposureAnalysis]) -> [[Frame]] {
        var clusters: [[Frame]] = []
        var previous: Frame?
        for frame in frames {
            if let last = previous, !splits(last, frame, analyses: analyses), !clusters.isEmpty {
                clusters[clusters.count - 1].append(frame)
            } else {
                clusters.append([frame])
            }
            previous = frame
        }
        return clusters
    }

    public static func splits(_ last: Frame, _ next: Frame, analyses: [URL: ExposureAnalysis]) -> Bool {
        if captureBoundary(last, next, analyses: analyses) { return true }
        guard let p = analyses[last.url], let q = analyses[next.url] else { return false }
        return p.histogramDistance(to: q).map { $0 > histogramDistance } ?? false
    }

    static func captureBoundary(_ last: Frame, _ next: Frame, analyses: [URL: ExposureAnalysis]) -> Bool {
        guard let a = last.info.captureDate, let b = next.info.captureDate, abs(b.timeIntervalSince(a)) <= timeGap
        else { return true }
        if let x = last.info.sceneEV100, let y = next.info.sceneEV100, abs(x - y) > evJump { return true }
        if let x = last.info.flashFired, let y = next.info.flashFired, x != y { return true }
        guard let p = analyses[last.url], let q = analyses[next.url] else { return false }
        if let x = p.asShotTemperature, let y = q.asShotTemperature, x > 0, y > 0,
           abs(1e6 / x - 1e6 / y) > whiteBalanceMired { return true }
        return false
    }

    public static func levels(_ frames: [Frame], analyses: [URL: ExposureAnalysis]) -> [URL: Float] {
        aims(frames, analyses: analyses).mapValues(\.level)
    }

    public static func aims(_ frames: [Frame], analyses: [URL: ExposureAnalysis]) -> [URL: PrintAim] {
        var aims: [URL: PrintAim] = [:]
        for cluster in clusters(frames, analyses: analyses) {
            let measured = cluster.compactMap { frame -> (frame: Frame, aim: PrintAim, hasGray: Bool)? in
                guard let a = analyses[frame.url] else { return nil }
                let aim = AutoPrint.aim(a, sceneEV100: frame.info.sceneEV100.map(Float.init))
                return (frame, aim, a.grayEstimate.count == 3 && a.grayEstimate.allSatisfy(\.isFinite))
            }
            guard !measured.isEmpty else { continue }
            let median = Self.median(measured.map(\.aim.level))
            let withGray = measured.filter(\.hasGray)
            let colorSamples = withGray.isEmpty ? measured : withGray
            let casts = colorSamples.map(\.aim.cast)
            let burnMedian = Self.median(measured.map(\.aim.burn)), dodgeMedian = Self.median(measured.map(\.aim.dodge))
            let indoorMedian = Self.median(colorSamples.map(\.aim.indoorBalance))
            let cast = SIMD3(Self.median(casts.map(\.x)), Self.median(casts.map(\.y)), Self.median(casts.map(\.z)))
            for (frame, tone, _) in measured {
                let level = tone.level
                let pulled = median + min(max(pull * (level - median), -maximumDeviation), maximumDeviation)
                func tonePulled(_ value: Float, _ median: Float) -> Float {
                    max(0, median + min(max(pull * (value - median), -maximumToneDeviation), maximumToneDeviation))
                }
                aims[frame.url] = PrintAim(level: min(max(pulled, -AutoPrint.bound), AutoPrint.darkenLimit),
                                           cast: cast - SIMD3(repeating: cast.sum() / 3),
                                           burn: tonePulled(tone.burn, burnMedian), dodge: tonePulled(tone.dodge, dodgeMedian),
                                           indoorBalance: indoorMedian)
            }
        }
        return aims
    }

    static func median(_ values: [Float]) -> Float {
        let sorted = values.sorted()
        let middle = sorted.count / 2
        return sorted.count % 2 == 1 ? sorted[middle] : (sorted[middle - 1] + sorted[middle]) / 2
    }
}

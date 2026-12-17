import Accelerate
import Foundation

public struct PreviewScores: Sendable, Equatable {
    /// The best face's capture quality, 0 to 1 (`VNDetectFaceCaptureQualityRequest`); `nil` when
    /// Vision found no face.
    public var faceQuality: Double?
    public var aesthetics: Double
    /// The frame's image feature print (`VNGenerateImageFeaturePrintRequest` revision 2, 768 floats).
    public var featurePrint: [Float]

    public init(faceQuality: Double?, aesthetics: Double, featurePrint: [Float]) {
        self.faceQuality = faceQuality
        self.aesthetics = aesthetics
        self.featurePrint = featurePrint
    }
}

public struct CullInput: Sendable, Equatable {
    /// The raw's path within the folder the cull reads, such as DCIM/100MSDCF/DSC04142.ARW. It
    /// names the frame; a file name alone does not, since a camera can number each DCF folder from
    /// DSC00001.
    public var path: String
    public var captureDate: Date?
    public var scores: PreviewScores?
    public var info: ARWFrameInfo?

    public init(path: String, captureDate: Date?, scores: PreviewScores?, info: ARWFrameInfo? = nil) {
        self.path = path
        self.captureDate = captureDate
        self.scores = scores
        self.info = info
    }
}

public struct CullSettings: Sendable, Equatable, Codable {
    public var burstGap: TimeInterval
    public var softFocusBelow: Double
    public var eyesClosedBelow: Double
    public var failedBelow: Double
    public var sameMomentWithin: Double
    public var leavesEyesClosed: Bool
    public var keepsBracketsWhole: Bool

    public init(burstGap: TimeInterval = 0.35, softFocusBelow: Double = 0.26, eyesClosedBelow: Double = 0.30,
                failedBelow: Double = 0, sameMomentWithin: Double = 0.25, leavesEyesClosed: Bool = true,
                keepsBracketsWhole: Bool = true) {
        self.burstGap = burstGap
        self.softFocusBelow = softFocusBelow
        self.eyesClosedBelow = eyesClosedBelow
        self.failedBelow = failedBelow
        self.sameMomentWithin = sameMomentWithin
        self.leavesEyesClosed = leavesEyesClosed
        self.keepsBracketsWhole = keepsBracketsWhole
    }

    private enum CodingKeys: String, CodingKey {
        case burstGap, softFocusBelow, eyesClosedBelow, failedBelow, sameMomentWithin, leavesEyesClosed, keepsBracketsWhole
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        burstGap = try container.decode(TimeInterval.self, forKey: .burstGap)
        softFocusBelow = try container.decode(Double.self, forKey: .softFocusBelow)
        eyesClosedBelow = try container.decode(Double.self, forKey: .eyesClosedBelow)
        failedBelow = try container.decode(Double.self, forKey: .failedBelow)
        sameMomentWithin = try container.decode(Double.self, forKey: .sameMomentWithin)
        leavesEyesClosed = try container.decode(Bool.self, forKey: .leavesEyesClosed)
        keepsBracketsWhole = try container.decodeIfPresent(Bool.self, forKey: .keepsBracketsWhole) ?? true
    }
}

public enum CullReason: Sendable, Hashable {
    case failed
    case softFocus
    case eyesClosed
    case sameMoment(keeper: String)
}

public struct CullVerdict: Sendable, Hashable {
    public struct Bracket: Sendable, Hashable {
        public var paths: [String]
        public var stops: [Double]
        public var base: Int

        public init(paths: [String], stops: [Double], base: Int) {
            self.paths = paths
            self.stops = stops
            self.base = base
        }

        public var count: Int { paths.count }
    }

    public var path: String
    public var reason: CullReason?
    public var burst: Int
    public var bracket: Bracket?

    public var keep: Bool { reason == nil }

    public init(path: String, reason: CullReason?, burst: Int, bracket: Bracket? = nil) {
        self.path = path
        self.reason = reason
        self.burst = burst
        self.bracket = bracket
    }
}

public enum Cull {
    public static func verdicts(_ frames: [CullInput], settings: CullSettings = CullSettings()) -> [CullVerdict] {
        let count = frames.count
        guard count > 0 else { return [] }
        let milliseconds = frames.map { frame in frame.captureDate.map { wholeMilliseconds($0.timeIntervalSince1970) } }
        func before(_ a: Int, _ b: Int) -> Bool {
            switch (milliseconds[a], milliseconds[b]) {
            case let (x?, y?) where x != y: return x < y
            case (.some, nil): return true
            case (nil, .some): return false
            default: return frames[a].path.localizedStandardCompare(frames[b].path) == .orderedAscending
            }
        }
        // the standard library's sort is stable, so a sorted list sorts to itself.
        var order = Array(0..<count)
        if (1..<count).contains(where: { before($0, $0 - 1) }) { order.sort(by: before) }
        let ordered = order.map { (frame: frames[$0], milliseconds: milliseconds[$0]) }
        let hasAnyInfo = settings.keepsBracketsWhole && ordered.contains { $0.frame.info != nil }
        let brackets = hasAnyInfo ? BracketFinder.brackets(in: ordered.map { header($0.frame) }) : []
        var bracketAt: [Int] = []
        if !brackets.isEmpty {
            bracketAt = [Int](repeating: -1, count: count)
            for (number, bracket) in brackets.enumerated() {
                for index in bracket.members { bracketAt[index] = number }
            }
        }
        let gap = wholeMilliseconds(settings.burstGap)
        var result: [CullVerdict] = []
        result.reserveCapacity(count)
        var burstIndex = 0
        var start = 0
        while start < count {
            let startBracket = bracketAt.isEmpty ? -1 : bracketAt[start]
            var end = start + 1
            if startBracket >= 0 {
                while end < count && bracketAt[end] == startBracket { end += 1 }
                let found = brackets[startBracket]
                var paths: [String] = []
                paths.reserveCapacity(end - start)
                for i in start..<end { paths.append(ordered[i].frame.path) }
                let whole = CullVerdict.Bracket(paths: paths, stops: found.stops,
                                                base: found.base - found.members.lowerBound)
                for i in start..<end {
                    result.append(CullVerdict(path: ordered[i].frame.path, reason: nil, burst: burstIndex, bracket: whole))
                }
            } else {
                while end < count {
                    if !bracketAt.isEmpty && bracketAt[end] >= 0 { break }
                    guard let a = ordered[end - 1].milliseconds, let b = ordered[end].milliseconds, b - a <= gap else { break }
                    end += 1
                }
                appendDecided(ordered[start..<end], burst: burstIndex, settings: settings, into: &result)
            }
            burstIndex += 1
            start = end
        }
        return result
    }

    private static func header(_ frame: CullInput) -> ARWFrameInfo {
        guard var info = frame.info else { return ARWFrameInfo() }
        info.captureDate = frame.captureDate
        return info
    }

    private static func appendDecided(_ slice: ArraySlice<(frame: CullInput, milliseconds: Double?)>,
                                      burst: Int, settings: CullSettings, into result: inout [CullVerdict]) {
        let n = slice.count
        if n == 1 {
            let frame = slice[slice.startIndex].frame
            let reason = frame.scores.flatMap { ownReason($0, settings) }
            result.append(CullVerdict(path: frame.path, reason: reason, burst: burst))
            return
        }
        let base = slice.startIndex
        var reasons = [CullReason?](repeating: nil, count: n)
        var keeperOffset = -1
        var keeperRank = (-Double.infinity, -Double.infinity)
        for offset in 0..<n {
            if let scores = slice[base + offset].frame.scores {
                if let own = ownReason(scores, settings) {
                    reasons[offset] = own
                } else {
                    let r = rank(scores)
                    if keeperOffset < 0 || r > keeperRank {
                        keeperOffset = offset
                        keeperRank = r
                    }
                }
            }
        }
        if keeperOffset >= 0, let keeperScores = slice[base + keeperOffset].frame.scores {
            let keeperPath = slice[base + keeperOffset].frame.path
            let keeperFP = keeperScores.featurePrint
            let threshold = settings.sameMomentWithin
            for offset in 0..<n where offset != keeperOffset && reasons[offset] == nil {
                if let scores = slice[base + offset].frame.scores,
                   Double(distance(scores.featurePrint, keeperFP)) <= threshold {
                    reasons[offset] = .sameMoment(keeper: keeperPath)
                }
            }
        }
        for offset in 0..<n {
            result.append(CullVerdict(path: slice[base + offset].frame.path, reason: reasons[offset], burst: burst))
        }
    }

    private static func ownReason(_ scores: PreviewScores, _ settings: CullSettings) -> CullReason? {
        if scores.aesthetics < settings.failedBelow { return .failed }
        guard let face = scores.faceQuality else { return nil }
        if face < settings.softFocusBelow { return .softFocus }
        if face < settings.eyesClosedBelow, settings.leavesEyesClosed { return .eyesClosed }
        return nil
    }

    private static func rank(_ scores: PreviewScores) -> (Double, Double) {
        (scores.faceQuality ?? -.infinity, scores.aesthetics)
    }

    private static func wholeMilliseconds(_ seconds: TimeInterval) -> Double {
        (seconds * 1000).rounded()
    }

    /// The Euclidean distance between two feature prints, which is Vision's `computeDistance` for
    /// revision 2.
    static func distance(_ a: [Float], _ b: [Float]) -> Float {
        let count = a.count
        guard count > 0, count == b.count else { return .infinity }
        var sq: Float = 0
        a.withUnsafeBufferPointer { ap in
            b.withUnsafeBufferPointer { bp in
                vDSP_distancesq(ap.baseAddress!, 1, bp.baseAddress!, 1, &sq, vDSP_Length(count))
            }
        }
        return sq.squareRoot()
    }
}

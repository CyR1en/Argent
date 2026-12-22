import Foundation

/// Runs of neighbouring frames that show the same picture again, as when a person takes it three times to be sure.
///
/// A burst's gap is too short for that, so the frames' feature prints decide and the time only stops a run where the
/// person has moved on. A frame joins when its print is as near to one of the run's as Import's Normal choice asks, and
/// as near to the first as its Wide choice asks, or a slow change of view would chain a whole shoot together.
public enum NearDuplicates {
    public struct Frame: Sendable {
        public var captureDate: Date?
        /// Empty where Vision gave none.
        public var print: [Float]
        /// The blur where the frame is sharpest, in its raw's pixels, or nil where it cannot be judged.
        public var blur: Double?
        /// The exposure bracket it belongs to. A bracket is a group of its own, however unlike its frames look.
        public var bracket: Int?

        public init(captureDate: Date?, print: [Float], blur: Double? = nil, bracket: Int? = nil) {
            self.captureDate = captureDate
            self.print = print
            self.blur = blur
            self.bracket = bracket
        }
    }

    public struct Group: Sendable, Equatable {
        public var members: Range<Int>
        /// The next frame would have joined, but the group is full.
        public var isCut = false
    }

    /// Measured on one shoot of 644 frames: from a minute up, its groups hardly change with the gap.
    public static let longestGap: TimeInterval = 60
    public static let near = 0.25
    public static let nearFirst = 0.35
    /// How many frames in a row may miss focus within a run.
    static let mostMissed = 2
    /// How many frames after a group's last must be known before its end is.
    public static let lookAhead = mostMissed + 1

    /// Every frame falls in one group, in order; most groups of a varied roll have one frame. The groups from a group's
    /// first frame on are the same whatever comes before it.
    public static func groups(_ frames: [Frame], atMost limit: Int) -> [Group] {
        var groups: [Group] = []
        var start = 0
        while start < frames.count {
            var known = [start]
            var end = start + 1
            var isCut = false
            while end < frames.count, let next = joined(end, to: known, in: frames) {
                guard next < start + limit else { isCut = true; break }
                known.append(next)
                end = next + 1
            }
            groups.append(Group(members: start..<end, isCut: isCut))
            start = end
        }
        return groups
    }

    /// The frame that carries the run on: the next, or one just past frames that missed focus. Enough blur moves a print as
    /// far as another subject does, so only the frames on both sides can show that such a frame is of the same picture.
    private static func joined(_ next: Int, to known: [Int], in frames: [Frame]) -> Int? {
        let last = known[known.count - 1]
        for candidate in next..<min(next + mostMissed + 1, frames.count) {
            guard follows(frames[candidate], frames[candidate - 1]) else { return nil }
            if isAlike(candidate, known, frames) {
                let missed = next..<candidate
                guard !missed.isEmpty else { return candidate }
                guard let before = frames[last].blur, let after = frames[candidate].blur else { return nil }
                return missed.allSatisfy { isMissed(frames[$0], beside: max(before, after)) } ? candidate : nil
            }
        }
        return nil
    }

    private static func follows(_ frame: Frame, _ previous: Frame) -> Bool {
        if let bracket = frame.bracket { return bracket == previous.bracket }
        guard previous.bracket == nil, let date = frame.captureDate, let before = previous.captureDate else { return false }
        return abs(date.timeIntervalSince(before)) <= longestGap
    }

    private static func isAlike(_ index: Int, _ known: [Int], _ frames: [Frame]) -> Bool {
        if frames[index].bracket != nil { return true }
        let print = frames[index].print
        func distance(to other: Int) -> Double { Double(Cull.distance(print, frames[other].print)) }
        return distance(to: known[0]) <= nearFirst && known.contains { distance(to: $0) <= near }
    }

    /// Less blur than this leaves a print near enough to join by itself.
    private static func isMissed(_ frame: Frame, beside blur: Double) -> Bool {
        !frame.print.isEmpty && frame.blur ?? .infinity >= 3 * max(1, blur)
    }
}

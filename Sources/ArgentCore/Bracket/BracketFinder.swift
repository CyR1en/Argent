import Foundation

/// A frame's exposure is `log2(t·S/N²)` from its ExposureTime `t`, ISO `S` and FNumber `N`: the light the raw holds
/// over the scene's, in stops, so that a member one stop brighter decodes twice as bright. An ISO bracket is a
/// bracket by this measure, as the a7 IV makes one in M with Auto ISO, and the merge weighs each member by the noise
/// of its own ISO. An aperture bracket is not a bracket: it changes depth of field as well as light (plan, section 9).
public enum BracketFinder {
    /// The header rule's thresholds (`docs/bracket-merge-plan.md`, 4.1 and section 10). None is measured on real
    /// brackets yet; the owner's brackets may move them. The two exposure thresholds sit under the plan's round
    /// numbers because a header holds the shutter's nominal time, not its true one: on the a7 IV's third-stop scale a
    /// nominal third runs from 0.206 stop (1/13 to 1/15 s) to 0.415, and a nominal whole stop from 0.848 to 1.115.
    public struct Settings: Sendable, Equatable {
        public var maxGap: TimeInterval
        public var minStep: Double
        public var minSpan: Double
        /// How many members a bracket may have. Chosen by the plan: two to nine, nine being the most the a7 IV's
        /// bracket drive takes.
        public var sizes: ClosedRange<Int>

        public init(maxGap: TimeInterval = 2.0, minStep: Double = 0.2, minSpan: Double = 0.8, sizes: ClosedRange<Int> = 2...9) {
            self.maxGap = maxGap
            self.minStep = minStep
            self.minSpan = minSpan
            self.sizes = sizes
        }
    }

    public struct Bracket: Sendable, Equatable, Hashable {
        public var members: Range<Int>
        public var stops: [Double]
        public var base: Int

        public init(members: Range<Int>, stops: [Double], base: Int) {
            self.members = members
            self.stops = stops
            self.base = base
        }

        public var count: Int { members.count }
    }

    /// A run is a bracket when it has a size in `sizes` and its brightest and darkest members are at least `minSpan`
    /// apart. A run longer than `sizes` allows is no bracket at all, not a bracket and a remainder: no camera writes a
    /// bracket of ten frames, so ten distinct exposures in a row is more likely auto exposure moving through a burst,
    /// or an exposure sweep by hand, and cutting it after nine would invent a boundary the headers do not show.
    public static func brackets(in frames: [ARWFrameInfo], settings: Settings = .init()) -> [Bracket] {
        let exposures = frames.map(exposure)
        var found: [Bracket] = []
        var run: [Int] = []

        func close() {
            defer { run.removeAll() }
            guard settings.sizes.contains(run.count) else { return }
            let values = run.map { exposures[$0]! }
            guard let low = values.min(), let high = values.max(), high - low >= settings.minSpan else { return }
            let chosen = base(of: run, in: frames, exposures: exposures)
            found.append(Bracket(members: run[0]..<(run[run.count - 1] + 1),
                                 stops: values.map { $0 - exposures[chosen]! }, base: chosen))
        }

        for index in frames.indices {
            guard let value = exposures[index] else {
                close()
                continue
            }
            if let last = run.last, follows(frames[index], after: frames[last], within: settings.maxGap),
               sameSetup(frames[index], frames[run[0]]),
               run.allSatisfy({ abs(exposures[$0]! - value) >= settings.minStep }) {
                run.append(index)
            } else {
                close()
                run = [index]
            }
        }
        close()
        return found
    }

    public static func exposure(_ frame: ARWFrameInfo) -> Double? {
        guard frame.captureDate != nil, let t = frame.exposureTime, t > 0, t.isFinite,
              let n = frame.fNumber, n > 0, n.isFinite, let iso = frame.iso, iso > 0 else { return nil }
        return log2(t * Double(iso) / (n * n))
    }

    private static func follows(_ frame: ARWFrameInfo, after previous: ARWFrameInfo, within maxGap: TimeInterval) -> Bool {
        guard let start = frame.captureDate, let previousStart = previous.captureDate,
              let previousTime = previous.exposureTime else { return false }
        let wait = start.timeIntervalSince(previousStart) - previousTime
        return start >= previousStart && wait <= maxGap
    }

    private static func sameSetup(_ a: ARWFrameInfo, _ b: ARWFrameInfo) -> Bool {
        a.model == b.model && a.fNumber == b.fNumber
            && a.lensMetadata.lensModel == b.lensMetadata.lensModel && a.lensMetadata.lensID == b.lensMetadata.lensID
            && a.lensMetadata.lensSpecification == b.lensMetadata.lensSpecification
            && a.lensMetadata.focalLength == b.lensMetadata.focalLength
    }

    private static func base(of run: [Int], in frames: [ARWFrameInfo], exposures: [Double?]) -> Int {
        var candidates = run
        let biases = run.compactMap { frames[$0].exposureBias }
        if biases.count == run.count, let closest = biases.map(abs).min() {
            candidates = run.filter { abs(frames[$0].exposureBias!) == closest }
        }
        let ordered = candidates.sorted { (exposures[$0]!, $0) < (exposures[$1]!, $1) }
        return ordered[(ordered.count - 1) / 2]
    }
}

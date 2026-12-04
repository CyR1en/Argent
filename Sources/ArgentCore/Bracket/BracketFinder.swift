import Foundation

/// Brackets found from headers alone: runs of frames of one scene taken moments apart at different exposures
/// (`docs/bracket-merge-plan.md`, 4.1's header rule). A pure function, as `Cull.verdicts` is: it reads no file and no
/// pixel, so what it finds is a candidate. The pixel check, which asks whether the frames show one scene, comes after
/// it and is not here.
///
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
        /// The longest wait, in seconds, from the moment a member finished (its capture time plus its exposure time)
        /// to the moment the next one starts. Chosen by the plan: 2 s.
        public var maxGap: TimeInterval
        /// The least distance, in stops, between any two members' exposures. A frame closer than this to a member
        /// already in the run repeats it, and starts a new run. The plan's third of a stop, as headers write it:
        /// 0.2 stop, just under the shortest nominal third.
        public var minStep: Double
        /// The least distance, in stops, between the brightest and the darkest member. The plan's one stop, as
        /// headers write it: 0.8 stop, just under the shortest nominal stop.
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

    /// One bracket found in the input.
    public struct Bracket: Sendable, Equatable, Hashable {
        /// The members, into the input, which is in capture order.
        public var members: Range<Int>
        /// Each member's exposure over the base's, in stops, from headers, in the order of `members`; 0 for the base.
        public var stops: [Double]
        /// The base, into the input: the member the merged frame takes its exposure, moment and framing from.
        public var base: Int

        public init(members: Range<Int>, stops: [Double], base: Int) {
            self.members = members
            self.stops = stops
            self.base = base
        }

        public var count: Int { members.count }
    }

    /// The brackets in `frames`, which are in capture order, in that order. No frame is in two.
    ///
    /// A run grows one frame at a time. A frame joins the run before it when it starts no earlier than the last member
    /// and within `maxGap` of the moment that member finished, when it shares the run's body, lens, focal length and
    /// aperture, and when its exposure is at least `minStep` from every member's. A frame that repeats an exposure
    /// already in the run starts a new run instead, which is how two brackets shot back to back come apart whichever
    /// order the camera shoots them in (0, −, + or −, 0, +); the exposures need not rise or fall. A frame whose header
    /// lacks a capture time, an exposure time, an aperture or an ISO ends the run and is in none.
    ///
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

    /// The light a frame's raw holds, in stops: `log2(t·S/N²)`. `nil` when its header lacks a capture time, an
    /// exposure time, an aperture or an ISO, or holds one that is not positive: a header the finder cannot read.
    public static func exposure(_ frame: ARWFrameInfo) -> Double? {
        guard frame.captureDate != nil, let t = frame.exposureTime, t > 0, t.isFinite,
              let n = frame.fNumber, n > 0, n.isFinite, let iso = frame.iso, iso > 0 else { return nil }
        return log2(t * Double(iso) / (n * n))
    }

    /// Whether `frame` starts no earlier than `previous` started and no later than `maxGap` after `previous` finished.
    /// Starting earlier means the input is out of capture order there, which ends the run.
    private static func follows(_ frame: ARWFrameInfo, after previous: ARWFrameInfo, within maxGap: TimeInterval) -> Bool {
        guard let start = frame.captureDate, let previousStart = previous.captureDate,
              let previousTime = previous.exposureTime else { return false }
        let wait = start.timeIntervalSince(previousStart) - previousTime
        return start >= previousStart && wait <= maxGap
    }

    /// One body, one lens at one focal length, one aperture. Values the header leaves out count as equal to each other,
    /// so a manual lens that writes no focal length still makes brackets; an aperture is always there, since a frame
    /// without one has no exposure.
    private static func sameSetup(_ a: ARWFrameInfo, _ b: ARWFrameInfo) -> Bool {
        a.model == b.model && a.fNumber == b.fNumber
            && a.lensMetadata.lensModel == b.lensMetadata.lensModel && a.lensMetadata.lensID == b.lensMetadata.lensID
            && a.lensMetadata.lensSpecification == b.lensMetadata.lensSpecification
            && a.lensMetadata.focalLength == b.lensMetadata.focalLength
    }

    /// The member nearest the camera's metered exposure (plan, 3.2): exposure compensation closest to 0, and among
    /// several as close, the one at their median exposure. Without compensation in every member's header, the member
    /// at the run's median exposure. Of an even count the lower middle is taken, the darker of the two, which keeps
    /// more of the highlights at the base's own exposure; ties of exposure go to the earlier frame.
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

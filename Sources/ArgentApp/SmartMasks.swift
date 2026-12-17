import AppKit
import ArgentCore
import ArgentRoll
import Foundation
import Observation
import QuartzCore

@MainActor @Observable
final class SmartMasks {
    struct RunKey: Hashable, Sendable {
        let frame: URL
        let mask: UUID
    }

    enum State: Equatable {
        case working(SmartStage, update: Bool)
        case empty(MaskFrame?)
        case failed(String, update: Bool)
        case updateFoundNothing
    }

    struct Run: Equatable {
        var kind: SmartKind
        var state: State
        var ticket: MaskInference.Ticket?
        var source: SourceStamp?
    }

    struct Arrival: Equatable {
        let kind: SmartKind
        let selection: SmartSelection
        let provenance: RasterProvenance
    }

    struct Timing: Equatable {
        var clicked: CFTimeInterval
        var firstStage: CFTimeInterval?
        var arrived: CFTimeInterval?
        var shown: CFTimeInterval?
        var stages: [String] = []
    }

    static let keptKey = "smartMaskStaleKept"

    private(set) var runs: [RunKey: Run] = [:]
    private(set) var kept: [String: String]
    private(set) var modelsVersion = 0

    @ObservationIgnored var arrived: [UUID: [String: Arrival]] = [:]
    @ObservationIgnored var fills: [RunKey: (id: UUID, task: Task<Void, Never>)] = [:]
    @ObservationIgnored var timings: [UUID: Timing] = [:]
    @ObservationIgnored private var _inference: MaskInference?
    var inference: MaskInference? {
        get { _inference }
        set {
            guard _inference !== newValue else { return }
            _inference = newValue
            cachedAvailability = [:]
            cachedPins = nil
            modelsVersion += 1
        }
    }
    @ObservationIgnored var makeInference: (() -> MaskInference?)?
    @ObservationIgnored private var cachedPins: SmartModelPins?
    @ObservationIgnored private var cachedAvailability: [SmartKind: SmartAvailability] = [:]
    @ObservationIgnored var defaults: UserDefaults {
        didSet { kept = Self.kept(in: defaults) }
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        kept = Self.kept(in: defaults)
    }

    private static func kept(in defaults: UserDefaults) -> [String: String] {
        defaults.dictionary(forKey: keptKey) as? [String: String] ?? [:]
    }

    var queue: MaskInference? {
        if _inference == nil, let made = makeInference?() { _inference = made }
        return _inference
    }

    var pins: SmartModelPins? {
        _ = modelsVersion
        if cachedPins == nil { cachedPins = queue?.pins }
        return cachedPins
    }

    func availability(of kind: SmartKind) -> SmartAvailability? {
        _ = modelsVersion
        guard let queue else { return nil }
        if let cached = cachedAvailability[kind] { return cached }
        let found = queue.availability(of: kind)
        cachedAvailability[kind] = found
        return found
    }

    func run(_ key: RunKey) -> Run? { runs[key] }

    func setRun(_ run: Run?, for key: RunKey) {
        if runs[key] != run { runs[key] = run }
    }

    func setStage(_ stage: SmartStage, for key: RunKey) {
        guard var run = runs[key], case .working(let old, let update) = run.state, old != stage else { return }
        run.state = .working(stage, update: update)
        runs[key] = run
        if var timing = timings[key.mask] {
            if timing.firstStage == nil { timing.firstStage = CACurrentMediaTime() }
            timing.stages.append(SmartRowStatus.words(for: stage, kind: run.kind, update: update))
            timings[key.mask] = timing
        }
    }

    func keep(_ raster: RasterID, against pin: String) {
        kept[raster.hex] = pin
        defaults.set(kept, forKey: Self.keptKey)
    }

    func modelsChanged() {
        cachedAvailability = [:]
        cachedPins = nil
        modelsVersion += 1
    }

    func reset() {
        inference?.cancelAll()
        for fill in fills.values { fill.task.cancel() }
        fills = [:]
        runs = [:]
        arrived = [:]
        timings = [:]
    }
}

struct SmartRowStatus: Equatable, Sendable {
    enum Action: String, Equatable, Sendable, CaseIterable {
        case cancel, paintInstead, remove, retry, update, keep

        var title: String {
            switch self {
            case .cancel: "Cancel"
            case .paintInstead: "Paint It Instead"
            case .remove: "Remove"
            case .retry: "Try Again"
            case .update: "Update"
            case .keep: "Keep"
            }
        }

        var help: String {
            switch self {
            case .cancel: "Stop finding it. The mask goes, as if it had not been added."
            case .paintInstead: "Keep this mask and paint where it should act."
            case .remove: "Remove this mask."
            case .retry: "Look again."
            case .update: "Make this selection again with the current model. Its adjustments stay; Undo puts the old selection back."
            case .keep: "Keep the selection as it is and stop offering the update for this model."
            }
        }
    }

    var text: String
    var isBusy = false
    var progress: Double?
    var actions: [Action] = []
    var detail: String?

    var hasActionLine: Bool { actions.contains { $0 != .cancel } }

    static func words(for stage: SmartStage, kind: SmartKind, update: Bool) -> String {
        switch stage {
        case .queued, .reading, .finding: return update ? "Updating the \(kind.noun)…" : "Finding \(kind.object)…"
        case .waitingForDevelop: return "Waiting for the develop…"
        case .preparing(let fraction): return "Preparing masks… \(Int((fraction * 100).rounded())) %"
        case .checkingWater: return "Leaving out reflections…"
        }
    }

    static func working(_ stage: SmartStage, kind: SmartKind, update: Bool) -> SmartRowStatus {
        var status = SmartRowStatus(text: words(for: stage, kind: kind, update: update), isBusy: true, actions: [.cancel])
        if case .preparing(let fraction) = stage {
            status.progress = fraction
            status.detail = "Argent prepares its mask models for this Mac on first use and after each macOS update. It takes about twenty seconds."
        }
        return status
    }

    static func empty(_ kind: SmartKind) -> SmartRowStatus {
        SmartRowStatus(text: SmartResult.nothingFoundMessage(kind), actions: [.paintInstead, .remove])
    }

    static func failed(_ kind: SmartKind, why: String) -> SmartRowStatus {
        SmartRowStatus(text: "Could not find \(kind.object)", actions: [.retry, .remove], detail: why)
    }

    static func notMade(_ kind: SmartKind) -> SmartRowStatus {
        SmartRowStatus(text: "Not found yet", actions: [.retry, .remove],
                       detail: "Finding \(kind.object) stopped before it finished. Until it is found the mask changes nothing, and the frame cannot be developed.")
    }

    static func visionFallback(_ kind: SmartKind) -> SmartRowStatus {
        SmartRowStatus(text: "Found by Vision", detail: "Argent did not have the mask models when this was found, so Vision found this selection, with the edge it always had.")
    }

    static func stale(_ kind: SmartKind) -> SmartRowStatus {
        SmartRowStatus(text: "Made with an earlier model", actions: [.update, .keep],
                       detail: "A newer model finds \(kind.object) now. Nothing changes until you choose Update.")
    }

    static let brushFull = SmartRowStatus(text: "The brush is full",
                                          detail: "A mask's brushes hold \(MaskSet.maximumBrushPoints.formatted()) points at most, and this mask's are spent, so a stroke on it paints nothing. Paint the rest in a new mask.")

    static func brushIsFull(_ mask: Mask) -> Bool { mask.brushPointCount >= MaskSet.maximumBrushPoints }

    static func updateFoundNothing(_ kind: SmartKind) -> SmartRowStatus {
        SmartRowStatus(text: "The new model finds no \(kind.noun)", actions: [.keep],
                       detail: "The current model finds no \(kind.noun) in this frame. The mask keeps its selection.")
    }
}

extension SmartKind {
    var object: String {
        switch self {
        case .sky: "the sky"
        case .subject: "the subject"
        case .person: "people"
        case .background: "the background"
        }
    }

    var noun: String {
        switch self {
        case .sky: "sky"
        case .subject: "subject"
        case .person: "people"
        case .background: "background"
        }
    }

    var tile: MaskTile {
        switch self {
        case .sky: .sky
        case .subject: .subject
        case .person: .person
        case .background: .background
        }
    }
}

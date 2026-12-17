import ArgentCore
import ArgentRoll
import CoreGraphics
import Foundation
import Observation

@MainActor @Observable
final class RemovalRuns {
    struct PatchFacts: Equatable, Sendable {
        var isMissing = false
        var face: [Float]?
        var decoder: String?
        var isSoft = false
        var isHealed = false
        var box: RemovalPatch.Box?
        var frameWidth: Int?
        var frameHeight: Int?

        static let missing = PatchFacts(isMissing: true)

        init(isMissing: Bool = false) { self.isMissing = isMissing }

        init(_ patch: RemovalPatch) {
            face = patch.notes.face
            decoder = patch.notes.decoder
            isSoft = patch.isSoftAtFullSize
            isHealed = patch.notes.engine == RemovalPipeline.healEngine
            box = patch.box
            frameWidth = patch.notes.frameWidth
            frameHeight = patch.notes.frameHeight
        }
    }

    struct Outline: Equatable, Sendable {
        var width: Int
        var height: Int
        var values: [UInt8]

        init(_ patch: RemovalPatch) {
            width = patch.width; height = patch.height; values = patch.objectAlpha
        }
    }

    struct Run {
        let id: UUID
        let token = UUID()
        let frame: URL
        let stamp: SourceStamp
        let isRemake: Bool
        let selectionLens: LensSettings?
        var outline: RemoveCoverage?
        var task: Task<Void, Never>?
    }

    static let outlinesKept = 16

    private(set) var facts: [PatchID: PatchFacts] = [:]
    private(set) var outlines: [PatchID: Outline] = [:]
    private(set) var canRemove = false
    private(set) var busyFrames: Set<URL> = []
    private(set) var modelsVersion = 0

    @ObservationIgnored var showsTab = AdjustInspectorTab.showsRemove
    @ObservationIgnored var steps: (any RemovalSteps)?
    @ObservationIgnored var makeSteps: (() -> (any RemovalSteps)?)?

    @ObservationIgnored private var runs: [UUID: Run] = [:]
    @ObservationIgnored private var order: [UUID] = []
    @ObservationIgnored private var chain: [URL: (token: UUID, task: Task<Void, Never>)] = [:]
    @ObservationIgnored private var outlineOrder: [PatchID] = []
    @ObservationIgnored private var reading: [PatchID: Task<Void, Never>] = [:]
    @ObservationIgnored private var waiting: [URL: [CheckedContinuation<Void, Never>]] = [:]
    @ObservationIgnored var observeGestureWait: ((URL) -> Void)?
    @ObservationIgnored private var decoders: [URL: String] = [:]
    struct Stroke {
        var start: CGPoint
        var travel: CGFloat = 0
    }

    struct Snapped {
        var prompt: ObjectSelector.Prompt
        var before: RemoveCoverage?
        var excluded: [CGPoint] = []
    }

    @ObservationIgnored var stroke: Stroke?
    @ObservationIgnored var snapped: Snapped?
    @ObservationIgnored var snapTask: Task<Void, Never>?
    @ObservationIgnored var snapsWaiting = 0
    @ObservationIgnored var snapGeneration = 0
    @ObservationIgnored var sizeTask: Task<Void, Never>?
    @ObservationIgnored var availabilityTask: Task<Void, Never>?
    @ObservationIgnored var modelTask: Task<Void, Never>?

    var work: (any RemovalSteps)? {
        if steps == nil { steps = makeSteps?() }
        return steps
    }

    func run(_ id: UUID) -> Run? { runs[id] }

    func isCurrent(_ id: UUID, _ token: UUID) -> Bool { runs[id]?.token == token }

    func runs(on frame: URL) -> [Run] { order.compactMap { runs[$0] }.filter { $0.frame == frame } }

    func last(on frame: URL) -> Task<Void, Never>? { chain[frame]?.task }

    func begin(_ run: Run) {
        runs[run.id] = run
        order.append(run.id)
        if !busyFrames.contains(run.frame) { busyFrames.insert(run.frame) }
    }

    func setTask(_ task: Task<Void, Never>, for id: UUID) {
        guard var run = runs[id] else { return }
        run.task = task
        runs[id] = run
        chain[run.frame] = (run.token, task)
    }

    @discardableResult
    func end(_ id: UUID) -> Run? {
        guard let run = runs.removeValue(forKey: id) else { return nil }
        order.removeAll { $0 == id }
        if !runs.values.contains(where: { $0.frame == run.frame }), busyFrames.contains(run.frame) { busyFrames.remove(run.frame) }
        return run
    }

    func finished(_ token: UUID, on frame: URL) {
        if chain[frame]?.token == token { chain[frame] = nil }
    }

    func tasks(on frames: Set<URL>? = nil) -> [Task<Void, Never>] {
        let chained = chain.filter { frames?.contains($0.key) ?? true }.map(\.value.task)
        return chained + Array(reading.values) + [snapTask, availabilityTask, modelTask].compactMap { $0 }
    }

    func waitForGesture(on frame: URL) async {
        await withCheckedContinuation { waiter in
            waiting[frame, default: []].append(waiter)
            observeGestureWait?(frame)
        }
    }

    func gestureEnded(on frame: URL) {
        for waiter in waiting.removeValue(forKey: frame) ?? [] { waiter.resume() }
    }

    func note(_ patch: RemovalPatch) {
        set(PatchFacts(patch), for: patch.identity)
        keep(Outline(patch), for: patch.identity)
    }

    func set(_ found: PatchFacts, for id: PatchID) {
        if facts[id] != found { facts[id] = found }
    }

    func keep(_ outline: Outline, for id: PatchID) {
        outlineOrder.removeAll { $0 == id }
        outlineOrder.append(id)
        outlines[id] = outline
        while outlineOrder.count > Self.outlinesKept { outlines[outlineOrder.removeFirst()] = nil }
    }

    func isReading(_ id: PatchID) -> Bool { reading[id] != nil }

    func setReading(_ task: Task<Void, Never>?, for id: PatchID) { reading[id] = task }

    func decoder(for frame: Frame) -> String? {
        if let known = decoders[frame.url] { return known }
        let found = work?.decoder(for: frame)
        decoders[frame.url] = found
        return found
    }

    func forgetDecoder(for frame: URL) { decoders[frame] = nil }

    func modelsChanged() { modelsVersion += 1 }

    func noteSelection(canRemove: Bool) {
        if self.canRemove != canRemove { self.canRemove = canRemove }
    }

    func reset() {
        for run in runs.values { run.task?.cancel() }
        snapTask?.cancel()
        snapTask = nil
        sizeTask?.cancel()
        sizeTask = nil
        availabilityTask?.cancel()
        availabilityTask = nil
        snapGeneration += 1
        snapsWaiting = 0
        stroke = nil; snapped = nil
        runs = [:]; order = []; chain = [:]
        for waiters in waiting.values { for waiter in waiters { waiter.resume() } }
        waiting = [:]
        for task in reading.values { task.cancel() }
        facts = [:]; outlines = [:]; outlineOrder = []; reading = [:]; decoders = [:]
        if canRemove { canRemove = false }
        if !busyFrames.isEmpty { busyFrames = [] }
    }
}

import ArgentCore
import Foundation

public enum SmartStage: Sendable, Equatable {
    case queued
    case waitingForDevelop
    case reading
    /// "Preparing masks": the bundled models compiled for this Mac and macOS, on first use and after a macOS update (about 17 s for the four, measured in the sandboxed app). Runs before a Sky click and a Subject click.
    case preparing(Double)
    case finding
    case checkingWater
}

public enum SmartAvailability: Sendable, Equatable {
    case available
    case unavailable(String)
    case needsModels(String)

    public var isAvailable: Bool { self == .available }
    public var reason: String? {
        switch self {
        case .available: return nil
        case .unavailable(let why), .needsModels(let why): return why
        }
    }
}

public enum SmartOutcome: Sendable, Equatable {
    case found(SmartSeed, MaskFrame)
    case nothingFound(SmartKind, RasterProvenance, MaskFrame)
    case failed(String)
    case cancelled

    func `as`(_ kind: SmartKind) -> SmartOutcome {
        guard kind == .background else { return self }
        switch self {
        case .found(let seed, let frame):
            return .found(SmartSeed(kind: .background, raster: seed.raster, provenance: seed.provenance, edge: seed.edge), frame)
        case .nothingFound(_, let provenance, let frame): return .nothingFound(.background, provenance, frame)
        case .failed, .cancelled: return self
        }
    }
}

public struct SmartModelPins: Sendable, Equatable {
    public var sky: ModelProvenance?
    public var water: ModelProvenance?
    public var vetoVersion = WaterVeto.version
    public var gateRevision = String(WaterScore.revision)
    public var subjectRevision = String(AppleSegmentation.subjectRevision)
    public var personRevision = String(AppleSegmentation.personRevision)
    public var subject: ModelProvenance?
    public var matte: ModelProvenance?
    public var subjectDesign = SubjectDesign.version
    public var skySquare: String?

    public static let edgeSkySquare = ModelSquare.recipe(side: SkyModelRunner.side, padding: .edge)

    public init(sky: ModelProvenance? = nil, water: ModelProvenance? = nil, skySquare: String? = nil, subject: ModelProvenance? = nil, matte: ModelProvenance? = nil) {
        self.sky = sky
        self.water = water
        self.skySquare = skySquare
        self.subject = subject
        self.matte = matte
    }

    public func isStale(_ provenance: RasterProvenance, kind: SmartKind) -> Bool {
        let p = provenance.parameters
        switch kind {
        case .subject, .background:
            if provenance.engine == AppleSegmentation.subjectEngine {
                return provenance.engineRevision != subjectRevision || subject != nil
            }
            guard let subject, let recipe = p["model.recipe"], let weights = p["model.weights"] else { return false }
            if recipe != subject.recipeID || weights != subject.weightsSHA256 { return true }
            if let design = p["design"], design != subjectDesign { return true }
            if p["gate.ran"] == "true", let water, let recipe = p["eomt.recipe"], let weights = p["eomt.weights"], recipe != water.recipeID || weights != water.weightsSHA256 { return true }
            if p["edge"] == "matte", let matte, let recipe = p["matte.recipe"], let weights = p["matte.weights"], recipe != matte.recipeID || weights != matte.weightsSHA256 { return true }
            return false
        case .person:
            return provenance.engine == AppleSegmentation.personEngine && provenance.engineRevision != personRevision
        case .sky:
            guard let sky, let recipe = p["model.recipe"], let weights = p["model.weights"] else { return false }
            if recipe != sky.recipeID || weights != sky.weightsSHA256 { return true }
            if let skySquare, (p["model.square"] ?? Self.edgeSkySquare) != skySquare { return true }
            if let veto = p["veto"], veto != vetoVersion { return true }
            if let gate = p["gate.revision"], gate != gateRevision { return true }
            if p["veto.ran"] == "true", let water, let recipe = p["eomt.recipe"], let weights = p["eomt.weights"] {
                return recipe != water.recipeID || weights != water.weightsSHA256
            }
            return false
        }
    }

    public func pin(for kind: SmartKind) -> String {
        switch kind {
        case .subject, .background:
            guard let subject else { return "\(AppleSegmentation.subjectEngine)@\(subjectRevision)" }
            return ["\(subject.recipeID)@\(subject.weightsSHA256)", matte.map { "\($0.recipeID)@\($0.weightsSHA256)" } ?? "none",
                    water.map { "\($0.recipeID)@\($0.weightsSHA256)" } ?? "none", subjectDesign].joined(separator: "|")
        case .person: return "\(AppleSegmentation.personEngine)@\(personRevision)"
        case .sky:
            return [sky.map { "\($0.recipeID)@\($0.weightsSHA256)" } ?? "none", water.map { "\($0.recipeID)@\($0.weightsSHA256)" } ?? "none",
                    vetoVersion, "gate@\(gateRevision)"].joined(separator: "|") + (skySquare.map { "|\($0)" } ?? "")
        }
    }
}

public final class SmartPictureHandle: @unchecked Sendable {
    public let frame: URL
    public let content: Any
    public init(frame: URL, content: Any) {
        self.frame = frame
        self.content = content
    }
}

public protocol SmartMaskEngine: AnyObject, Sendable {
    func availability(of kind: SmartKind) -> SmartAvailability
    var pins: SmartModelPins { get }
    func pictureKey(of frame: Frame, lens: LensSettings) -> String?
    func picture(of frame: Frame, lens: LensSettings, stopped: @escaping @Sendable () -> Bool) async -> SmartPictureHandle?
    func find(_ kind: SmartKind, on picture: SmartPictureHandle, frame: Frame, sourceSHA256: String,
              stage: @escaping @Sendable (SmartStage) -> Void) async throws -> (SmartResult, MaskFrame)
    /// Unloads every model still loaded, not only Sky's, and says whether there was one.
    func unloadSky() async -> Bool
    func releasePictures()
    /// Makes a frame's picture before anyone asks for it. What a click finds may not depend on whether this ran.
    func readyPicture(of frame: Frame, lens: LensSettings, stopped: @escaping @Sendable () -> Bool) async
    /// The tab closed while the pictures are kept for the next one: each is from now on as one made ahead.
    func setPicturesAside()
    func takeReleasedModels() -> Bool
    /// Loads what the clicks use, a step at a time. It asks `stopped` and waits for `giveWay` before each, since a click may be running.
    func warm(stopped: @escaping @Sendable () -> Bool, giveWay: @escaping @Sendable () async -> Void) async
}

extension SmartMaskEngine {
    public func pictureKey(of frame: Frame, lens: LensSettings) -> String? { nil }

    public func takeReleasedModels() -> Bool { false }

    public func readyPicture(of frame: Frame, lens: LensSettings, stopped: @escaping @Sendable () -> Bool) async {
        _ = await picture(of: frame, lens: lens, stopped: stopped)
    }

    public func setPicturesAside() {}

    public func warm(stopped: @escaping @Sendable () -> Bool, giveWay: @escaping @Sendable () async -> Void) async {}
}

public final class MaskInference: @unchecked Sendable {
    public static let unloadSettle: TimeInterval = 2
    public static let keptOutcomes = 8

    public struct Key: Hashable, Sendable {
        public let frame: URL
        public let source: SourceStamp?
        public let kind: SmartKind
    }

    private struct SceneKey: Hashable, Sendable {
        enum Scene: Hashable, Sendable {
            case picture(String)
            case lens(LensSettings)
        }

        let request: Key
        let scene: Scene
    }

    public struct Ticket: Hashable, Sendable {
        public let id: UUID
        public let key: Key
        public let kind: SmartKind
    }

    public struct Asked: Sendable {
        public let ticket: Ticket
        public let outcome: Task<SmartOutcome, Never>
    }

    private struct Listener: Sendable {
        let stage: @Sendable (SmartStage) -> Void
        let outcome: AsyncStream<SmartOutcome>.Continuation
    }

    private final class Run: @unchecked Sendable {
        let key: SceneKey
        var tickets: [UUID: Listener] = [:]
        var task: Task<Void, Never>?
        var stage: SmartStage = .queued
        var isCancelled = false
        init(key: SceneKey) { self.key = key }
    }

    private final class Warming: @unchecked Sendable {
        var task: Task<Void, Never>?
        var isStopped = false
    }

    /// Another lens setting makes another picture of the frame.
    private struct Ahead: Equatable {
        let frame: URL
        let lens: LensSettings
    }

    private enum Request {
        case pending(Key)
        case running(Run)
    }

    private enum Resolution: Sendable {
        case kept(SmartOutcome)
        case running
    }

    public let engine: any SmartMaskEngine
    private let turns: DecodeTurns
    private let queue = OperationQueue()
    private let sceneQueue = OperationQueue()
    private let lock = NSLock()
    private var requests: [UUID: Request] = [:]
    private var runs: [SceneKey: Run] = [:]
    private var kept: [(key: SceneKey, outcome: SmartOutcome)] = []
    /// Counted, not a flag, since SwiftUI may show the next frame's tab before the last one's has gone.
    private var openTabs = 0
    private var isHeldAhead = false
    private var isHeldWarm = false
    private var isWarm = false
    private var warmAskers: Set<UUID> = []
    private var warming: Warming?
    private var keepsModels: Bool { openTabs > 0 || isHeldAhead || isHeldWarm }
    private var ahead: Task<Void, Never>?
    private var aheadOf: Ahead?
    private var aheadIsAsked = false
    private var aheadGeneration = 0
    private var counts = (runs: 0, joined: 0, kept: 0, unloads: 0)

    public init(engine: any SmartMaskEngine, turns: DecodeTurns) {
        self.engine = engine
        self.turns = turns
        queue.name = "camera.argent.masks.inference"
        queue.maxConcurrentOperationCount = 1
        queue.qualityOfService = .userInitiated
        sceneQueue.name = "camera.argent.masks.scene"
        sceneQueue.maxConcurrentOperationCount = 1
        sceneQueue.qualityOfService = .userInitiated
    }

    public func availability(of kind: SmartKind) -> SmartAvailability { engine.availability(of: kind) }
    public var pins: SmartModelPins { engine.pins }

    public var statistics: (runs: Int, joined: Int, kept: Int, unloads: Int) { lock.withLock { counts } }

    public func ask(_ kind: SmartKind, on frame: Frame, sourceSHA256: String, lens: LensSettings,
                    stage: @escaping @Sendable (SmartStage) -> Void = { _ in }) -> Asked {
        let key = Key(frame: frame.url, source: SourceStamp.of(frame.url), kind: kind == .background ? .subject : kind)
        let ticket = Ticket(id: UUID(), key: key, kind: kind)
        lock.withLock { requests[ticket.id] = .pending(key) }
        stage(.queued)
        let outcome = Task.detached(priority: .userInitiated) { [self] () -> SmartOutcome in
            await withTaskCancellationHandler {
                let (outcomes, continuation) = AsyncStream<SmartOutcome>.makeStream(bufferingPolicy: .bufferingNewest(1))
                let listener = Listener(stage: stage, outcome: continuation)
                let resolved = await QueuedWork.run(on: sceneQueue) {
                    self.resolve(ticket, frame: frame, sourceSHA256: sourceSHA256, lens: lens, listener: listener)
                }
                guard !Task.isCancelled else {
                    cancel(ticket)
                    return .cancelled
                }
                switch resolved {
                case .kept(let outcome)?: return outcome.as(kind)
                case .running?:
                    var iterator = outcomes.makeAsyncIterator()
                    return (await iterator.next() ?? .cancelled).as(kind)
                case nil: return .cancelled
                }
            } onCancel: {
                self.cancel(ticket)
            }
        }
        return Asked(ticket: ticket, outcome: outcome)
    }

    private func resolve(_ ticket: Ticket, frame: Frame, sourceSHA256: String, lens: LensSettings,
                         listener: Listener) -> Resolution? {
        guard lock.withLock({ requests[ticket.id] != nil }) else { return nil }
        let scene = engine.pictureKey(of: frame, lens: lens).map(SceneKey.Scene.picture) ?? .lens(lens)
        let key = SceneKey(request: ticket.key, scene: scene)
        let (resolved, first): (Resolution?, SmartStage) = lock.withLock {
            guard case .pending? = requests[ticket.id] else { return (nil, .queued) }
            if let found = kept.first(where: { $0.key == key })?.outcome {
                counts.kept += 1
                requests[ticket.id] = nil
                return (.kept(found), .finding)
            }
            if let running = runs[key] {
                running.tickets[ticket.id] = listener
                requests[ticket.id] = .running(running)
                counts.joined += 1
                return (.running, running.stage)
            }
            let run = Run(key: key)
            run.tickets[ticket.id] = listener
            requests[ticket.id] = .running(run)
            runs[key] = run
            counts.runs += 1
            run.task = Task.detached(priority: .userInitiated) { [self] in
                await perform(run, frame: frame, sourceSHA256: sourceSHA256, lens: lens)
            }
            return (.running, .queued)
        }
        if first != .queued { listener.stage(first) }
        return resolved
    }

    public func cancel(_ ticket: Ticket) {
        let (listener, task): (Listener?, Task<Void, Never>?) = lock.withLock {
            guard case .running(let run)? = requests.removeValue(forKey: ticket.id) else { return (nil, nil) }
            let listener = run.tickets.removeValue(forKey: ticket.id)
            guard run.tickets.isEmpty else { return (listener, nil) }
            run.isCancelled = true
            runs[run.key] = nil
            return (listener, run.task)
        }
        listener?.outcome.finish()
        task?.cancel()
    }

    public func cancelAll() {
        let (tasks, listeners, left) = lock.withLock {
            let all = runs.values.compactMap(\.task)
            var listeners: [Listener] = []
            for run in runs.values {
                run.isCancelled = true
                listeners.append(contentsOf: run.tickets.values)
                run.tickets.removeAll()
            }
            requests = [:]
            runs = [:]
            kept = []
            return (all, listeners, leaveAhead())
        }
        for listener in listeners { listener.outcome.finish() }
        for task in tasks { task.cancel() }
        left?.cancel()
    }

    public func isRunning(on frame: URL) -> Bool {
        lock.withLock {
            runs.keys.contains { $0.request.frame == frame } || requests.values.contains {
                if case .pending(let key) = $0 { return key.frame == frame }
                return false
            }
        }
    }

    public func forget(_ frame: URL) { lock.withLock { kept.removeAll { $0.key.request.frame == frame } } }

    /// Has the smart masks' models loaded and their first call paid, so a click only infers. Returns when they are, or at once
    /// where there is nothing to do. Safe to call again. Cancelled before it is done, it lets go as `cool` does.
    ///
    /// Only its start takes a turn on the queue. The rest runs beside it, so that a click never waits behind a model it does not use.
    public func warm() async {
        let asker = UUID()
        lock.withLock {
            isHeldWarm = true
            _ = warmAskers.insert(asker)
        }
        await withTaskCancellationHandler {
            let warming = await QueuedWork.run(on: queue, priority: .low) { self.startWarming() }
            await warming?.value
        } onCancel: {
            // Another call may have begun as this one ended, and what an earlier one finished stays. Let go under the lock that says
            // nobody else asks, or a call that begins between the two would lose what it holds.
            let wasHeld = lock.withLock {
                warmAskers.remove(asker) != nil && warmAskers.isEmpty && !isWarm ? letWarmthGo() : false
            }
            if wasHeld { unload(ifHeld: false, releasingPictures: false) }
        }
        lock.withLock { _ = warmAskers.remove(asker) }
    }

    var warmCalls: Int { lock.withLock { warmAskers.count } }

    private func startWarming() -> Task<Void, Never>? {
        guard !turns.isDevelopRunning else { return nil }
        return lock.withLock {
            guard isHeldWarm else { return nil }
            if let warming, !warming.isStopped { return warming.task }
            let made = Warming(), before = warming?.task
            made.task = Task.detached(priority: .utility) { [self] in
                await before?.value
                await warmModels(made)
                let isDeveloping = turns.isDevelopRunning
                lock.withLock {
                    guard warming === made else { return }
                    warming = nil
                    isWarm = !made.isStopped && !isDeveloping
                }
            }
            warming = made
            return made.task
        }
    }

    private func warmModels(_ warming: Warming) async {
        // A develop that starts now waits for the step in flight, as it does for a click's inference.
        guard turns.beginPreview(stopped: { true }) else { return }
        turns.beginRender()
        defer {
            turns.endRender()
            turns.endPreview()
        }
        let stopped: @Sendable () -> Bool = { [self] in turns.isDevelopRunning || lock.withLock { warming.isStopped } }
        await engine.warm(stopped: stopped, giveWay: { [self] in
            // Not once a develop runs: a click then waits for the turn held here.
            while !stopped(), lock.withLock({ !requests.isEmpty }) { try? await Task.sleep(for: .milliseconds(10)) }
        })
    }

    /// Lets go what `warm` holds and nothing else needs.
    public func cool() {
        if lock.withLock({ letWarmthGo() }) { unload(ifHeld: false, releasingPictures: false) }
    }

    private func letWarmthGo() -> Bool {
        defer { isHeldWarm = false }
        warming?.isStopped = true
        return isHeldWarm
    }

    public func tabOpened() { lock.withLock { openTabs += 1 } }

    public func tabShows(_ frame: Frame, lens: LensSettings) { makePicture(of: frame, lens: lens, isAsked: true) }

    /// Holds the models as an open tab does, for a panel that may open one, until `releaseAhead`.
    public func holdAhead() { lock.withLock { isHeldAhead = true } }

    public func releaseAhead() {
        cool()
        let (none, left) = lock.withLock { () -> (Bool, Task<Void, Never>?) in
            guard isHeldAhead else { return (false, nil) }
            isHeldAhead = false
            return (openTabs == 0, openTabs == 0 || !aheadIsAsked ? leaveAhead() : nil)
        }
        left?.cancel()
        if none { unload(ifHeld: false, releasingPictures: true) }
    }

    public var isHolding: Bool { lock.withLock { isHeldAhead } }

    /// The frame a tab would show next, its picture made before the tab is there. Nothing once `releaseAhead` has been called:
    /// work begun before it may get here after it.
    public func readyPicture(_ frame: Frame, lens: LensSettings) { makePicture(of: frame, lens: lens, isAsked: false) }

    /// The memory is wanted now: every model goes, under an open tab too, once the click in flight has ended. The next click loads
    /// what it uses. A picture nobody has asked for is left unmade.
    public func unloadForMemory() {
        let left = lock.withLock { aheadIsAsked ? nil : leaveAhead() }
        left?.cancel()
        unload(ifHeld: true, releasingPictures: false)
    }

    private func makePicture(of frame: Frame, lens: LensSettings, isAsked: Bool) {
        let engine = engine, next = Ahead(frame: frame.url, lens: lens)
        let left = lock.withLock { () -> Task<Void, Never>? in
            guard isAsked || isHeldAhead else { return nil }
            if ahead != nil, aheadOf == next, aheadIsAsked || !isAsked { return nil }
            // The same picture, made ahead, runs on: the one asked for shares its work.
            let left = aheadOf == next ? nil : ahead
            aheadGeneration += 1
            let generation = aheadGeneration
            aheadOf = next
            aheadIsAsked = isAsked
            ahead = Task.detached(priority: .utility) { [self] in
                let stopped: @Sendable () -> Bool = { [self] in lock.withLock { aheadGeneration != generation } }
                if isAsked { _ = await engine.picture(of: frame, lens: lens, stopped: stopped) }
                else { await engine.readyPicture(of: frame, lens: lens, stopped: stopped) }
                lock.withLock {
                    guard aheadGeneration == generation else { return }
                    ahead = nil
                    aheadOf = nil
                }
            }
            return left
        }
        left?.cancel()
    }

    private func leaveAhead() -> Task<Void, Never>? {
        defer {
            ahead = nil
            aheadOf = nil
        }
        aheadGeneration += 1
        return ahead
    }

    public func tabClosed() {
        let (none, isHeld, left) = lock.withLock { () -> (Bool, Bool, Task<Void, Never>?) in
            openTabs = max(0, openTabs - 1)
            return openTabs == 0 ? (true, isHeldAhead, leaveAhead()) : (false, isHeldAhead, nil)
        }
        left?.cancel()
        guard none else { return }
        if isHeld { queue.addOperation { [engine] in engine.setPicturesAside() } } else { unload(ifHeld: false, releasingPictures: true) }
    }

    public var isTabOpen: Bool { lock.withLock { openTabs > 0 } }

    public func developWillStart() {
        let left = lock.withLock {
            warming?.isStopped = true
            return leaveAhead()
        }
        left?.cancel()
        unload(ifHeld: true, releasingPictures: true)
    }

    private func unload(ifHeld: Bool, releasingPictures: Bool) {
        let engine = engine, turns = turns
        queue.addOperation { [self] in
            let wasLoaded = ifHeld || !lock.withLock({ keepsModels }) ? unloadModels() : false
            if releasingPictures { engine.releasePictures() }
            if wasLoaded { settle(turns) }
        }
    }

    /// Called on the queue. `warm` runs beside the queue, so its step in flight has to end first, or it would load a model again.
    private func unloadModels() -> Bool {
        let engine = engine
        let task = lock.withLock { () -> Task<Void, Never>? in
            isWarm = false
            warming?.isStopped = true
            return warming?.task
        }
        return Self.wait {
            await task?.value
            return await engine.unloadSky()
        } ?? false
    }

    private func settle(_ turns: DecodeTurns) {
        lock.withLock { counts.unloads += 1 }
        turns.beginRender()
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + Self.unloadSettle) { turns.endRender() }
    }

    public func waitUntilIdle() async {
        await QueuedWork.run(on: queue) { () }
    }

    public func serialized<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await serialized(onQueued: nil, work)
    }

    func serialized<T: Sendable>(onQueued: (@Sendable () -> Void)?, _ work: @escaping @Sendable () throws -> T) async throws -> T {
        try Task.checkCancellation()
        let turns = turns
        let state = SerializedState<T>()
        let operation = BlockOperation()
        operation.queuePriority = .high
        operation.addExecutionBlock { [self, weak operation] in
            let shouldRun: Bool = state.lock.withLock {
                guard !state.cancelled, operation?.isCancelled == false else { return false }
                state.started = true
                return true
            }
            guard shouldRun else {
                state.resume(nil)
                return
            }
            if unloadModels() { settle(turns) }
            let stillActive = state.lock.withLock { !state.cancelled && operation?.isCancelled == false }
            guard stillActive else {
                state.resume(nil)
                return
            }
            state.resume(Result { try work() })
        }
        operation.completionBlock = { state.resume(nil) }
        let result: Result<T, any Error>? = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let cancelNow: Bool = state.lock.withLock {
                    if state.cancelled { return true }
                    state.continuation = continuation
                    return false
                }
                if cancelNow {
                    continuation.resume(returning: nil)
                    return
                }
                queue.addOperation(operation)
                onQueued?()
            }
        } onCancel: {
            operation.cancel()
            let resumeImmediately: CheckedContinuation<Result<T, any Error>?, Never>? = state.lock.withLock {
                state.cancelled = true
                guard !state.started else { return nil }
                defer { state.continuation = nil }
                return state.continuation
            }
            resumeImmediately?.resume(returning: nil)
        }
        guard let result else { throw CancellationError() }
        return try result.get()
    }

    private func perform(_ run: Run, frame: Frame, sourceSHA256: String, lens: LensSettings) async {
        let outcome = await QueuedWork.runStoppable(on: queue, priority: .high) { [self] stopped in
            withoutActuallyEscaping(stopped) { stopped in work(run, frame: frame, sourceSHA256: sourceSHA256, lens: lens, stopped: stopped) }
        } ?? .cancelled
        let listeners: [Listener] = lock.withLock {
            guard runs[run.key] === run else { return [] }
            runs[run.key] = nil
            switch outcome {
            case .found, .nothingFound:
                kept.removeAll { $0.key == run.key }
                kept.append((run.key, outcome))
                if kept.count > Self.keptOutcomes { kept.removeFirst(kept.count - Self.keptOutcomes) }
            case .failed, .cancelled: break
            }
            for id in run.tickets.keys { requests[id] = nil }
            let listeners = Array(run.tickets.values)
            run.tickets.removeAll()
            return listeners
        }
        for listener in listeners {
            listener.outcome.yield(outcome)
            listener.outcome.finish()
        }
    }

    private func work(_ run: Run, frame: Frame, sourceSHA256: String, lens: LensSettings, stopped: @escaping () -> Bool) -> SmartOutcome {
        let halted: @Sendable () -> Bool = { [self] in lock.withLock { run.isCancelled } }
        let tell: @Sendable (SmartStage) -> Void = { [self] stage in
            let observers: [@Sendable (SmartStage) -> Void] = lock.withLock {
                run.stage = stage
                return run.tickets.values.map(\.stage)
            }
            for observer in observers { observer(stage) }
        }
        guard !stopped(), !halted() else { return .cancelled }
        tell(.reading)
        guard let picture = Self.wait({ [engine] in await engine.picture(of: frame, lens: lens, stopped: halted) }) ?? nil else {
            return halted() ? .cancelled : .failed("the frame could not be read; its RAW may have changed")
        }
        guard !stopped(), !halted() else { return .cancelled }
        var told = false
        guard turns.beginPreview(stopped: {
            if !told { told = true; tell(.waitingForDevelop) }
            return stopped() || halted()
        }) else { return .cancelled }
        turns.beginRender()
        defer {
            turns.endRender()
            turns.endPreview()
        }
        tell(.finding)
        let kind = run.key.request.kind, engine = engine
        let result: Result<(SmartResult, MaskFrame), any Error>? = Self.wait {
            do { return .success(try await engine.find(kind, on: picture, frame: frame, sourceSHA256: sourceSHA256, stage: tell)) }
            catch { return .failure(error) }
        }
        let unloaded = !lock.withLock({ keepsModels }) || turns.isDevelopRunning ? unloadModels() : false
        let released = kind == .subject && engine.takeReleasedModels()
        if unloaded || released { settle(turns) }
        guard !halted() else { return .cancelled }
        switch result {
        case .success((.seed(let seed), let maskFrame))?: return .found(seed, maskFrame)
        case .success((.nothingFound(let kind, let provenance), let maskFrame))?: return .nothingFound(kind, provenance, maskFrame)
        case .failure(let error)?: return .failed(String(describing: error))
        case nil: return .cancelled
        }
    }

    /// Waits on this thread, one of the queue's and never the cooperative pool's, for async work: the models' inference is async,
    /// and the queue's turn is a blocking wait (`DecodeTurns`).
    private static func wait<T: Sendable>(_ work: @escaping @Sendable () async -> T) -> T? {
        let box = WaitBox<T>(), done = DispatchSemaphore(value: 0)
        Task.detached(priority: .userInitiated) {
            box.value = await work()
            done.signal()
        }
        done.wait()
        return box.value
    }
}

private final class WaitBox<T>: @unchecked Sendable {
    var value: T?
}

private final class SerializedState<T: Sendable>: @unchecked Sendable {
    let lock = NSLock()
    var started = false
    var cancelled = false
    var continuation: CheckedContinuation<Result<T, any Error>?, Never>?

    func resume(_ value: Result<T, any Error>?) {
        let cont: CheckedContinuation<Result<T, any Error>?, Never>? = lock.withLock {
            defer { continuation = nil }
            return continuation
        }
        cont?.resume(returning: value)
    }
}

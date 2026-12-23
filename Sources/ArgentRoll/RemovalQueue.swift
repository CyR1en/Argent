import ArgentCore
import Foundation

public struct RemovalClock: Sendable {
    public let now: @Sendable () -> TimeInterval
    public let sleep: @Sendable (_ deadline: TimeInterval) async throws -> Void

    public init(now: @escaping @Sendable () -> TimeInterval, sleep: @escaping @Sendable (_ deadline: TimeInterval) async throws -> Void) {
        self.now = now
        self.sleep = sleep
    }

    public static let system: RemovalClock = {
        let clock = ContinuousClock(), start = clock.now
        return RemovalClock(
            now: {
                let passed = (clock.now - start).components
                return TimeInterval(passed.seconds) + TimeInterval(passed.attoseconds) * 1e-18
            },
            sleep: { deadline in try await Task.sleep(until: start + .seconds(deadline), clock: clock) })
    }()
}

public final class RemovalQueue: @unchecked Sendable {
    public static let idleUnload: TimeInterval = 120
    public static let silenceLimit: TimeInterval = 10
    public static let developLimit: TimeInterval = 2
    public static let statePoll: Duration = .milliseconds(10)
    /// How often a warm engine is looked at, and how often in a row one that has gone is started again: after 2 s, then 8 s
    /// and 32 s more. One that then stays up for `warmProven` has earned its tries back.
    public static let warmCheck: TimeInterval = 2
    public static let warmTries = 3
    static let warmProven: TimeInterval = 60

    public enum Progress: Sendable, Equatable {
        case waiting(RemovalEngineState, forDevelop: Bool)
        case queued
        case step(Int, of: Int)
    }

    public let engine: any RemovalEngine
    private let idleUnload: TimeInterval
    private let silenceLimit: TimeInterval
    private let developLimit: TimeInterval
    private let clock: RemovalClock
    private let statePoll: Duration

    private let lock = NSLock()
    private var waiting: [Entry] = []
    private var current: Entry?
    private var flight: Task<RemovalOutput, any Error>?
    private var watch: RemovalSilenceWatch?
    private var server: Task<Void, Never>?
    private var isHeld = false
    private var wantsUnload = false
    private var isUnloading = false
    private var reloads = false
    private var idleTimer: Task<Void, Never>?
    private var idleGeneration = 0
    private var isWarm = false
    private var goesWhenDone = false
    /// The size the next job will likely have: the newest one said, or that of the newest job to have begun. A job given up before
    /// that says nothing of the next one. The engine hears of it only while no job runs or waits.
    private var size: (width: Int, height: Int)?
    private var sizeSaid = 0
    private var sayings = 0
    private var keeper: Task<Void, Never>?
    private var keeperGeneration = 0
    private var revivals = 0
    private var revived: TimeInterval = 0
    private var idlers: [CheckedContinuation<Void, Never>] = []

    public init(engine: any RemovalEngine, idleUnload: TimeInterval = RemovalQueue.idleUnload,
                silenceLimit: TimeInterval = RemovalQueue.silenceLimit, developLimit: TimeInterval = RemovalQueue.developLimit,
                clock: RemovalClock = .system, statePoll: Duration = RemovalQueue.statePoll) {
        self.engine = engine
        self.idleUnload = idleUnload
        self.silenceLimit = silenceLimit
        self.developLimit = developLimit
        self.clock = clock
        self.statePoll = statePoll
    }

    deinit {
        idleTimer?.cancel()
        keeper?.cancel()
    }

    public var state: RemovalEngineState { engine.state }

    public func noteUse() {
        lock.withLock {
            restartIdleTimer()
            wake()
        }
    }

    public func prepare(width: Int, height: Int) {
        lock.withLock {
            say((width, height))
            restartIdleTimer()
            wake()
        }
    }

    /// Has the engine loaded and compiled for a size, and keeps it so until `cool`. A size of nil only loads it.
    public func warm(size: (width: Int, height: Int)?) {
        lock.withLock {
            isWarm = true
            say(size)
            restartIdleTimer()
            wake()
            keepWarm()
        }
    }

    private func say(_ size: (width: Int, height: Int)?) {
        sayings += 1
        sizeSaid = sayings
        self.size = size
    }

    /// Lets the engine go after the idle time, as any other use does.
    public func cool() {
        lock.withLock {
            guard isWarm else { return }
            isWarm = false
            keeperGeneration += 1
            keeper?.cancel()
            keeper = nil
            restartIdleTimer()
        }
    }

    /// The memory is wanted now: the engine goes at once, or as soon as the jobs in hand are done.
    public func unloadForMemory() {
        lock.withLock {
            guard !isHeld, !isUnloading else { return }
            switch engine.state {
            case .idle, .absent: return
            case .preparing, .loading, .ready, .running: goesWhenDone = true
            }
            goIfDone()
        }
    }

    private func goIfDone() {
        guard goesWhenDone, current == nil, waiting.isEmpty else { return }
        goesWhenDone = false
        idleGeneration += 1
        idleTimer?.cancel()
        idleTimer = nil
        wantsUnload = true
        startServer()
    }

    private func wake() {
        if isUnloading {
            reloads = true
        } else if !isHeld {
            engine.load()
            announce()
        }
    }

    /// Not while a job runs or waits: compiling for another size would put out what the job is compiled for.
    private func announce() {
        guard !isHeld, !isUnloading, current == nil, waiting.isEmpty, let size else { return }
        engine.prepare(width: size.width, height: size.height)
    }

    private func keepWarm() {
        keeperGeneration += 1
        let mine = keeperGeneration, clock = clock, first = clock.now() + Self.warmCheck
        keeper?.cancel()
        keeper = Task.detached(priority: .utility) { [weak self] in
            var next = first
            while (try? await clock.sleep(next)) != nil {
                guard let then = self?.lookAfterWarmth(mine) else { return }
                next = then
            }
        }
    }

    private func lookAfterWarmth(_ mine: Int) -> TimeInterval? {
        lock.withLock {
            guard mine == keeperGeneration, isWarm else { return nil }
            let now = clock.now(), soon = now + Self.warmCheck
            guard !isHeld, !isUnloading, current == nil, waiting.isEmpty else { return soon }
            switch engine.state {
            case .idle, .absent:
                guard revivals < Self.warmTries else { return nil }
                if revivals > 0, now < revived + Self.warmCheck * pow(4, Double(revivals)) { return soon }
                revivals += 1
                revived = now
                wake()
                return soon
            case .preparing, .loading, .ready, .running:
                if now - revived >= Self.warmProven { revivals = 0 }
                engine.load()
                return soon
            }
        }
    }

    public func run(_ job: RemovalJob, progress: @escaping @Sendable (Progress) -> Void) async throws -> RemovalOutput {
        let entry = Entry(job: job, progress: progress)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in enqueue(entry, continuation) }
        } onCancel: {
            cancel(entry)
        }
    }

    public func developWillStart() async {
        let (serving, flying, watching) = lock.withLock {
            () -> (Task<Void, Never>?, Task<RemovalOutput, any Error>?, RemovalSilenceWatch?) in
            isHeld = true
            goesWhenDone = false
            if !isWarm { size = nil }
            return (server, flight, watch)
        }
        watching?.arm(developLimit)
        flying?.cancel()
        await serving?.value
        await engine.unload()
        let head = lock.withLock { waiting.first }
        head?.tell(.waiting(engine.state, forDevelop: true))
    }

    public func developDidEnd() {
        lock.withLock {
            guard isHeld else { return }
            isHeld = false
            if isWarm { wake() }
            startServer()
        }
    }

    public func waitUntilIdle() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let idle = lock.withLock { () -> Bool in
                if current == nil, waiting.isEmpty { return true }
                idlers.append(continuation)
                return false
            }
            if idle { continuation.resume() }
        }
    }

    private final class Entry: @unchecked Sendable {
        let job: RemovalJob
        private let progress: @Sendable (Progress) -> Void
        let telling = NSLock()
        private var told: Progress?
        var continuation: CheckedContinuation<RemovalOutput, any Error>?
        var isCancelled = false
        /// Among the sizes said, so that one said after it was asked for outlives it.
        var place = 0

        init(job: RemovalJob, progress: @escaping @Sendable (Progress) -> Void) {
            self.job = job
            self.progress = progress
        }

        func tell(_ next: Progress) { telling.withLock { tellHoldingTheLock(next) } }

        func tellHoldingTheLock(_ next: Progress) {
            guard told != next else { return }
            told = next
            progress(next)
        }
    }

    private func enqueue(_ entry: Entry, _ continuation: CheckedContinuation<RemovalOutput, any Error>) {
        entry.telling.lock()
        defer { entry.telling.unlock() }
        let (refused, behind, held) = lock.withLock { () -> (Bool, Bool, Bool) in
            guard !entry.isCancelled else { return (true, false, false) }
            let behind = current != nil || !waiting.isEmpty
            entry.continuation = continuation
            waiting.append(entry)
            sayings += 1
            entry.place = sayings
            startServer()
            return (false, behind, isHeld)
        }
        if refused {
            continuation.resume(throwing: CancellationError())
        } else if behind {
            entry.tellHoldingTheLock(.queued)
        } else if held {
            entry.tellHoldingTheLock(.waiting(engine.state, forDevelop: true))
        }
    }

    private func cancel(_ entry: Entry) {
        let (continuation, flying, idle, head) = lock.withLock {
            () -> (CheckedContinuation<RemovalOutput, any Error>?, Task<RemovalOutput, any Error>?, [CheckedContinuation<Void, Never>], Entry?) in
            entry.isCancelled = true
            if let index = waiting.firstIndex(where: { $0 === entry }) {
                waiting.remove(at: index)
                let continuation = entry.continuation
                entry.continuation = nil
                return (continuation, nil, emptied(), isHeld && index == 0 ? waiting.first : nil)
            }
            return (nil, current === entry ? flight : nil, [], nil)
        }
        flying?.cancel()
        continuation?.resume(throwing: CancellationError())
        for waiter in idle { waiter.resume() }
        head?.tell(.waiting(engine.state, forDevelop: true))
    }

    private func emptied() -> [CheckedContinuation<Void, Never>] {
        guard current == nil, waiting.isEmpty else { return [] }
        restartIdleTimer()
        if goesWhenDone { goIfDone() } else { announce() }
        defer { idlers = [] }
        return idlers
    }

    private func restartIdleTimer() {
        idleGeneration += 1
        wantsUnload = false
        let mine = idleGeneration, deadline = clock.now() + idleUnload, clock = clock
        idleTimer?.cancel()
        idleTimer = nil
        guard !isWarm else { return }
        idleTimer = Task.detached(priority: .utility) { [weak self] in
            guard (try? await clock.sleep(deadline)) != nil else { return }
            self?.idleElapsed(mine)
        }
    }

    private func idleElapsed(_ mine: Int) {
        lock.withLock {
            guard mine == idleGeneration, !isHeld, current == nil, waiting.isEmpty else { return }
            wantsUnload = true
            startServer()
        }
    }

    private enum Work {
        case unload
        case run(Entry)
    }

    private enum Served {
        case finished(Result<RemovalOutput, any Error>)
        case putBack
    }

    private func startServer() {
        guard server == nil, !isHeld, wantsUnload || !waiting.isEmpty else { return }
        server = Task.detached(priority: .userInitiated) { [self] in await serve() }
    }

    private func serve() async {
        while true {
            let work = lock.withLock { () -> Work? in
                guard !isHeld else { server = nil; return nil }
                if wantsUnload {
                    wantsUnload = false
                    if waiting.isEmpty {
                        isUnloading = true
                        size = nil
                        return .unload
                    }
                }
                guard !waiting.isEmpty else { server = nil; return nil }
                let entry = waiting.removeFirst()
                current = entry
                if entry.place > sizeSaid {
                    size = (entry.job.width, entry.job.height)
                    sizeSaid = entry.place
                }
                engine.load()
                // Said before the wait for the engine, so that a compile for a size this job does not have gives way to it.
                engine.prepare(width: entry.job.width, height: entry.job.height)
                return .run(entry)
            }
            switch work {
            case nil: return
            case .unload?:
                await engine.unload()
                lock.withLock {
                    isUnloading = false
                    if reloads { wake() }
                    reloads = false
                }
            case .run(let entry)?:
                finish(entry, await perform(entry))
            }
        }
    }

    private func finish(_ entry: Entry, _ served: Served) {
        let (continuation, result, idle) = lock.withLock {
            () -> (CheckedContinuation<RemovalOutput, any Error>?, Result<RemovalOutput, any Error>, [CheckedContinuation<Void, Never>]) in
            current = nil
            flight = nil
            watch = nil
            var result: Result<RemovalOutput, any Error> = .failure(CancellationError())
            switch served {
            case .putBack:
                if !entry.isCancelled {
                    waiting.insert(entry, at: 0)
                    return (nil, result, [])
                }
            case .finished(let finished):
                if !entry.isCancelled { result = finished }
            }
            let continuation = entry.continuation
            entry.continuation = nil
            return (continuation, result, emptied())
        }
        continuation?.resume(with: result)
        for waiter in idle { waiter.resume() }
    }

    private func isStopped(_ entry: Entry) -> (cancelled: Bool, held: Bool) {
        lock.withLock { (entry.isCancelled, isHeld) }
    }

    private func perform(_ entry: Entry) async -> Served {
        waitingForTheEngine: while true {
            let stopped = isStopped(entry)
            if stopped.cancelled { return .finished(.failure(CancellationError())) }
            if stopped.held { return .putBack }
            let state = engine.state
            switch state {
            case .absent(let why): return .finished(.failure(RemovalRunFailure.failed(why)))
            case .preparing, .loading:
                entry.tell(.waiting(state, forDevelop: false))
                try? await Task.sleep(for: statePoll)
            case .idle, .ready, .running:
                break waitingForTheEngine
            }
        }

        let verdict = Verdict()
        let limit = silenceLimit, engine = engine
        let watch = RemovalSilenceWatch(clock: clock) { [weak self] in
            if let self, !self.lock.withLock({ self.isHeld }) {
                switch engine.state {
                case .preparing, .loading: return limit
                case .absent, .idle, .ready, .running: break
                }
            }
            return nil
        } timedOut: {
            verdict.give(nil)
        }
        watch.arm(limit)
        entry.tell(.step(0, of: entry.job.steps))
        let flying = Task.detached(priority: .userInitiated) {
            try await engine.run(entry.job) { done, of in
                guard watch.arm(limit) != nil else { return }
                entry.tell(.step(done, of: of))
            }
        }
        Task.detached(priority: .userInitiated) { verdict.give(await flying.result) }
        let stopped = lock.withLock { () -> (cancelled: Bool, held: Bool) in
            flight = flying
            self.watch = watch
            return (entry.isCancelled, isHeld)
        }
        if stopped.cancelled || stopped.held { flying.cancel() }
        if stopped.held { watch.arm(developLimit) }

        let result = await verdict.wait()
        watch.end()
        let after = isStopped(entry)
        guard let result else {
            flying.cancel()
            await engine.unload()
            return after.held && !after.cancelled ? .putBack : .finished(.failure(RemovalRunFailure.unresponsive))
        }
        if case .failure(let error) = result, error is CancellationError, after.held, !after.cancelled { return .putBack }
        return .finished(result)
    }
}

final class RemovalSilenceWatch: @unchecked Sendable {
    private let lock = NSLock()
    private let clock: RemovalClock
    private let retryDelay: @Sendable () -> TimeInterval?
    private let timedOut: @Sendable () -> Void
    private var generation = 0
    private var timer: Task<Void, Never>?
    private var isOver = false

    init(clock: RemovalClock, retryDelay: @escaping @Sendable () -> TimeInterval?, timedOut: @escaping @Sendable () -> Void) {
        self.clock = clock
        self.retryDelay = retryDelay
        self.timedOut = timedOut
    }

    @discardableResult func arm(_ limit: TimeInterval) -> Task<Void, Never>? {
        lock.withLock { restart(limit) }
    }

    private func restart(_ limit: TimeInterval) -> Task<Void, Never>? {
        guard !isOver else { return nil }
        generation += 1
        let mine = generation, deadline = clock.now() + limit, clock = clock
        timer?.cancel()
        timer = Task.detached(priority: .utility) { [weak self] in
            guard (try? await clock.sleep(deadline)) != nil else { return }
            self?.fire(mine)
        }
        return timer
    }

    private func fire(_ mine: Int) {
        guard lock.withLock({ !isOver && mine == generation }) else { return }
        let delay = retryDelay()
        lock.withLock {
            guard !isOver && mine == generation else { return }
            if let delay {
                _ = restart(delay)
            } else {
                isOver = true
                timer = nil
                timedOut()
            }
        }
    }

    func end() {
        lock.withLock {
            isOver = true
            timer?.cancel()
            timer = nil
        }
    }
}

private final class Verdict: @unchecked Sendable {
    private let lock = NSLock()
    private var isGiven = false
    private var value: Result<RemovalOutput, any Error>?
    private var waiter: CheckedContinuation<Result<RemovalOutput, any Error>?, Never>?

    func give(_ result: Result<RemovalOutput, any Error>?) {
        let waiter = lock.withLock { () -> CheckedContinuation<Result<RemovalOutput, any Error>?, Never>? in
            guard !isGiven else { return nil }
            isGiven = true
            value = result
            defer { self.waiter = nil }
            return self.waiter
        }
        waiter?.resume(returning: result)
    }

    func wait() async -> Result<RemovalOutput, any Error>? {
        await withCheckedContinuation { continuation in
            let given = lock.withLock { () -> Bool in
                if !isGiven { waiter = continuation }
                return isGiven
            }
            if given { continuation.resume(returning: lock.withLock { value }) }
        }
    }
}

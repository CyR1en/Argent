import ArgentCore
import Darwin
import Foundation

public final class FolderEngine: RemovalEngine, @unchecked Sendable {
    public typealias Launcher = @Sendable (_ root: URL) throws -> Process

    /// The longest a wait goes without a look of its own. What ends one is an event of the folder or of the process.
    public static let poll: TimeInterval = 0.25
    public static let unloadLimit: TimeInterval = 2
    static let hearing: TimeInterval = 2 * RemovalFolder.beatInterval
    static let abandonedAge: TimeInterval = 3600
    /// A wish that still stands is said again this often, so the server's own idle exit never comes while the model is wanted.
    public static let wishAgain: TimeInterval = 60

    public let root: URL
    private let launcher: Launcher
    private let poll: TimeInterval
    private let unloadLimit: TimeInterval
    private let wishAgain: TimeInterval

    private let lock = NSLock()
    private var process: Process?
    private var replaced: [Process] = []
    private var jobsOut = 0
    private var failure: String?
    private var wish: RemovalFolder.Want?
    /// In time awake, as the server counts its idle time: a Mac that slept has not left a model unused.
    private var asked: TimeInterval?
    private var size: RemovalFolder.Prepare?
    private var announced: RemovalFolder.Prepare?

    public init(root: URL, launcher: @escaping Launcher, poll: TimeInterval = FolderEngine.poll,
                unloadLimit: TimeInterval = FolderEngine.unloadLimit, wishAgain: TimeInterval = FolderEngine.wishAgain) {
        self.root = root
        self.launcher = launcher
        self.poll = poll
        self.unloadLimit = unloadLimit
        self.wishAgain = wishAgain
    }

    /// An engine let go with its process running, as when the model it serves is replaced, takes the process with it.
    deinit { if let process, process.isRunning { process.terminate() } }

    private static var awake: TimeInterval { ProcessInfo.processInfo.systemUptime }

    private var jobs: URL { root.appendingPathComponent(RemovalFolder.jobsFolder, isDirectory: true) }

    public var state: RemovalEngineState {
        let (served, asked, failure) = lock.withLock { (server(), self.asked, self.failure) }
        switch served {
        case .none: return failure.map { .absent($0) } ?? .idle
        case .starting: return .loading
        case .serving(let engine):
            if engine.state == .idle, let asked, Self.awake - asked < Self.hearing { return .loading }
            return engine.engineState
        }
    }

    public func load() {
        lock.withLock {
            let served = server()
            try? FileManager.default.createDirectory(at: jobs, withIntermediateDirectories: true)
            wishLoaded(served)
            if case .none = served { start() }
        }
    }

    private func start() {
        announced = nil
        if size == nil {
            try? FileManager.default.removeItem(at: root.appendingPathComponent(RemovalFolder.prepareFile))
        } else {
            announce()
        }
        do {
            process = try launcher(root)
            failure = nil
        } catch {
            process = nil
            failure = "The model's process did not start: \(error.localizedDescription)"
        }
    }

    /// Core AI's call that compiles is not known to stop, and a model that takes another size is loaded again whatever it held.
    /// Asked a second into a compile of 6 s, a new process had the new size after 7.9 s and the old one after 13.4 s.
    private func replace(_ old: Process) {
        kill(old.processIdentifier, SIGKILL)
        replaced = replaced.filter(\.isRunning) + [old]
        if write(.loaded) { asked = Self.awake }
        start()
    }

    public func unload() async {
        let (leaving, killed) = lock.withLock { () -> ((process: Process, holdsNothing: Bool)?, [Process]) in
            asked = nil
            size = nil
            defer { replaced = [] }
            guard let process, process.isRunning else { return (nil, replaced) }
            var holdsNothing = true
            if case .serving(let engine) = server(), engine.state != .idle { holdsNothing = false }
            write(.unloaded)
            return ((process, holdsNothing), replaced)
        }
        for process in killed { await Self.isGone(process) }
        guard let (process, nothing) = leaving else { return }
        var holdsNothing = nothing
        let bell = RemovalBell()
        bell.watch(exitOf: process.processIdentifier)
        if holdsNothing { bell.watch(root) }
        let deadline = Date(timeIntervalSinceNow: unloadLimit)
        while process.isRunning, Date() < deadline {
            if holdsNothing, let engine = engineFile(), engine.pid == process.processIdentifier, engine.state == .idle {
                holdsNothing = false
                process.terminate()
            }
            await bell.wait(atMost: min(poll, max(0.001, deadline.timeIntervalSinceNow)))
        }
        if process.isRunning {
            kill(process.processIdentifier, SIGKILL)
            await Self.isGone(process)
        }
        lock.withLock { if self.process === process { self.process = nil } }
    }

    /// Waits for a process that has been killed. Its exit is heard a moment before `Process` knows of it.
    private static func isGone(_ process: Process) async {
        let bell = RemovalBell()
        while process.isRunning { await bell.wait(atMost: 0.005) }
    }

    public func run(_ job: RemovalJob, step: @escaping @Sendable (Int, Int) -> Void) async throws -> RemovalOutput {
        try Task.checkCancellation()
        load()
        if case .absent(let why) = state { throw RemovalRunFailure.failed(why) }
        sweep()
        prepare(width: job.width, height: job.height)
        lock.withLock { jobsOut += 1 }
        defer { lock.withLock { jobsOut -= 1 } }
        let name = UUID().uuidString, folder = jobs.appendingPathComponent(name, isDirectory: true)
        let making = jobs.appendingPathComponent(".\(name)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let bell = RemovalBell()
        do {
            try FileManager.default.createDirectory(at: making, withIntermediateDirectories: true)
            try Data(job.image).write(to: making.appendingPathComponent(RemovalFolder.rawImageFile))
            try Data(job.mask).write(to: making.appendingPathComponent(RemovalFolder.rawMaskFile))
            try JSONEncoder().encode(RemovalFolder.Job(job)).write(to: making.appendingPathComponent(RemovalFolder.jobFile))
            bell.watch(making)
            guard rename(making.path, folder.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        } catch {
            try? FileManager.default.removeItem(at: making)
            throw RemovalRunFailure.failed("The job could not be written: \(error.localizedDescription)")
        }
        if let process = lock.withLock({ process }) { bell.watch(exitOf: process.processIdentifier) }
        return try await withTaskCancellationHandler {
            try await follow(job, in: folder, bell: bell, step: step)
        } onCancel: {
            bell.ring()
        }
    }

    private func follow(_ job: RemovalJob, in folder: URL, bell: RemovalBell, step: @escaping @Sendable (Int, Int) -> Void)
        async throws -> RemovalOutput {
        var reported = 0, count = job.steps, asksToStop = false
        while true {
            if Task.isCancelled, !asksToStop {
                asksToStop = true
                try? Self.place(Data(), at: folder.appendingPathComponent(RemovalFolder.cancelFile))
            }
            // Looked at before the status, for a process that goes writes its last word first.
            let departed = departure()
            let status = (try? Data(contentsOf: folder.appendingPathComponent(RemovalFolder.statusFile)))
                .flatMap { try? JSONDecoder().decode(RemovalFolder.Status.self, from: $0) }
            switch status?.state {
            case nil:
                lock.withLock {
                    let served = server()
                    if case .serving = served { wishLoaded(served) }
                }
            case .queued?: break
            case .running?:
                count = status?.steps ?? count
                if let done = status?.step, done > reported {
                    for finished in (reported + 1)...done { step(finished, count) }
                    reported = done
                }
            case .done?:
                if asksToStop { throw CancellationError() }
                if reported < count {
                    for finished in (reported + 1)...count { step(finished, count) }
                }
                return try output(of: job, in: folder)
            case .failed?:
                if asksToStop { throw CancellationError() }
                throw RemovalRunFailure.failed(status?.error ?? "the engine gave no reason")
            case .cancelled?:
                throw CancellationError()
            }
            if let departed {
                if asksToStop { throw CancellationError() }
                throw RemovalRunFailure.failed(departed)
            }
            await bell.wait(atMost: poll)
        }
    }

    private enum Server {
        case none
        case starting
        case serving(RemovalFolder.Engine)
    }

    private func engineFile() -> RemovalFolder.Engine? {
        (try? Data(contentsOf: root.appendingPathComponent(RemovalFolder.engineFile)))
            .flatMap { try? JSONDecoder().decode(RemovalFolder.Engine.self, from: $0) }
    }

    private func server() -> Server {
        guard let process, process.isRunning else { return .none }
        guard let engine = engineFile(), engine.pid == process.processIdentifier else { return .starting }
        return .serving(engine)
    }

    private func wishLoaded(_ served: Server) {
        if wish == .loaded, let asked {
            var limit = Self.hearing
            if case .serving(let engine) = served, engine.state != .idle { limit = wishAgain }
            if Self.awake - asked < limit { return }
        }
        if write(.loaded) { asked = Self.awake }
    }

    /// A size said with no process to hear it is kept for the next one, and forgotten by an unload.
    public func prepare(width: Int, height: Int) {
        lock.withLock {
            let served = server()
            size = RemovalFolder.Prepare(width: width, height: height)
            if case .none = served { return }
            if case .serving(let engine) = served, let ahead = engine.ahead, ahead != size, wish == .loaded, jobsOut == 0, let process {
                replace(process)
            } else {
                announce()
            }
        }
    }

    private func announce() {
        guard let size, size != announced, let data = try? JSONEncoder().encode(size) else { return }
        if (try? Self.place(data, at: root.appendingPathComponent(RemovalFolder.prepareFile))) != nil { announced = size }
    }

    @discardableResult private func write(_ want: RemovalFolder.Want) -> Bool {
        do {
            try Self.place(Data(want.rawValue.utf8), at: root.appendingPathComponent(RemovalFolder.wantFile))
            wish = want
            return true
        } catch {
            wish = nil
            return false
        }
    }

    private func departure() -> String? {
        lock.withLock { process?.isRunning == true } ? nil : "The model's process stopped"
    }

    private static func place(_ data: Data, at url: URL) throws {
        let temporary = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).tmp-\(UUID().uuidString)")
        try data.write(to: temporary)
        guard rename(temporary.path, url.path) == 0 else {
            let code = errno
            try? FileManager.default.removeItem(at: temporary)
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
    }

    private func sweep() {
        let old = Date(timeIntervalSinceNow: -Self.abandonedAge)
        let folders = (try? FileManager.default.contentsOfDirectory(at: jobs, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        for folder in folders where UUID(uuidString: String(folder.lastPathComponent.drop { $0 == "." })) != nil {
            guard let changed = try? folder.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
                  changed < old else { continue }
            try? FileManager.default.removeItem(at: folder)
        }
    }

    private func output(of job: RemovalJob, in folder: URL) throws -> RemovalOutput {
        guard let pixels = cellCount(job.width, job.height), let samples = cellCount(pixels, 3),
              let image = RemovalFolder.bytes(of: folder.appendingPathComponent(RemovalFolder.rawOutputFile), count: samples),
              let attention = RemovalFolder.bytes(of: folder.appendingPathComponent(RemovalFolder.rawAttentionFile), count: pixels) else {
            throw RemovalRunFailure.failed("The engine's pictures are not of the job's size")
        }
        guard let engine = engineFile() else { throw RemovalRunFailure.failed("The engine does not say which it is") }
        return try RemovalOutput(width: job.width, height: job.height, image: image, attention: attention,
                                 engine: engine.engine, weights: engine.weights)
    }
}

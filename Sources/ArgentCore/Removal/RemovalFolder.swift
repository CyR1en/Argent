import Foundation

/// `prepare.json` is a hint and never a promise. The bundled model compiles for each working size at its first call with it, five
/// to eight seconds in every process (measured in package H1), so a server that has such a cost pays it while the selection is
/// still being made and the removal that follows runs warm. A server with no such cost may ignore the file. The newest is the
/// only one that counts, and one that is there when the server starts counts too: the client takes a stale one away.
///
/// A job's pictures are bare bytes, `rawImageFile` and `rawMaskFile`, and are answered in kind. A job made by hand may bring PNGs
/// in their place, and is answered with PNGs. The client makes a job's folder under a hidden name and renames it when it is whole.
public enum RemovalFolder {
    public static let engineFile = "engine.json"
    public static let wantFile = "want"
    public static let jobsFolder = "jobs"
    public static let jobFile = "job.json"
    public static let imageFile = "image.png"
    public static let maskFile = "mask.png"
    public static let statusFile = "status.json"
    public static let outputFile = "out.png"
    public static let attentionFile = "attn.png"
    public static let cancelFile = "cancel"
    public static let prepareFile = "prepare.json"
    public static let rawImageFile = "image.rgb"
    public static let rawMaskFile = "mask.gray"
    public static let rawOutputFile = "out.rgb"
    public static let rawAttentionFile = "attn.gray"

    public static let beatInterval: TimeInterval = 1

    /// The bytes of a file that holds exactly `count` of them, or nil. The other side wrote the file, so no more of it is read, or
    /// room made for it, than the job has pixels.
    public static func bytes(of file: URL, count: Int) -> [UInt8]? {
        guard count > 0 else { return nil }
        let descriptor = open(file.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { return nil }
        defer { close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size == count else { return nil }
        var isWhole = false
        let bytes = [UInt8](unsafeUninitializedCapacity: count) { out, made in
            while made < count {
                let got = read(descriptor, out.baseAddress! + made, count - made)
                if got < 0, errno == EINTR { continue }
                guard got > 0 else { return }
                made += got
            }
            // Written to since it was measured, it may have grown.
            var more: UInt8 = 0
            isWhole = read(descriptor, &more, 1) == 0
        }
        return isWhole ? bytes : nil
    }

    public enum Want: String, Sendable {
        case loaded, unloaded
    }

    public struct Engine: Codable, Sendable, Equatable {
        public enum State: String, Codable, Sendable {
            case idle, preparing, loading, ready, running
        }
        public var state: State
        public var preparing: Double?
        public var engine: String
        public var weights: String
        public var pid: Int32
        public var beat: Double
        /// The size it is compiling for because `prepare.json` says so, with no job at hand: what a client may break off.
        public var ahead: Prepare?

        public init(state: State, preparing: Double? = nil, engine: String, weights: String, pid: Int32, beat: Double, ahead: Prepare? = nil) {
            self.state = state; self.preparing = preparing; self.engine = engine; self.weights = weights; self.pid = pid; self.beat = beat
            self.ahead = ahead
        }

        public var engineState: RemovalEngineState {
            switch state {
            case .idle: .idle
            case .preparing: .preparing(preparing)
            case .loading: .loading
            case .ready: .ready
            case .running: .running
            }
        }
    }

    public struct Prepare: Codable, Sendable, Equatable {
        public var width: Int
        public var height: Int

        public init(width: Int, height: Int) {
            self.width = width; self.height = height
        }
    }

    public struct Job: Codable, Sendable, Equatable {
        public var width: Int
        public var height: Int
        public var steps: Int
        public var guidance: Float
        public var seed: UInt64

        public init(_ job: RemovalJob) {
            width = job.width; height = job.height; steps = job.steps; guidance = job.guidance; seed = job.seed
        }
    }

    public struct Status: Codable, Sendable, Equatable {
        public enum State: String, Codable, Sendable {
            case queued, running, done, failed, cancelled
        }
        public var state: State
        public var step: Int?
        public var steps: Int?
        public var error: String?

        public init(state: State, step: Int? = nil, steps: Int? = nil, error: String? = nil) {
            self.state = state; self.step = step; self.steps = steps; self.error = error
        }
    }
}

/// Wakes its one waiter when a name in a watched folder comes, goes or is replaced, or when a watched process ends. A ring that
/// finds nobody waiting is kept for the next wait, so nothing is missed between a look and a wait. An event is a hint: whoever
/// waits says for how long at most, and looks for itself.
public final class RemovalBell: @unchecked Sendable {
    private let queue = DispatchQueue(label: "camera.argent.remove.bell", qos: .userInitiated)
    private let heard: (@Sendable () -> Void)?
    private let lock = NSLock()
    private var rung = false
    private var turn = 0
    private var waiter: CheckedContinuation<Void, Never>?
    private var sources: [any DispatchSourceProtocol] = []

    /// `heard` is called for each event, one at a time, before the waiter is woken.
    public init(heard: (@Sendable () -> Void)? = nil) {
        self.heard = heard
    }

    deinit { for source in sources { source.cancel() } }

    public func watch(_ folder: URL) {
        let descriptor = open(folder.path, O_EVTONLY | O_CLOEXEC)
        guard descriptor >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: descriptor, eventMask: [.write, .delete, .rename], queue: queue)
        source.setCancelHandler { close(descriptor) }
        begin(source)
    }

    /// A process that has already gone rings at once. An exit is heard a moment before the system tells it to who asks, so it
    /// is rung once more.
    public func watch(exitOf process: pid_t) {
        begin(DispatchSource.makeProcessSource(identifier: process, eventMask: .exit, queue: queue), again: .milliseconds(10))
    }

    public func ring(every seconds: TimeInterval) {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + seconds, repeating: seconds, leeway: .milliseconds(50))
        begin(timer)
    }

    private func begin(_ source: any DispatchSourceProtocol, again: DispatchTimeInterval? = nil) {
        source.setEventHandler { [weak self] in
            self?.hear()
            if let again { self?.queue.asyncAfter(deadline: .now() + again) { [weak self] in self?.hear() } }
        }
        lock.withLock { sources.append(source) }
        source.activate()
    }

    private func hear() {
        heard?()
        ring()
    }

    public func ring() {
        let waiter = lock.withLock { () -> CheckedContinuation<Void, Never>? in
            rung = self.waiter == nil
            defer { self.waiter = nil }
            return self.waiter
        }
        waiter?.resume()
    }

    public func wait(atMost seconds: TimeInterval) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let mine = lock.withLock { () -> Int? in
                if rung { rung = false; return nil }
                turn += 1
                waiter = continuation
                return turn
            }
            guard let mine else { return continuation.resume() }
            queue.asyncAfter(deadline: .now() + seconds) { [weak self] in self?.giveUp(mine) }
        }
    }

    private func giveUp(_ mine: Int) {
        let waiter = lock.withLock { () -> CheckedContinuation<Void, Never>? in
            guard turn == mine else { return nil }
            defer { self.waiter = nil }
            return self.waiter
        }
        waiter?.resume()
    }
}

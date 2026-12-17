import Foundation

public enum RemovalEngineState: Sendable, Equatable {
    case absent(String)
    case idle
    case preparing(Double?)
    case loading
    case ready
    case running
}

public struct RemovalJob: Sendable, Equatable {
    public let width: Int
    public let height: Int
    public let image: [UInt8]
    public let mask: [UInt8]
    public let steps: Int
    public let guidance: Float
    public let seed: UInt64

    public static let defaultSteps = 20
    public static let defaultGuidance: Float = 1
    public static let betterSteps = 20
    public static let betterGuidance: Float = 2.5

    public init(width: Int, height: Int, image: [UInt8], mask: [UInt8], steps: Int = RemovalJob.defaultSteps,
                guidance: Float = RemovalJob.defaultGuidance, seed: UInt64) throws {
        let multiple = RemovalPatch.sideMultiple
        guard PatchRef.sideRange.contains(width), PatchRef.sideRange.contains(height),
              width.isMultiple(of: multiple), height.isMultiple(of: multiple) else {
            throw RemovalError.invalid("a job's sides are multiples of \(multiple)")
        }
        guard image.count == width * height * 3, mask.count == width * height else {
            throw RemovalError.invalid("a job's picture and mask are its width by its height")
        }
        guard (1...100).contains(steps), guidance.isFinite, guidance >= 1 else {
            throw RemovalError.invalid("a job runs 1 to 100 steps at a guidance of 1 or more")
        }
        self.width = width; self.height = height; self.image = image; self.mask = mask
        self.steps = steps; self.guidance = guidance; self.seed = seed
    }
}

public struct RemovalOutput: Sendable, Equatable {
    public let width: Int
    public let height: Int
    public let image: [UInt8]
    public let attention: [UInt8]
    public let engine: String
    public let weights: String

    public init(width: Int, height: Int, image: [UInt8], attention: [UInt8], engine: String, weights: String) throws {
        guard image.count == width * height * 3, attention.count == width * height else {
            throw RemovalError.invalid("an output's picture and attention map are its width by its height")
        }
        self.width = width; self.height = height; self.image = image; self.attention = attention
        self.engine = engine; self.weights = weights
    }
}

public enum RemovalRunFailure: Error, Equatable, LocalizedError {
    case failed(String)
    case unresponsive

    public var errorDescription: String? {
        switch self {
        case .failed(let why): "The removal failed: \(why)"
        case .unresponsive: "The model stopped answering"
        }
    }
}

public protocol RemovalEngine: Sendable {
    var state: RemovalEngineState { get }
    func load()
    func unload() async
    func run(_ job: RemovalJob, step: @escaping @Sendable (Int, Int) -> Void) async throws -> RemovalOutput
    func prepare(width: Int, height: Int)
}

extension RemovalEngine {
    public func prepare(width: Int, height: Int) {}
}

public final class FakeRemovalEngine: RemovalEngine, @unchecked Sendable {
    public static let engineID = "fake"
    public static let weightsID = String(repeating: "0", count: 64)

    public struct Counts: Sendable, Equatable {
        public var loads = 0, unloads = 0, runs = 0, cancelled = 0
    }

    private let lock = NSLock()
    private var current: RemovalEngineState
    private var tally = Counts()
    private let loadDelay: Duration
    private let stepDelay: Duration
    private let effectReach: Int
    private var failure: RemovalRunFailure?

    public init(state: RemovalEngineState = .idle, loadDelay: Duration = .zero, stepDelay: Duration = .zero, effectReach: Int = 8) {
        current = state
        self.loadDelay = loadDelay; self.stepDelay = stepDelay; self.effectReach = effectReach
    }

    public var state: RemovalEngineState { lock.withLock { current } }
    public var counts: Counts { lock.withLock { tally } }
    public func failNext(_ failure: RemovalRunFailure) { lock.withLock { self.failure = failure } }

    public func load() {
        let starts = lock.withLock { () -> Bool in
            guard current == .idle else { return false }
            current = .loading
            tally.loads += 1
            return true
        }
        guard starts else { return }
        Task { [self] in
            try? await Task.sleep(for: loadDelay)
            lock.withLock { if current == .loading { current = .ready } }
        }
    }

    public func unload() async {
        lock.withLock {
            if case .absent = current { return }
            if current != .idle { tally.unloads += 1 }
            current = .idle
        }
    }

    public func run(_ job: RemovalJob, step: @escaping @Sendable (Int, Int) -> Void) async throws -> RemovalOutput {
        if case .absent(let why) = state { throw RemovalRunFailure.failed(why) }
        load()
        while state == .loading { try await Task.sleep(for: .milliseconds(1)) }
        let failure = lock.withLock { () -> RemovalRunFailure? in
            defer { self.failure = nil }
            current = .running
            tally.runs += 1
            return self.failure
        }
        defer { lock.withLock { if current == .running { current = .ready } } }
        if let failure { throw failure }
        do {
            for done in 1...job.steps {
                try await Task.sleep(for: stepDelay)
                try Task.checkCancellation()
                step(done, job.steps)
            }
        } catch {
            lock.withLock { tally.cancelled += 1 }
            throw CancellationError()
        }
        return try Self.drawn(job, effectReach: effectReach)
    }

    private static func drawn(_ job: RemovalJob, effectReach: Int) throws -> RemovalOutput {
        let w = job.width, h = job.height
        var sum = [0, 0, 0], outside = 0
        for p in 0..<(w * h) where job.mask[p] < 128 {
            for c in 0..<3 { sum[c] += Int(job.image[p * 3 + c]) }
            outside += 1
        }
        let fill = sum.map { UInt8(outside == 0 ? 128 : $0 / outside) }
        var image = job.image
        for p in 0..<(w * h) where job.mask[p] >= 128 { for c in 0..<3 { image[p * 3 + c] = fill[c] } }
        var rows = [UInt8](repeating: 0, count: w * h), attention = rows
        for y in 0..<h {
            for x in 0..<w where job.mask[y * w + x] >= 128 {
                for near in max(0, x - effectReach)...min(w - 1, x + effectReach) { rows[y * w + near] = 255 }
            }
        }
        for y in 0..<h {
            for x in 0..<w where rows[y * w + x] != 0 {
                for near in max(0, y - effectReach)...min(h - 1, y + effectReach) { attention[near * w + x] = 255 }
            }
        }
        return try RemovalOutput(width: w, height: h, image: image, attention: attention, engine: engineID, weights: weightsID)
    }
}

import Foundation

/// `prepare.json` is a hint and never a promise. The bundled model compiles for each working size at its first call with it, five
/// to eight seconds in every process (measured in package H1), so a server that has such a cost pays it while the selection is
/// still being made and the removal that follows runs warm. A server with no such cost may ignore the file.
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

    public static let beatInterval: TimeInterval = 1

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

        public init(state: State, preparing: Double? = nil, engine: String, weights: String, pid: Int32, beat: Double) {
            self.state = state; self.preparing = preparing; self.engine = engine; self.weights = weights; self.pid = pid; self.beat = beat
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

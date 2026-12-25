import ArgentAgent
import ArgentRoll
import Foundation

/// The raws that agents' calls read for a digest. A raw that several calls want is read once, and two are read at a time for them all.
@MainActor
final class AgentRawReads {
    private let places = AgentLine(places: 2)
    private var lines: [URL: AgentLine] = [:]

    /// The digest of `raw`. A call waits while another reads it, and reads it itself only where that left Argent without one.
    func verify(_ raw: URL, deadline: ContinuousClock.Instant,
                read: AgentFrameLook.Verify = { try await AgentFrameLook.verify($0, deadline: $1) }) async throws -> SourceDigests.Verified {
        if let known = await Self.known(raw) { return known }
        let line = lines[raw] ?? AgentLine(places: 1)
        lines[raw] = line
        defer { if lines[raw]?.isFree == true { lines[raw] = nil } }
        return try await line.wait(until: deadline, orRefuse: .timedOut) {
            if let known = await Self.known(raw) { return known }
            return try await places.wait(until: deadline, orRefuse: .timedOut) {
                // The call may have been given up, or its time run out, while the raw was looked up.
                try Task.checkCancellation()
                guard ContinuousClock.now < deadline else { throw AgentCode.timedOut }
                return try await read(raw, deadline)
            }
        }
    }

    /// Away from the main actor, since it asks the raw's volume for its stamp.
    @concurrent private nonisolated static func known(_ raw: URL) async -> SourceDigests.Verified? { SourceDigests.shared.known(raw) }
}

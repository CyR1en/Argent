import ArgentAgent
import Foundation

/// Picture calls take turns here, first come first served. A host sends the calls of one message together, so a look at a dozen frames
/// arrives as a dozen calls, while the previews are made one at a time and only a few are held.
@MainActor
final class AgentPictureLine {
    private var free: Int
    private var line: [(place: UUID, turn: CheckedContinuation<Bool, Never>)] = []

    init(places: Int) { free = places }

    /// Runs `work` in its turn. A turn that has not come by `deadline`, too late to make a picture, is refused.
    func wait(until deadline: ContinuousClock.Instant, for work: () async throws -> AgentToolResult) async throws -> AgentToolResult {
        let waits = free == 0
        if waits {
            let place = UUID()
            let timer = Task {
                try await ContinuousClock().sleep(until: deadline)
                leave(place)
            }
            defer { timer.cancel() }
            let hasTurn = await withTaskCancellationHandler {
                await withCheckedContinuation { line.append((place, $0)) }
            } onCancel: {
                Task { @MainActor in leave(place) }
            }
            guard hasTurn else {
                try Task.checkCancellation()
                throw AgentCode.appBusy
            }
        } else {
            free -= 1
        }
        defer { if line.isEmpty { free += 1 } else { line.removeFirst().turn.resume(returning: true) } }
        if waits {
            // On a busy main actor the turn can come before the timer or the cancellation is heard.
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else { throw AgentCode.appBusy }
        }
        return try await work()
    }

    private func leave(_ place: UUID) {
        guard let index = line.firstIndex(where: { $0.place == place }) else { return }
        line.remove(at: index).turn.resume(returning: false)
    }
}

extension AgentToolHandler {
    /// This handler, whose whole work waits for its turn, so that a picture is of the frame and the edit there are by then.
    func inLine(_ line: KeyPath<AgentState, AgentPictureLine>) -> Self {
        Self(name, requiresRestoredRoll: requiresRestoredRoll) { call, context in
            try await context.state[keyPath: line].wait(until: context.deadline.advanced(by: .seconds(-3))) { try await run(call, context) }
        }
    }
}

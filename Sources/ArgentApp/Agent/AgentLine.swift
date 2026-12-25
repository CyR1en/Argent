import ArgentAgent
import Foundation

/// Calls take turns here, first come first served. A host sends the calls of one message together, so a look at a dozen frames
/// arrives as a dozen calls, while the previews are made one at a time and only a few are held.
@MainActor
final class AgentLine {
    private var free: Int
    private var line: [(place: UUID, turn: CheckedContinuation<Bool, Never>)] = []

    init(places: Int) { free = places }

    /// Whether the next call has its turn at once.
    var isFree: Bool { free > 0 }

    /// Runs `work` in its turn. A call that has to wait is refused with `code` if its turn has not come by `deadline`. One that finds a
    /// free place is not.
    func wait<Value>(until deadline: ContinuousClock.Instant, orRefuse code: AgentCode,
                     for work: () async throws -> Value) async throws -> Value {
        let waits = !isFree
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
                throw code
            }
        } else {
            free -= 1
        }
        defer { if line.isEmpty { free += 1 } else { line.removeFirst().turn.resume(returning: true) } }
        if waits {
            // On a busy main actor the turn can come before the timer or the cancellation is heard.
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else { throw code }
        }
        return try await work()
    }

    private func leave(_ place: UUID) {
        guard let index = line.firstIndex(where: { $0.place == place }) else { return }
        line.remove(at: index).turn.resume(returning: false)
    }
}

extension AgentToolHandler {
    /// This handler, whose whole work waits for its turn, so that a picture is of the frame and the edit there are by then. A turn too
    /// late to make a picture is refused.
    func inLine(_ line: KeyPath<AgentState, AgentLine>) -> Self {
        Self(name, requiresRestoredRoll: requiresRestoredRoll) { call, context in
            try await context.state[keyPath: line].wait(until: context.deadline.advanced(by: .seconds(-3)), orRefuse: .appBusy) {
                try await run(call, context)
            }
        }
    }
}

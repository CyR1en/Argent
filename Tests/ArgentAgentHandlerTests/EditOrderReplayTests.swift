import ArgentAgent
@testable import ArgentApp
import ArgentRoll
import ArgentTestSupport
import Foundation
import Testing

@MainActor
final class EditOrderGate {
    private let arrival = AsyncStream<Void>.makeStream()
    private var paused: CheckedContinuation<Void, Never>?
    private var finished = false

    func pause() async {
        await withCheckedContinuation { continuation in
            guard !finished else {
                continuation.resume()
                return
            }
            paused = continuation
            arrival.continuation.yield(())
        }
    }

    func withPausedCall<Result: Sendable>(
        _ call: Task<Result, any Error>,
        perform: () async throws -> Void
    ) async throws -> Result {
        do {
            try Task.checkCancellation()
            let arrived = await waitUntilPaused()
            try Task.checkCancellation()
            try #require(arrived)
            try await perform()
            try Task.checkCancellation()
        } catch {
            call.cancel()
            finish()
            _ = await call.result
            throw error
        }
        resume()
        return try await call.value
    }

    func waitUntilPaused() async -> Bool {
        var events = arrival.stream.makeAsyncIterator()
        return await events.next() != nil
    }

    func resume() {
        let continuation = paused
        paused = nil
        continuation?.resume()
    }

    func finish() {
        finished = true
        arrival.continuation.finish()
        resume()
    }
}

@MainActor
struct EditOrderReplayTests {
    @Test func revisionChangesDuringPreparation() async throws {
        let fixture = try AgentFixtureRoll.make()
        defer { try? fixture.remove() }
        let context = context(for: fixture, timeout: .seconds(30))
        let gate = EditOrderGate()
        let requestedRevision = 0
        var revision = requestedRevision
        var value = 0
        let call = Task {
            defer { gate.finish() }
            return try await AgentEditTransaction(context: context).run {
                guard revision == requestedRevision else { throw AgentCode.editChanged }
            } prepare: {
                await gate.pause()
            } commit: { _ in
                value += 1
                revision += 1
                return AgentToolResult()
            }
        }

        await #expect(throws: AgentCode.editChanged) {
            try await gate.withPausedCall(call) {
                value = 2
                revision += 1
            }
        }
        #expect(value == 2)
        #expect(revision == 1)
    }

    @Test func cancellationTakesPrecedenceAfterDeadline() async throws {
        let fixture = try AgentFixtureRoll.make()
        defer { try? fixture.remove() }
        let context = context(for: fixture, timeout: .seconds(3))
        let gate = EditOrderGate()
        let call = Task {
            defer { gate.finish() }
            return try await AgentEditTransaction(context: context).run(validate: {}, prepare: {
                await gate.pause()
            }, commit: { _ in
                Issue.record("A cancelled call committed")
                return AgentToolResult()
            })
        }

        await #expect(throws: CancellationError.self) {
            try await gate.withPausedCall(call) {
                try await ContinuousClock().sleep(until: context.deadline)
                call.cancel()
            }
        }
    }

    @Test func cancellingBeforeArrivalJoinsTheCall() async {
        let gate = EditOrderGate()
        var callFinished = false
        let runner = Task {
            let call = Task {
                defer { callFinished = true }
                await gate.pause()
                try Task.checkCancellation()
            }
            withUnsafeCurrentTask { $0?.cancel() }
            try await gate.withPausedCall(call) {
                Issue.record("A cancelled runner continued past arrival")
            }
        }

        await #expect(throws: CancellationError.self) { try await runner.value }
        #expect(callFinished)
    }

    private func context(for fixture: AgentFixtureRoll, timeout: Duration) -> AgentToolContext {
        let model = RollModel(bookmarks: BookmarkStore(file: fixture.bookmarks, securityScoped: false),
                              stocksDirectory: fixture.stocks, decisions: AutoDecisionStore(library: fixture.library),
                              flagStore: FlagStore(library: fixture.library), recipeLibrary: fixture.library,
                              previewCache: fixture.previews, digestsFile: nil,
                              presetStore: PresetStore(folder: fixture.presets))
        return AgentToolContext(model: model, state: AgentState(), connectionID: UUID(), openingID: UUID(),
                                stage: .one, deadline: ContinuousClock.now.advanced(by: timeout),
                                checkAccess: { _ in }, reportProgress: { _, _ in })
    }
}

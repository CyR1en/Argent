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

    func pause() async {
        await withCheckedContinuation { continuation in
            paused = continuation
            arrival.continuation.yield(())
        }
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
        arrival.continuation.finish()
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

        try #require(await gate.waitUntilPaused())
        value = 2
        revision += 1
        gate.resume()

        await #expect(throws: AgentCode.editChanged) { try await call.value }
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

        try #require(await gate.waitUntilPaused())
        do {
            defer {
                call.cancel()
                gate.resume()
            }
            try await ContinuousClock().sleep(until: context.deadline)
        }

        await #expect(throws: CancellationError.self) { try await call.value }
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

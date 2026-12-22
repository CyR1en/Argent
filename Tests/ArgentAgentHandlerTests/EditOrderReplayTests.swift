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

extension EditOrderReplayTests {
    enum InterruptedPreparation: CaseIterable {
        case gesture, departure, revocation, cancellation, opening, handEdit
    }

    @Test(arguments: InterruptedPreparation.allCases)
    func realHandlerRechecksAWaitingOpenFrame(_ interruption: InterruptedPreparation) async throws {
        let fixture = try await OpenFrameEditFixture.open(visible: false)
        defer { fixture.remove() }
        let waiting = try await waitingCall(fixture)

        let refusal: AgentCode
        switch interruption {
        case .gesture:
            fixture.model.beginManualGesture(for: fixture.frame)
            refusal = .frameBusy
        case .departure:
            fixture.model.showRoll()
            refusal = .frameNotOpen
        case .revocation:
            waiting.access.refusal = .notAllowed
            refusal = .notAllowed
        case .cancellation:
            waiting.task.cancel()
            await #expect(throws: CancellationError.self) { try await waiting.task.value }
            expectUnwritten(fixture)
            return
        case .opening:
            fixture.state.references.clear()
            refusal = .rollChanged
        case .handEdit:
            fixture.showAutomatic()
            fixture.model.beginLightAdjusting(for: fixture.frame)
            fixture.model.moveLight(.light(.exposure), to: 2, for: fixture.frame)
            fixture.model.endLightAdjusting(for: fixture.frame)
            await #expect(throws: AgentCode.editChanged) { try await waiting.task.value }
            #expect(fixture.model.manualAdjustments(for: fixture.frame).exposureEV == 2)
            #expect(fixture.state.changes.isEmpty)
            await fixture.model.manualSaveTasks[fixture.frame.url]?.value
            return
        }

        fixture.showAutomatic()
        await #expect(throws: refusal) { try await waiting.task.value }
        expectUnwritten(fixture)
        if interruption == .gesture {
            #expect(fixture.model.manualGestures[fixture.frame.url] != nil)
            fixture.model.cancelManualGesture(for: fixture.frame)
        }
    }
}

extension EditOrderReplayTests {
    @Test func ratedAtRoundTripInvalidatesAnUnreadRevision() async throws {
        let fixture = try await OpenFrameEditFixture.open()
        defer { fixture.remove() }
        let before = try fixture.reference()
        let model = fixture.model
        let original = model.controls.ratedAt
        model.controls.ratedAt = original == .boxSpeed ? .oneStopOver : .boxSpeed
        model.controls.ratedAt = original

        let after = try fixture.reference()
        #expect(after.openingID == before.openingID)
        #expect(after.frameID == before.frameID)
        #expect(after.revision != before.revision)
        #expect(throws: AgentCode.editChanged) {
            try fixture.state.references.resolve(before, in: model, forWrite: true)
        }
        #expect(try fixture.reference() == after)
    }

    @Test func undoLeavesEarlierWriteArgumentsStale() async throws {
        let fixture = try await OpenFrameEditFixture.open()
        defer { fixture.remove() }
        let before = try fixture.reference()
        #expect(try fixture.reference() == before)
        let applied = try await fixture.adjust(reference: before, light: ["exposure": .integer(1)])
        #expect(applied.fields["outcome"] == .string("applied"))
        fixture.manager.undo()

        let undone = try fixture.reference()
        #expect(undone.revision != before.revision)
        #expect(try fixture.reference() == undone)
        await #expect(throws: AgentCode.editChanged) {
            try await fixture.adjust(reference: before, light: ["exposure": .integer(1)])
        }
        #expect(fixture.model.manualEdits[fixture.frame.url] == nil)
        #expect(fixture.state.changes.count == 1)
        await fixture.model.manualSaveTasks[fixture.frame.url]?.value
    }
}

extension EditOrderReplayTests {
    enum BatchForm: CaseIterable {
        case references, edits

        @MainActor func adjust(_ references: [AgentFrameReference], _ patch: AgentObject, in fixture: BatchEditFixture) async throws -> AgentToolResult {
            switch self {
            case .references: try await fixture.adjust(references, patch)
            case .edits: try await fixture.adjust(references.map { ($0, patch) })
            }
        }
    }

    @Test(arguments: BatchForm.allCases) @MainActor func batchOffsetsRemainStaleAfterUndo(_ form: BatchForm) async throws {
        let fixture = try await BatchEditFixture.open()
        defer { fixture.remove() }
        let frames = Array(fixture.frames.prefix(2))
        let references = try frames.map(fixture.reference)
        let patch: AgentObject = ["light_offset": .object(["exposure": .number(0.5)])]
        let applied = try await form.adjust(references, patch, in: fixture)
        #expect(try fixture.outcomes(applied).allSatisfy { $0["outcome"] == .string("applied") })
        let repeated = try await form.adjust(references, patch, in: fixture)
        #expect(try fixture.outcomes(repeated).allSatisfy { $0["code"] == .string("edit_changed") })
        #expect(frames.allSatisfy { fixture.model.manualAdjustments(for: $0).exposureEV == 0.5 })
        fixture.manager.undo()
        let stale = try await form.adjust(references, patch, in: fixture)
        #expect(try fixture.outcomes(stale).allSatisfy { $0["code"] == .string("edit_changed") })
        #expect(frames.allSatisfy { fixture.model.manualEdits[$0.url] == nil })
        #expect(stale.fields["step_id"] == nil)
        #expect(fixture.state.changes.count == 1)
        try await fixture.model.flushManualSaves()
    }

    @Test(arguments: BatchForm.allCases) @MainActor func batchRechecksForAGestureBeforeWriting(_ form: BatchForm) async throws {
        let fixture = try await BatchEditFixture.open()
        defer { fixture.remove() }
        let held = fixture.frames[0], waiting = fixture.frames[1]
        try await fixture.openInspector(on: held)
        try fixture.replaceRaw(on: waiting)
        let pressure = BatchMeasurementHold()
        fixture.model.measureFrame = { await pressure.measure($0) }
        defer { pressure.release() }
        let references = try [held, waiting].map(fixture.reference)
        let call = Task {
            try await form.adjust(references, ["light_offset": .object(["exposure": .number(0.5)])], in: fixture)
        }
        let deadline = ContinuousClock.now + .seconds(2)
        while !pressure.entered && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(pressure.frames == [waiting.url])
        fixture.model.beginLightAdjusting(for: held)
        pressure.release()
        let result = try await call.value
        let outcomes = try fixture.outcomes(result)
        #expect(outcomes[0]["code"] == .string("frame_busy"))
        #expect(outcomes[1]["outcome"] == .string("applied"))
        #expect(fixture.model.lightAdjusting == held.url)
        #expect(fixture.model.manualEdits[held.url] == nil)
        fixture.model.endLightAdjusting(for: held)
    }
}

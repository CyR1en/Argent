import ArgentAgent
@testable import ArgentApp
import ArgentRoll
import Foundation
import Testing

@MainActor
struct AgentEditTransactionTests {
    private final class FlagPart {}
    private final class UndoPart {}

    @Test func frameChangesAndTypedPartsBelongToOneOpening() async throws {
        let fixture = try await OpenFrameEditFixture.open()
        defer { fixture.remove() }
        let model = fixture.model, frame = fixture.frame, state = model.agentEdits
        let flagPart = state.part(FlagPart.self) { FlagPart() }
        let undoPart = state.part(UndoPart.self) { UndoPart() }
        #expect(state.part(FlagPart.self) { FlagPart() } === flagPart)
        #expect(state.part(UndoPart.self) { UndoPart() } === undoPart)

        let count = state.changeCount(for: frame.url)
        #expect(state.changeCount(for: frame.url) == count)
        model.flagged[frame.url] = try #require(model.flagIdentity(frame))
        model.recordAgentFrameChange(for: frame)
        model.recordAgentFrameChange(for: frame)
        #expect(state.changeCount(for: frame.url) == count + 1)
        model.flagged[frame.url] = nil
        model.recordAgentFrameChange(for: frame)
        #expect(state.changeCount(for: frame.url) == count + 2)

        model.clearManualSession()
        #expect(state.changeCount(for: frame.url) == 0)
        #expect(state.part(FlagPart.self) { FlagPart() } !== flagPart)
        #expect(state.part(UndoPart.self) { UndoPart() } !== undoPart)
    }

    @Test func refusesARevokedGrantBeforePreparation() async throws {
        let fixture = try await OpenFrameEditFixture.open()
        defer { fixture.remove() }
        let context = try fixture.context(checkAccess: { _ throws(AgentCode) in throw .notAllowed })
        await #expect(throws: AgentCode.notAllowed) {
            try await fixture.adjust(light: ["exposure": .integer(1)], context: context)
        }
        expectUnwritten(fixture)
    }

    @Test func requiresTheOpenRollPageAndARealRevision() async throws {
        let fixture = try await OpenFrameEditFixture.open()
        defer { fixture.remove() }
        let reference = try fixture.reference()
        fixture.model.showRoll()
        await #expect(throws: AgentCode.noFrameOpen) {
            try await fixture.adjust(reference: reference, light: ["exposure": .integer(1)])
        }
        fixture.model.showFrame()
        var absent = reference
        absent.revision = nil
        await #expect(throws: AgentCode.invalidArguments) {
            try await fixture.adjust(reference: absent, light: ["exposure": .integer(1)])
        }
        let unknown = AgentFrameReference(openingID: reference.openingID, frameID: UUID(), revision: reference.revision)
        await #expect(throws: AgentCode.unknownReference) {
            try await fixture.adjust(reference: unknown, light: ["exposure": .integer(1)])
        }
        let otherOpening = AgentFrameReference(openingID: UUID(), frameID: reference.frameID, revision: reference.revision)
        await #expect(throws: AgentCode.rollChanged) {
            try await fixture.adjust(reference: otherOpening, light: ["exposure": .integer(1)])
        }
        expectUnwritten(fixture)
    }

    @Test func doesNotEndTheHeldSlider() async throws {
        let fixture = try await OpenFrameEditFixture.open()
        defer { fixture.remove() }
        fixture.model.beginLightAdjusting(for: fixture.frame)
        await #expect(throws: AgentCode.frameBusy) {
            try await fixture.adjust(light: ["exposure": .integer(1)])
        }
        #expect(fixture.model.lightAdjusting == fixture.frame.url)
        #expect(fixture.model.manualGestures[fixture.frame.url] != nil)
        expectUnwritten(fixture)
        fixture.model.endLightAdjusting(for: fixture.frame)
    }

    @Test func restoringRollRejectsTheWriteUntilRestoreEnds() async throws {
        let fixture = try await OpenFrameEditFixture.open()
        defer { fixture.remove() }
        let model = fixture.model, frame = fixture.frame
        let count = model.agentEdits.changeCount(for: frame.url)
        let reference = try fixture.reference()
        let request = AgentCall(tool: "adjust_frames", arguments: [
            "reference": reference.value, "light": .object(["exposure": .integer(1)]),
        ])

        let release = AsyncStream<Void>.makeStream()
        defer { release.continuation.finish() }
        model.isRestoringManual = true
        let restore = Task {
            for await _ in release.stream {}
            model.isRestoringManual = false
            model.manualRestoreTask = nil
        }
        model.manualRestoreTask = restore

        let refused = try await AgentToolHandler.adjustFrames.run(request, fixture.context())
        #expect(refused.code == .notReady)
        expectUnwritten(fixture)
        #expect(model.agentEdits.changeCount(for: frame.url) == count)
        #expect(try fixture.reference() == reference)

        release.continuation.finish()
        await restore.value
        let applied = try await AgentToolHandler.adjustFrames.run(request, fixture.context())
        #expect(applied.code == nil)
        #expect(applied.fields["outcome"] == .string("applied"))
        #expect(model.manualAdjustments(for: frame).exposureEV == 1)
        #expect(model.agentEdits.changeCount(for: frame.url) == count + 1)
        await model.manualSaveTasks[frame.url]?.value
    }

    @Test func opensItsOwnUndoGroupAfterThePersonsGroupCloses() async throws {
        let fixture = try await OpenFrameEditFixture.open()
        defer { fixture.remove() }
        fixture.manager.beginUndoGrouping()
        let counter = HandEdit()
        fixture.manager.registerUndo(withTarget: counter) { $0.value = 0 }
        fixture.manager.setActionName("Person's Edit")

        let wait = try await waitingCall(fixture)
        #expect(fixture.manager.groupingLevel == 1)
        expectUnwritten(fixture)
        fixture.manager.endUndoGrouping()

        let result = try await wait.task.value
        #expect(result.fields["outcome"] == .string("applied"))
        #expect(fixture.manager.groupingLevel == 0)
        #expect(fixture.manager.groupsByEvent)
        fixture.manager.undo()
        #expect(counter.value == 1)
        #expect(fixture.model.manualEdits[fixture.frame.url] == nil)
        #expect(fixture.manager.undoActionName == "Person's Edit")
        await fixture.model.manualSaveTasks[fixture.frame.url]?.value
    }

    @Test func requiresAnAttachedManagerWithRegistrationEnabled() async throws {
        let fixture = try await OpenFrameEditFixture.open()
        defer { fixture.remove() }
        fixture.model.manualUndoManager = nil
        await #expect(throws: AgentCode.timedOut) {
            try await fixture.adjust(light: ["exposure": .integer(1)], context: fixture.context(deadline: .milliseconds(45)))
        }
        fixture.model.manualUndoManager = fixture.manager
        fixture.manager.disableUndoRegistration()
        defer { fixture.manager.enableUndoRegistration() }
        await #expect(throws: AgentCode.timedOut) {
            try await fixture.adjust(light: ["exposure": .integer(1)], context: fixture.context(deadline: .milliseconds(45)))
        }
        expectUnwritten(fixture)
    }

    @Test func cancellationAfterApplicationLeavesTheExactSaveQueued() async throws {
        let fixture = try await OpenFrameEditFixture.open()
        defer { fixture.remove() }
        let saveRelease = AsyncStream<Void>.makeStream()
        fixture.model.manualSaveTasks[fixture.frame.url] = Task {
            for await _ in saveRelease.stream {}
        }
        let committed = AsyncStream<Void>.makeStream()
        let context = try fixture.context { access throws(AgentCode) in
            if case .details = access { committed.continuation.yield(()) }
        }
        let task = Task {
            defer { committed.continuation.finish() }
            return try await fixture.adjust(light: ["exposure": .integer(1)], context: context)
        }
        var iterator = committed.stream.makeAsyncIterator()
        let reachedSave = await iterator.next()
        task.cancel()
        saveRelease.continuation.finish()
        try #require(reachedSave != nil)
        await #expect(throws: CancellationError.self) { try await task.value }
        await fixture.model.manualSaveTasks[fixture.frame.url]?.value
        #expect(try fixture.journal().manual?.adjustments.exposureEV == 1)
        #expect(fixture.state.changes.count == 1)
    }

    @Test func anAppliedEditCanStillBeSavingAtTheDeadline() async throws {
        let fixture = try await OpenFrameEditFixture.open()
        defer { fixture.remove() }
        let release = AsyncStream<Void>.makeStream()
        defer { release.continuation.finish() }
        fixture.model.manualSaveTasks[fixture.frame.url] = Task {
            for await _ in release.stream {}
        }
        let context = try fixture.context(deadline: .milliseconds(150))
        let result = try await fixture.adjust(light: ["exposure": .integer(1)], context: context)
        #expect(result.fields["outcome"] == .string("applied"))
        #expect(result.fields["save"] == .string("saving"))
        #expect(result.fields["published"] == .null)
        release.continuation.finish()
        await fixture.model.manualSaveTasks[fixture.frame.url]?.value
        #expect(try fixture.journal().manual?.adjustments.exposureEV == 1)
    }

    private final class HandEdit {
        var value = 1
    }
}

@MainActor
func expectUnwritten(_ fixture: OpenFrameEditFixture) {
    #expect(fixture.model.manualEdits[fixture.frame.url] == nil)
    #expect(fixture.model.manualSaveTasks[fixture.frame.url] == nil)
    #expect(fixture.state.changes.isEmpty)
}

@MainActor
final class OpenFrameEditAccess {
    var refusal: AgentCode?
}

struct WaitingOpenFrameEdit {
    let access: OpenFrameEditAccess
    let task: Task<AgentToolResult, Error>
}

@MainActor
func waitingCall(_ fixture: OpenFrameEditFixture, stage: AgentStage = .one) async throws -> WaitingOpenFrameEdit {
    let arrival = AsyncStream<Void>.makeStream()
    let accessGate = OpenFrameEditAccess()
    var accessChecks = 0
    let context = try fixture.context(stage: stage) { access throws(AgentCode) in
        if let refusal = accessGate.refusal { throw refusal }
        if case .edits = access {
            accessChecks += 1
            if accessChecks == 2 { arrival.continuation.yield(()) }
        }
    }
    let task = Task {
        defer { arrival.continuation.finish() }
        return try await fixture.adjust(light: ["exposure": .integer(1)], context: context)
    }
    var iterator = arrival.stream.makeAsyncIterator()
    try #require(await iterator.next() != nil)
    return WaitingOpenFrameEdit(access: accessGate, task: task)
}

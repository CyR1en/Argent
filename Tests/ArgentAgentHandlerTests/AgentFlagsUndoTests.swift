import AppKit
import ArgentAgent
import ArgentCore
@testable import ArgentApp
import ArgentRoll
import Foundation
import Testing

@MainActor
struct AgentFlagsUndoTests {
    @Test func batchFlagsMatchTheHandStoreAndReopen() async throws {
        let fixture = try await openFixture()
        defer { fixture.remove() }
        let model = fixture.model
        let frames = Array(try #require(model.roll).frames.prefix(3))
        let refs = try references(for: frames, in: fixture)
        let lead = model.selection, selected = model.selected, page = model.workspacePage
        let result = try await flags(refs, isOn: true, in: fixture)
        let fields = try outcomes(result)
        try #require(fields.count == 3)
        #expect(fields.allSatisfy { $0["outcome"] == .string("applied") && $0["save"] == .string("saved") })
        #expect(zip(fields, refs).allSatisfy { (try? AgentFrameReference($0.0["reference"] ?? .null))?.revision != $0.1.revision })
        #expect(result.fields["step_id"] != nil)
        #expect(fixture.manager.undoActionName == "Agent: Flag 3 Frames")
        #expect(fixture.manager.groupingLevel == 0)
        #expect(fixture.manager.groupsByEvent)
        #expect(model.selection == lead && model.selected == selected && model.workspacePage == page)

        let folder = try #require(model.roll?.folder)
        let agentRecord = try #require(model.flagStore.record(for: folder))
        let reopened = try await fixture.reopen()
        let reopenedFrames = Array(try #require(reopened.roll).frames.prefix(3))
        #expect(reopenedFrames.allSatisfy(reopened.isFlagged))

        fixture.manager.undo()
        await model.flagSave?.value
        #expect(frames.allSatisfy { !model.isFlagged($0) })
        #expect(model.selection == lead && model.selected == selected && model.workspacePage == page)
        fixture.manager.groupsByEvent = false
        fixture.manager.beginUndoGrouping()
        model.setFlag(true, for: frames)
        fixture.manager.endUndoGrouping()
        await model.flagSave?.value
        #expect(model.flagStore.record(for: folder) == agentRecord)
    }

    @Test func flagsAreValuesAndRepeatedRevisionsAreRefused() async throws {
        let fixture = try await openFixture()
        defer { fixture.remove() }
        let frame = fixture.frame, model = fixture.model
        let first = try references(for: [frame], in: fixture)
        let unchanged = try await flags(first, isOn: false, in: fixture)
        #expect(try outcomes(unchanged).first?["outcome"] == .string("unchanged"))
        #expect(unchanged.fields["step_id"] == nil && !fixture.manager.canUndo)

        let result = try await flags(first, isOn: true, in: fixture)
        #expect(try await flags(first, isOn: true, in: fixture).code == .editChanged)
        fixture.manager.undo()
        await model.flagSave?.value
        #expect(!model.isFlagged(frame))
        #expect(try await flags(first, isOn: true, in: fixture).code == .editChanged)

        let now = try references(for: [frame], in: fixture)
        await #expect(throws: AgentCode.invalidArguments) {
            try await flags(first + now, isOn: true, in: fixture)
        }
        #expect(fixture.state.changes.count == 1 && result.fields["step_id"] != nil)
    }

    @Test func filteredBatchAndUndoPreserveEverySelectedFrame() async throws {
        let fixture = try await openFixture()
        defer { fixture.remove() }
        let model = fixture.model
        model.showRoll()
        let frames = Array(try #require(model.roll).frames.prefix(3))
        let step = try await stepID(flags(references(for: frames, in: fixture), isOn: true, in: fixture))
        model.showFrames(.flagged)
        model.select(frames[0])
        model.select(frames[1], .toggle)
        let picked = model.selected, lead = model.selection
        let folder = try #require(model.roll?.folder)
        let stored = model.flagStore.record(for: folder)
        let unflag = try await flags(references(for: [frames[0], frames[2]], in: fixture), isOn: false, in: fixture)
        #expect(unflag.code == .selectionWouldMove)
        #expect(try await undo(step, in: fixture).code == .selectionWouldMove)
        #expect(throws: AgentCode.selectionWouldMove) {
            try AgentUndoHistory.undoAgentEdits(in: model, state: fixture.state, stage: .two)
        }
        #expect(model.selected == picked && model.selection == lead && model.flagFilter == .flagged)
        #expect(model.flagStore.record(for: folder) == stored)
        #expect(frames.allSatisfy(model.isFlagged))
        #expect(fixture.state.changes.count == 1)
    }

    @Test func unflaggedFilterCannotFillAnEmptySelection() async throws {
        let fixture = try await openFixture()
        defer { fixture.remove() }
        let model = fixture.model
        model.showRoll()
        let frames = try #require(model.roll?.frames)
        _ = try await flags(references(for: frames, in: fixture), isOn: true, in: fixture)
        model.showFrames(.unflagged)
        #expect(model.selection == nil)
        let result = try await flags(references(for: [frames[0]], in: fixture), isOn: false, in: fixture)
        #expect(result.code == .selectionWouldMove)
        #expect(model.selection == nil && model.shownFrames.isEmpty)
    }

    @Test func nativeUndoRepairsTheFilteredSelectionAndCanRedo() async throws {
        let fixture = try await openFixture()
        defer { fixture.remove() }
        let model = fixture.model, frame = fixture.frame
        model.showRoll()
        _ = try await flags(references(for: [frame], in: fixture), isOn: true, in: fixture)
        model.showFrames(.flagged)
        model.select(frame)

        fixture.manager.undo()
        await model.flagSave?.value
        #expect(!model.isFlagged(frame))
        #expect(model.selection == nil && model.flagFilter == .flagged)
        try #require(fixture.manager.canRedo)

        fixture.manager.redo()
        await model.flagSave?.value
        #expect(model.isFlagged(frame))
        #expect(model.selection == frame.id && model.flagFilter == .flagged)
    }

    @Test func mixedBatchLeavesStaleAndHeldFramesOut() async throws {
        let fixture = try await openFixture()
        defer { fixture.remove() }
        let model = fixture.model
        let frames = Array(try #require(model.roll).frames.prefix(3))
        let first = try references(for: frames, in: fixture)
        let change = try await flags([first[0]], isOn: true, in: fixture)
        #expect(change.code == nil)
        model.beginManualGesture(for: frames[1])
        defer { model.cancelManualGesture(for: frames[1]) }
        let result = try await flags(first, isOn: true, in: fixture)
        let rows = try outcomes(result)
        #expect(rows.compactMap { $0["outcome"] } == [.string("left_out"), .string("left_out"), .string("applied")])
        #expect(rows.compactMap { $0["reason"] } == [.string("edit_changed"), .string("frame_busy")])
        #expect(model.manualGestures[frames[1].url] != nil)
        #expect(model.isFlagged(frames[0]) && !model.isFlagged(frames[1]) && model.isFlagged(frames[2]))
    }

    @Test func closedStepBelongsToItsConnectionAndAHandEditBreaksTheRun() async throws {
        let fixture = try await openFixture()
        defer { fixture.remove() }
        let model = fixture.model
        let frames = Array(try #require(model.roll).frames.prefix(3))
        let first = try await stepID(flags(references(for: [frames[0]], in: fixture), isOn: true, in: fixture))
        #expect(try await undo(first, in: fixture, connection: UUID()).code == .undoUnavailable)

        fixture.manager.groupsByEvent = false
        fixture.manager.beginUndoGrouping()
        model.toggleFlag(frames[1])
        #expect(try await undo(first, in: fixture).code == .undoUnavailable)
        fixture.manager.endUndoGrouping()
        fixture.manager.groupsByEvent = true
        #expect(try await undo(first, in: fixture).code == .undoUnavailable)

        let newest = try await stepID(flags(references(for: [frames[2]], in: fixture), isOn: true, in: fixture))
        #expect(try await undo(first, in: fixture).code == .undoUnavailable)
        fixture.manager.undo()
        fixture.manager.redo()
        #expect(try await undo(first, in: fixture).code == .undoUnavailable)
        try AgentUndoHistory.undoAgentEdits(in: model, state: fixture.state, stage: .two)
        await model.flagSave?.value
        #expect(frames.map(model.isFlagged) == [true, true, false])
        fixture.manager.undo()
        await model.flagSave?.value
        #expect(frames.allSatisfy(model.isFlagged))
        #expect(fixture.state.changes.last?.id == newest)
    }

    @Test(arguments: ["single-flag", "multi-flag", "manual-adjust"])
    func nativeHandEditWithoutOuterGroupPreservesAgentUndoAfterUndoRedo(kind: String) async throws {
        let fixture = try await openFixture()
        defer { fixture.remove() }
        let model = fixture.model, frame = fixture.frame
        let frames = Array(try #require(model.roll).frames.prefix(2))
        try #require(fixture.manager.groupsByEvent && fixture.manager.groupingLevel == 0)

        let first = try await stepID(fixture.adjust(light: ["exposure": .number(0.5)]))
        #expect(model.manualAdjustments(for: frame).exposureEV == 0.5)

        switch kind {
        case "single-flag":
            model.toggleFlag(frame)
            await model.flagSave?.value
        case "multi-flag":
            model.setFlag(true, for: frames)
            await model.flagSave?.value
        default:
            let hand = try model.manualAdjustments(for: frame).setting(.light(.contrast), to: 15)
            #expect(model.setManualAdjustments(hand, for: frame))
            await model.manualSaveTasks[frame.url]?.value
        }
        #expect(fixture.manager.groupsByEvent && fixture.manager.groupingLevel == 0)

        // Undo the hand edit, undo the agent edit, then redo just the agent edit.
        fixture.manager.undo()
        await model.flagSave?.value
        await model.manualSaveTasks[frame.url]?.value
        fixture.manager.undo()
        await model.manualSaveTasks[frame.url]?.value
        #expect(model.manualEdits[frame.url] == nil)

        fixture.manager.redo()
        await model.manualSaveTasks[frame.url]?.value
        #expect(model.manualAdjustments(for: frame).exposureEV == 0.5)

        // The redone agent step must still have a refreshed receipt so the agent undo tool succeeds.
        let undone = try await undo(first, in: fixture)
        #expect(undone.code == nil)
        #expect(try outcomes(undone).first?["save"] == .string("saved"))
        #expect(model.manualEdits[frame.url] == nil)
    }

    @Test func changedRevisionsRejectUndoEvenWithTheSameFlagsAndTopGroup() async throws {
        let fixture = try await openFixture()
        defer { fixture.remove() }
        let model = fixture.model, frame = fixture.frame
        let step = try await stepID(flags(references(for: [frame], in: fixture), isOn: true, in: fixture))
        model.manualUndoManager = nil
        model.setFlag(false, for: frame)
        model.setFlag(true, for: frame)
        model.manualUndoManager = fixture.manager
        await model.flagSave?.value
        #expect(try await undo(step, in: fixture).code == .undoUnavailable)
        #expect(model.isFlagged(frame))
        #expect(fixture.state.changes.count == 1)
    }

    @Test func redoKeepsOwnershipAndAnAgentUndoHasItsOwnStep() async throws {
        let fixture = try await openFixture()
        defer { fixture.remove() }
        let model = fixture.model, frame = fixture.frame
        let original = try await stepID(flags(references(for: [frame], in: fixture), isOn: true, in: fixture))
        let applied = try references(for: [frame], in: fixture)
        fixture.manager.undo()
        fixture.manager.redo()
        let redone = try references(for: [frame], in: fixture)
        #expect(redone != applied)
        #expect(try await undo(original, in: fixture, connection: UUID()).code == .undoUnavailable)
        let reversed = try await undo(original, in: fixture)
        #expect(reversed.code == nil)
        #expect(reversed.fields["undone_step_id"] == .string(original.uuidString))
        #expect(reversed.fields["step_id"] != .string(original.uuidString))
        #expect(!model.isFlagged(frame))
        #expect(try await undo(original, in: fixture).code == .undoUnavailable)

        let compensation = try stepID(reversed)
        #expect(try await undo(compensation, in: fixture).code == nil)
        #expect(model.isFlagged(frame))
        #expect(try await undo(original, in: fixture).code == .undoUnavailable)
    }

    @Test func mixedRunOfThreeBecomesOneNativeUndoStep() async throws {
        let fixture = try await openFixture()
        defer { fixture.remove() }
        let model = fixture.model, frame = fixture.frame
        let other = try #require(model.roll?.frames.first { $0.url != frame.url })
        let stageTwo = try context(in: fixture)
        _ = try await fixture.adjust(light: ["exposure": .number(0.5)], context: stageTwo)
        _ = try await flags(references(for: [frame, other], in: fixture), isOn: true, in: fixture)
        _ = try await fixture.adjust(light: ["exposure": .number(1.25)], context: stageTwo)
        #expect(throws: AgentCode.undoUnavailable) {
            try AgentUndoHistory.agentEditsPlan(in: model, state: fixture.state, stage: .one)
        }

        let before = try references(for: [frame, other], in: fixture)
        let selected = model.selected
        let undoableBefore = AgentUndoHistory.undoableAgentEditIDs(in: model, state: fixture.state, stage: .two)
        #expect(undoableBefore.count == 3)
        try AgentUndoHistory.undoAgentEdits(in: model, state: fixture.state, stage: .two)
        await model.flagSave?.value
        await model.manualSaveTasks[frame.url]?.value
        #expect(fixture.manager.undoActionName == "Reverting Agent Edits")
        #expect(AgentUndoHistory.undoableAgentEditIDs(in: model, state: fixture.state, stage: .two).isEmpty)
        #expect(model.manualAdjustments(for: frame).exposureEV == 0)
        #expect(!model.isFlagged(frame) && !model.isFlagged(other))
        #expect(model.selected == selected && model.shownFrame?.id == frame.id)
        fixture.manager.undo()
        await model.flagSave?.value
        await model.manualSaveTasks[frame.url]?.value
        #expect(model.manualAdjustments(for: frame).exposureEV == 1.25)
        #expect(model.isFlagged(frame) && model.isFlagged(other))
        #expect(model.selected == selected && model.shownFrame?.id == frame.id)
        #expect(try references(for: [frame, other], in: fixture) != before)
    }

    @Test func rollLookUndoKeepsOwnershipAndStopsAtAnUnrelatedHandStep() async throws {
        let fixture = try await openFixture()
        defer { fixture.remove() }
        let model = fixture.model, frame = fixture.frame
        let other = try #require(model.roll?.frames.first { $0.url != frame.url })
        let context = try context(in: fixture)
        let current = try #require(fixture.state.references.rollLook(in: model).revision)
        let initialLook = model.rollLook
        let unchanged = try await AgentToolHandler.setRollLook.run(AgentCall(tool: "set_roll_look", arguments: [
            "opening_id": .string(context.openingID.uuidString),
            "revision": .string(current),
            "rated_at_stops": .integer(Int64(initialLook.controls.ratedAt.stops)),
        ]), context)
        #expect(unchanged.fields["outcome"] == .string("unchanged"))
        #expect(unchanged.fields["step_id"] == nil && !fixture.manager.canUndo)

        let fields: AgentObject = ["opening_id": .string(context.openingID.uuidString),
                                   "revision": .string(current), "rated_at_stops": .integer(-1)]
        let lookStep = try await stepID(AgentToolHandler.setRollLook.run(
            AgentCall(tool: "set_roll_look", arguments: fields), context))
        let afterLook = model.rollLook
        #expect(afterLook != initialLook)

        fixture.manager.groupsByEvent = false
        fixture.manager.beginUndoGrouping()
        model.setFlag(true, for: other)
        fixture.manager.endUndoGrouping()
        let flagStep = try await stepID(flags(references(for: [frame], in: fixture), isOn: true, in: fixture))
        #expect(try await undo(lookStep, in: fixture).code == .undoUnavailable)
        fixture.manager.undo()
        fixture.manager.redo()
        #expect(try await undo(lookStep, in: fixture).code == .undoUnavailable)
        #expect(fixture.state.changes.last?.id == flagStep)
        try AgentUndoHistory.undoAgentEdits(in: model, state: fixture.state, stage: .two)
        #expect(model.rollLook == afterLook && model.isFlagged(other) && !model.isFlagged(frame))
        fixture.manager.undo()
        #expect(model.rollLook == afterLook && model.isFlagged(other) && model.isFlagged(frame))

        fixture.manager.undo()
        fixture.manager.undo()
        fixture.manager.undo()
        #expect(model.rollLook == initialLook)
        fixture.manager.redo()
        #expect(model.rollLook == afterLook)
        #expect(try await undo(lookStep, in: fixture, connection: UUID()).code == .undoUnavailable)
        let reply = try await undo(lookStep, in: fixture)
        #expect(reply.code == nil && reply.fields["roll_save"] == .string("saved"))
        #expect(model.rollLook == initialLook)
        #expect(fixture.state.references.rollLook(in: model).revision != current)
        await model.flagSave?.value
    }

    @Test func writesRespectRestorationGrantAndHeldGestures() async throws {
        let fixture = try await openFixture()
        defer { fixture.remove() }
        let model = fixture.model, frame = fixture.frame
        let refs = try references(for: [frame], in: fixture)
        var checks = 0
        let revoking = try context(in: fixture, access: { _ throws(AgentCode) in
            checks += 1
            if checks == 2 { throw .notAllowed }
        })
        await #expect(throws: AgentCode.notAllowed) {
            try await flags(refs, isOn: true, in: fixture, context: revoking)
        }
        model.isRestoringManual = true
        await #expect(throws: AgentCode.notReady) {
            try await flags(refs, isOn: true, in: fixture)
        }
        model.isRestoringManual = false
        #expect(!model.isFlagged(frame) && !fixture.manager.canUndo)
        let step = try await stepID(flags(refs, isOn: true, in: fixture))
        model.beginManualGesture(for: frame)
        defer { model.cancelManualGesture(for: frame) }
        #expect(try await undo(step, in: fixture).code == .frameBusy)
        #expect(model.manualGestures[frame.url] != nil && model.isFlagged(frame))
    }

    @Test func nativeFlagsAdvanceTheRevisionOnlyOnChange() async throws {
        let fixture = try await openFixture()
        defer { fixture.remove() }
        let model = fixture.model, frame = fixture.frame
        let initial = try references(for: [frame], in: fixture)
        let count = model.agentEdits.changeCount(for: frame.url)
        fixture.manager.groupsByEvent = false
        fixture.manager.beginUndoGrouping()
        model.setFlag(true, for: frame)
        model.setFlag(true, for: frame)
        fixture.manager.endUndoGrouping()
        #expect(model.agentEdits.changeCount(for: frame.url) == count + 1)
        let flagged = try references(for: [frame], in: fixture)
        #expect(flagged != initial)
        #expect(try await flags(initial, isOn: false, in: fixture).code == .editChanged)
        fixture.manager.undo()
        await model.flagSave?.value
        let undone = try references(for: [frame], in: fixture)
        #expect(undone != initial && undone != flagged)
        #expect(model.agentEdits.changeCount(for: frame.url) == count + 2)
        fixture.manager.redo()
        await model.flagSave?.value
        #expect(try references(for: [frame], in: fixture) != flagged)
        #expect(model.agentEdits.changeCount(for: frame.url) == count + 3)
    }

    @Test func batchUndoRestoresEditsAndFrameControls() async throws {
        let fixture = try await openFixture()
        defer { fixture.remove() }
        let model = fixture.model
        let frames = Array(try #require(model.roll).frames.prefix(2))
        let refs = try references(for: frames, in: fixture)
        let context = try context(in: fixture)
        let original = frames.map(model.pasteUndoState)
        let reply = try await AgentToolHandler.adjustFrames.run(AgentCall(tool: "adjust_frames", arguments: [
            "references": .array(refs.map(\.value)), "light": .object(["exposure": .number(0.5)]),
            "look": .object(["rated_at": .integer(-1)]),
        ]), context)
        let step = try stepID(reply)
        #expect(frames.allSatisfy { model.manualAdjustments(for: $0).exposureEV == 0.5 && model.overrides[$0.url] != nil })
        let result = try await undo(step, in: fixture)
        #expect(result.code == nil)
        #expect(frames.map(model.pasteUndoState) == original)
        #expect(try references(for: frames, in: fixture) != refs)
        fixture.manager.undo()
        #expect(frames.allSatisfy { model.manualAdjustments(for: $0).exposureEV == 0.5 && model.overrides[$0.url] != nil })
        try await model.flushManualSaves()
    }

    @Test(arguments: [false, true])
    func pendingAgentUndoUsesTheOpeningWhenAnotherFrameMoves(undoBeforeMove: Bool) async throws {
        let fixture = try await openFixture()
        let engine = try DeferredSkyFill()
        defer { engine.release(); fixture.remove() }

        let model = fixture.model, frame = fixture.frame
        model.closeFrame()
        model.smartMasks.inference = MaskInference(engine: engine, turns: DecodeTurns())
        let reference = try #require(try references(for: [frame], in: fixture).first)
        let opening = reference.openingID
        fixture.state.openingID = opening
        let addContext = AgentToolContext(model: model, state: fixture.state, connectionID: fixture.connection,
            openingID: opening, stage: .three, deadline: .now + .seconds(5),
            checkAccess: { _ in }, reportProgress: { _, _ in })
        let placed = try await AgentToolHandler.addMask.run(AgentCall(tool: "add_mask", arguments: [
            "kind": .string("sky"), "reference": reference.value,
        ]), addContext)
        try #require(placed.code == nil)
        let step = try stepID(placed)
        let mask = try #require(model.masks(for: frame).first)
        let fill = try #require(model.smartMasks.fills[.init(frame: frame.url, mask: mask.id)]?.task)
        #expect(mask.pendingSmart == [.sky])
        _ = try AgentUndoHistory.agentEditsPlan(in: model, state: fixture.state, stage: .two)

        if undoBeforeMove {
            #expect(try await undo(step, in: fixture).code == nil)
            engine.release()
            await fill.value
            #expect(model.mask(mask.id, for: frame) == nil)
            return
        }

        let moving = try #require(model.roll?.frames.first { $0.url != frame.url })
        let destination = fixture.fixture.root.appendingPathComponent("Destination", isDirectory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        let rollID = try #require(model.bookmarks.addRoll(destination, name: "Destination", origin: .inPlace)).id
        let generation = model.manualGeneration
        model.moveFrames([moving], toRoll: rollID)
        let move = try #require(model.frameMoveTask)
        await move.value
        try #require(FileManager.default.fileExists(atPath: destination.appendingPathComponent(moving.url.lastPathComponent).path))
        #expect(model.manualGeneration == generation)
        #expect(model.mask(mask.id, for: frame)?.pendingSmart == [.sky])

        let undoCall = AgentCall(tool: "undo", arguments: ["step_id": .string(step.uuidString)])
        let oldContext = AgentToolContext(model: model, state: fixture.state, connectionID: fixture.connection,
            openingID: opening, stage: .two, deadline: .now + .seconds(30),
            checkAccess: { _ in }, reportProgress: { _, _ in })
        await #expect(throws: AgentCode.rollChanged) {
            try await AgentToolHandler.undo.run(undoCall, oldContext)
        }

        let current = try context(in: fixture)
        #expect(current.openingID != opening)
        #expect(try await AgentToolHandler.undo.run(undoCall, current).code == .undoUnavailable)
        #expect(throws: AgentCode.undoUnavailable) {
            try AgentUndoHistory.agentEditsPlan(in: model, state: fixture.state, stage: .two)
        }

        engine.release()
        await fill.value
        let filled = try #require(model.mask(mask.id, for: frame))
        #expect(filled.pendingSmart.isEmpty && model.manualAdjustments(for: frame).masks.rasters.map(\.id) == [engine.raster.identity])
        await #expect(throws: AgentCode.rollChanged) {
            try await AgentToolHandler.undo.run(undoCall, oldContext)
        }
        #expect(try await undo(step, in: fixture).code == .undoUnavailable)
        #expect(throws: AgentCode.undoUnavailable) {
            try AgentUndoHistory.agentEditsPlan(in: model, state: fixture.state, stage: .two)
        }
        #expect(fixture.manager.canUndo)
        try await model.flushManualSaves()
    }

    @Test(arguments: [false, true])
    func undoRefusesOutdatedBaselineAfterReset(stockUpdatedAfterReset: Bool) async throws {
        let fixture = try await BatchEditFixture.open()
        defer { fixture.remove() }
        let frame = fixture.frames[1], model = fixture.model
        let stock = updateUndoFixtureStock(in: model, midGray: 0.18)
        model.setStock(stock, for: frame)
        try await model.flushManualSaves()
        _ = try await adjustExposure(0.25, on: frame, in: fixture)
        try #require(model.manualEdits[frame.url]?.baseline.stockID == "undo-pin-test")
        if !stockUpdatedAfterReset {
            _ = updateUndoFixtureStock(in: model, midGray: 0.2)
            try #require(model.adjustmentIssue(for: frame) != nil)
        }
        fixture.manager.removeAllActions()

        let reset = try await batchCall(.resetFrames, [
            "mode": .string(stockUpdatedAfterReset ? "same_as_roll" : "current_auto"),
            "references": .array([try fixture.reference(frame).value]),
        ], in: fixture)
        let step = try stepID(reset)
        if stockUpdatedAfterReset { _ = updateUndoFixtureStock(in: model, midGray: 0.2) }
        try await expectUndoRefusedWithoutWrites(step, on: frame, in: fixture)

        try AgentUndoHistory.undoAgentEdits(in: model, state: fixture.state, stage: .two)
        #expect(model.adjustmentIssue(for: frame)?.contains("stock has changed") == true)
        try await model.flushManualSaves()
    }

    @Test func undoAllowsUpdatedStockWithoutADependentPin() async throws {
        let fixture = try await BatchEditFixture.open()
        defer { fixture.remove() }
        let frame = fixture.frames[1], model = fixture.model
        let stock = updateUndoFixtureStock(in: model, midGray: 0.18)
        model.setStock(stock, for: frame)
        try await model.flushManualSaves()
        let reset = try await batchCall(.resetFrames, [
            "mode": .string("same_as_roll"), "references": .array([try fixture.reference(frame).value]),
        ], in: fixture)
        let step = try stepID(reset)
        _ = updateUndoFixtureStock(in: model, midGray: 0.2)
        let result = try await batchCall(.undo, ["step_id": .string(step.uuidString)], in: fixture)
        #expect(result.fields["outcome"] == .string("applied"))
        #expect(model.frameControls(frame).stock == "undo-pin-test")
        #expect(model.manualEdits[frame.url] == nil && model.adjustmentIssue(for: frame) == nil)
        try await model.flushManualSaves()
    }

    @Test(arguments: [false, true])
    func undoRollLookPreservesAnExistingAdjustmentIssue(unreadableRAW: Bool) async throws {
        let fixture = try await BatchEditFixture.open()
        defer { fixture.remove() }
        let model = fixture.model, broken = fixture.frames[1]
        let issue = if unreadableRAW {
            try await makeUndoFixtureRawUnavailable(broken, in: fixture)
        } else {
            try await makeUndoFixtureOwnPinOutdated(broken, in: fixture)
        }
        fixture.manager.removeAllActions()
        let before = ReplayState(model, frames: [broken])
        let step = try await changeUndoRollLook(to: 1, in: fixture)
        try #require(model.rollLook != before.look)
        let result = try await batchCall(.undo, ["step_id": .string(step.uuidString)], in: fixture)
        #expect(result.code == nil && result.fields["roll_save"] == .string("saved"))
        #expect(ReplayState(model, frames: [broken]) == before)
        #expect(model.adjustmentIssue(for: broken) == issue)
        try await model.flushManualSaves()
    }

    @Test func undoAdjustmentStillWorksWithAnUnrelatedExistingIssue() async throws {
        let fixture = try await BatchEditFixture.open()
        defer { fixture.remove() }
        let model = fixture.model, edited = fixture.frames[0], broken = fixture.frames[1]
        let issue = try await makeUndoFixtureOwnPinOutdated(broken, in: fixture)
        let before = ReplayState(model, frames: [edited, broken])
        let step = try await adjustExposure(0.25, on: edited, in: fixture)
        let result = try await batchCall(.undo, ["step_id": .string(step.uuidString)], in: fixture)
        #expect(result.code == nil && result.fields["outcome"] == .string("applied"))
        let outcomes = try self.outcomes(result)
        #expect(outcomes.first?["save"] == .string("saved"))
        #expect(ReplayState(model, frames: [edited, broken]) == before)
        #expect(model.adjustmentIssue(for: broken) == issue)
        try await model.flushManualSaves()
    }

    private func makeUndoFixtureRawUnavailable(_ frame: Frame, in fixture: BatchEditFixture) async throws -> String {
        try FileManager.default.moveItem(at: frame.url, to: frame.url.appendingPathExtension("absent"))
        await fixture.model.prepareManualAdjustments(for: frame)
        return try #require(fixture.model.adjustmentIssue(for: frame))
    }

    private func makeUndoFixtureOwnPinOutdated(_ frame: Frame, in fixture: BatchEditFixture) async throws -> String {
        let model = fixture.model
        let stock = updateUndoFixtureStock(in: model, midGray: 0.18)
        model.setStock(stock, for: frame)
        _ = try await adjustExposure(0.25, on: frame, in: fixture)
        try await model.flushManualSaves()
        try #require(model.adjustmentIssue(for: frame) == nil)
        _ = updateUndoFixtureStock(in: model, midGray: 0.2)
        return try #require(model.adjustmentIssue(for: frame))
    }

    @Test(arguments: [false, true])
    func undoRollLookRefusesAnOutdatedPinOnAFollowingFrame(withUnrelatedIssue: Bool) async throws {
        let fixture = try await BatchEditFixture.open()
        defer { fixture.remove() }
        let frame = fixture.frames[1], model = fixture.model
        let original = try #require(model.currentStock)
        let originalDigest = try #require(model.stockDigests[safe: model.stockIndex])
        let custom = updateUndoFixtureStock(in: model, midGray: 0.18)
        let folder = try #require(model.roll?.folder)
        _ = try model.setRollLook(for: folder, stockID: model.installedStocks[custom].id,
                                  controls: model.controls, actionName: "Stock", selecting: [])
        _ = try await adjustExposure(0.25, on: frame, in: fixture)
        try #require(model.manualEdits[frame.url]?.baseline.stockID == "undo-pin-test")
        _ = updateUndoFixtureStock(in: model, midGray: 0.2)
        try #require(model.adjustmentIssue(for: frame) != nil)
        let broken = fixture.frames[2]
        let existingIssue = if withUnrelatedIssue {
            try await makeUndoFixtureRawUnavailable(broken, in: fixture)
        } else {
            nil as String?
        }
        let opening = try #require(fixture.state.references.synchronize(with: model))
        let revision = try #require(fixture.state.references.rollLook(in: model).revision)
        let stockRevision = try #require(AgentReferences.stockRevision(original, renderDigest: originalDigest))
        let look = try await batchCall(.setRollLook, [
            "opening_id": .string(opening.uuidString), "revision": .string(revision),
            "stock": .object(["id": .string(original.id), "revision": .string(stockRevision)]),
        ], in: fixture)
        let step = try stepID(look)
        let afterLook = model.rollLook
        let afterRevision = fixture.state.references.rollLook(in: model).revision
        try await expectUndoRefusedWithoutWrites(step, on: frame, in: fixture)
        #expect(model.rollLook == afterLook && fixture.state.references.rollLook(in: model).revision == afterRevision)
        #expect(model.adjustmentIssue(for: broken) == existingIssue)
    }

    @Test func popoverUndoesBothStepsAfterNativeRedo() async throws {
        let fixture = try await BatchEditFixture.open()
        defer { fixture.remove() }
        let frame = fixture.frames[1], model = fixture.model
        _ = try await adjustExposure(0.5, on: frame, in: fixture)
        _ = try await adjustExposure(0.75, on: frame, in: fixture)
        fixture.manager.undo()
        fixture.manager.redo()
        try #require(model.manualAdjustments(for: frame).exposureEV == 0.75)
        try AgentUndoHistory.undoAgentEdits(in: model, state: fixture.state, stage: .two)
        #expect(model.manualAdjustments(for: frame).exposureEV == 0)
        fixture.manager.undo()
        #expect(model.manualAdjustments(for: frame).exposureEV == 0.75)
        try await model.flushManualSaves()
    }

    @Test func popoverUndoesThreeStepsAfterTwoNativeRedos() async throws {
        let fixture = try await BatchEditFixture.open()
        defer { fixture.remove() }
        let frame = fixture.frames[1], model = fixture.model
        for stops in [0.25, 0.5, 0.75] { _ = try await adjustExposure(stops, on: frame, in: fixture) }
        fixture.manager.undo()
        fixture.manager.undo()
        try #require(model.manualAdjustments(for: frame).exposureEV == 0.25)
        fixture.manager.redo()
        fixture.manager.redo()
        try #require(model.manualAdjustments(for: frame).exposureEV == 0.75)
        try AgentUndoHistory.undoAgentEdits(in: model, state: fixture.state, stage: .two)
        #expect(model.manualAdjustments(for: frame).exposureEV == 0)
        try await model.flushManualSaves()
    }

    @Test func nativeRedoKeepsTheHandEditBoundary() async throws {
        let fixture = try await BatchEditFixture.open()
        defer { fixture.remove() }
        let frame = fixture.frames[1], model = fixture.model
        _ = try await adjustExposure(0.25, on: frame, in: fixture)
        fixture.manager.groupsByEvent = false
        fixture.manager.beginUndoGrouping()
        model.beginManualGesture(for: frame)
        _ = model.setManualAdjustments(try model.manualAdjustments(for: frame).setting(.exposure, to: 0.5), for: frame)
        model.endManualGesture(for: frame)
        fixture.manager.endUndoGrouping()
        _ = try await adjustExposure(0.75, on: frame, in: fixture)
        fixture.manager.undo()
        fixture.manager.redo()
        try #require(model.manualAdjustments(for: frame).exposureEV == 0.75)
        try AgentUndoHistory.undoAgentEdits(in: model, state: fixture.state, stage: .two)
        #expect(model.manualAdjustments(for: frame).exposureEV == 0.5)
        try await model.flushManualSaves()
    }

    @Test func unverifiedRedoOnlyLeavesTheToolReceiptsStale() async throws {
        let fixture = try await BatchEditFixture.open()
        defer { fixture.remove() }
        let frame = fixture.frames[1], model = fixture.model
        _ = try await adjustExposure(0.5, on: frame, in: fixture)
        _ = try await adjustExposure(0.75, on: frame, in: fixture)
        let receipts = fixture.state.changes.map { $0.revisions[frame.url]?.after }
        fixture.manager.undo()
        model.manualUndoManager = nil
        model.beginManualGesture(for: frame)
        _ = model.setManualAdjustments(try model.manualAdjustments(for: frame).setting(.exposure, to: 0.25), for: frame)
        model.endManualGesture(for: frame)
        model.manualUndoManager = fixture.manager
        try #require(fixture.manager.canRedo)
        fixture.manager.redo()
        try #require(model.manualAdjustments(for: frame).exposureEV == 0.75)
        try AgentUndoHistory.undoAgentEdits(in: model, state: fixture.state, stage: .two)
        #expect(model.manualAdjustments(for: frame).exposureEV == 0)
        fixture.manager.undo()
        #expect(model.manualAdjustments(for: frame).exposureEV == 0.75)
        #expect(fixture.state.changes.map { $0.revisions[frame.url]?.after } == receipts)
        try await model.flushManualSaves()
    }

    @Test func nativeUndoLeavesTheRemainingRunAvailableInThePopover() async throws {
        let fixture = try await BatchEditFixture.open()
        defer { fixture.remove() }
        let frame = fixture.frames[1], model = fixture.model
        _ = try await adjustExposure(0.5, on: frame, in: fixture)
        _ = try await adjustExposure(0.75, on: frame, in: fixture)
        fixture.manager.undo()
        try #require(model.manualAdjustments(for: frame).exposureEV == 0.5)
        try AgentUndoHistory.undoAgentEdits(in: model, state: fixture.state, stage: .two)
        #expect(model.manualAdjustments(for: frame).exposureEV == 0)
        fixture.manager.undo()
        #expect(model.manualAdjustments(for: frame).exposureEV == 0.5)
        try await model.flushManualSaves()
    }

    @Test func initiatingConnectionCanUndoARedoneAdjustment() async throws {
        let fixture = try await BatchEditFixture.open()
        defer { fixture.remove() }
        let frame = fixture.frames[1], model = fixture.model
        _ = try await adjustExposure(0.5, on: frame, in: fixture)
        let step = try await adjustExposure(0.75, on: frame, in: fixture)
        fixture.manager.undo()
        fixture.manager.redo()
        let result = try await batchCall(.undo, ["step_id": .string(step.uuidString)], in: fixture)
        #expect(result.fields["outcome"] == .string("applied"))
        #expect(model.manualAdjustments(for: frame).exposureEV == 0.5)
        try await model.flushManualSaves()
    }

    @Test(arguments: [false, true], [false, true])
    func rollLookThenUncapturedFrameAcceptsNativeRedo(adjust: Bool, throughPopover: Bool) async throws {
        let fixture = try await BatchEditFixture.open()
        defer { fixture.remove() }
        let model = fixture.model, frame = fixture.frames[1]
        let initial = ReplayState(model, frames: [frame])
        _ = try await changeUndoRollLook(in: fixture)
        let withLook = ReplayState(model, frames: [frame])
        let step = if adjust {
            try await adjustExposure(0.5, on: frame, in: fixture)
        } else {
            try await stepID(batchCall(.setFlags, [
                "references": .array([try fixture.reference(frame).value]), "flagged": .bool(true),
            ], in: fixture))
        }
        let applied = ReplayState(model, frames: [frame])
        fixture.manager.undo()
        fixture.manager.undo()
        try #require(ReplayState(model, frames: [frame]) == initial)
        fixture.manager.redo()
        fixture.manager.redo()
        try #require(ReplayState(model, frames: [frame]) == applied)

        try await expectRedoneRunUndo(step, throughPopover: throughPopover, frames: [frame],
                                      restored: throughPopover ? initial : withLook, applied: applied, in: fixture)
    }

    @Test(arguments: [false, true])
    func rollLookThenPasteAcceptsNativeRedo(throughPopover: Bool) async throws {
        let fixture = try await BatchEditFixture.open()
        defer { fixture.remove() }
        let model = fixture.model, source = fixture.frames[0], target = fixture.frames[1]
        let frames = [source, target]
        try await changeReplayFrameByHand(source, to: 0.75, in: fixture)
        fixture.manager.removeAllActions()
        let initial = ReplayState(model, frames: frames)
        _ = try await changeUndoRollLook(in: fixture)
        let withLook = ReplayState(model, frames: frames)
        let step = try await stepID(batchCall(.pasteAdjustments, [
            "source": .object(["frame": try fixture.reference(source).value]),
            "references": .array([try fixture.reference(target).value]),
            "mode": .string("only"), "parts": .array([.string("light")]),
        ], in: fixture))
        try #require(model.manualAdjustments(for: target).exposureEV == 0.75)
        try await checkNativeRoundTrip(2, step: step, throughPopover: throughPopover, frames: frames,
                                       initial: initial, beforeNewest: withLook, in: fixture)
    }

    @Test(arguments: [false, true])
    func rollLookThenPendingSkyAcceptsNativeRedo(throughPopover: Bool) async throws {
        let fixture = try await BatchEditFixture.open()
        let engine = try DeferredSkyFill()
        defer { engine.release(); fixture.remove() }
        let model = fixture.model, frame = fixture.frames[1]
        let frames = [frame]
        model.smartMasks.inference = MaskInference(engine: engine, turns: DecodeTurns())
        let initial = ReplayState(model, frames: frames)
        _ = try await changeUndoRollLook(in: fixture)
        let withLook = ReplayState(model, frames: frames)
        let step = try await stepID(batchCall(.addMask, [
            "kind": .string("sky"), "reference": try fixture.reference(frame).value,
        ], in: fixture, stage: .three))
        let mask = try #require(model.masks(for: frame).first)
        let key = SmartMasks.RunKey(frame: frame.url, mask: mask.id)
        let first = try #require(model.smartMasks.fills[key]?.task)
        fixture.manager.undo()
        fixture.manager.undo()
        try #require(ReplayState(model, frames: frames) == initial)
        fixture.manager.redo()
        fixture.manager.redo()
        try #require(model.mask(mask.id, for: frame)?.pendingSmart == [.sky])
        let restarted = try #require(model.smartMasks.fills[key]?.task)
        engine.release()
        await first.value
        await restarted.value
        try #require(model.manualAdjustments(for: frame).masks.rasters.map(\.id) == [engine.raster.identity])
        let applied = ReplayState(model, frames: frames)
        try await expectRedoneRunUndo(step, throughPopover: throughPopover, frames: frames,
                                      restored: throughPopover ? initial : withLook, applied: applied, in: fixture)
    }

    @Test(arguments: [false, true])
    func rollLookThenTwoUncapturedFramesAcceptsNativeRedo(throughPopover: Bool) async throws {
        let fixture = try await BatchEditFixture.open()
        defer { fixture.remove() }
        let frames = [fixture.frames[0], fixture.frames[1]], model = fixture.model
        let initial = ReplayState(model, frames: frames)
        _ = try await changeUndoRollLook(in: fixture)
        _ = try await flagForReplay(frames[0], in: fixture)
        let withFirst = ReplayState(model, frames: frames)
        let step = try await flagForReplay(frames[1], in: fixture)
        try await checkNativeRoundTrip(3, step: step, throughPopover: throughPopover, frames: frames,
                                       initial: initial, beforeNewest: withFirst, in: fixture)
    }

    @Test(arguments: [false, true])
    func rollLookBridgesCapturedAndUncapturedFramesOnRedo(throughPopover: Bool) async throws {
        let fixture = try await BatchEditFixture.open()
        defer { fixture.remove() }
        let frames = [fixture.frames[0], fixture.frames[1]], model = fixture.model
        let initial = ReplayState(model, frames: frames)
        _ = try await adjustExposure(0.25, on: frames[0], in: fixture)
        _ = try await changeUndoRollLook(in: fixture)
        _ = try await adjustExposure(0.5, on: frames[0], in: fixture)
        let withCaptured = ReplayState(model, frames: frames)
        let step = try await flagForReplay(frames[1], in: fixture)
        try await checkNativeRoundTrip(4, step: step, throughPopover: throughPopover, frames: frames,
                                       initial: initial, beforeNewest: withCaptured, in: fixture)
    }

    @Test(arguments: [false, true])
    func replayingOnlyTheLookLeavesItUndoable(throughPopover: Bool) async throws {
        let fixture = try await BatchEditFixture.open()
        defer { fixture.remove() }
        let frame = fixture.frames[1], model = fixture.model
        let frames = [frame], initial = ReplayState(model, frames: [frame])
        let look = try await changeUndoRollLook(in: fixture)
        let withLook = ReplayState(model, frames: frames)
        _ = try await flagForReplay(frame, in: fixture)
        fixture.manager.undo()
        fixture.manager.undo()
        fixture.manager.redo()
        try #require(ReplayState(model, frames: frames) == withLook)
        try await expectRedoneRunUndo(look, throughPopover: throughPopover, frames: frames,
                                      restored: initial, applied: withLook, in: fixture)
    }

    @Test(arguments: [false, true])
    func twoRollLooksWithAFrameStepAcceptNativeRedo(throughPopover: Bool) async throws {
        let fixture = try await BatchEditFixture.open()
        defer { fixture.remove() }
        let frame = fixture.frames[1], model = fixture.model
        let frames = [frame], initial = ReplayState(model, frames: [frame])
        _ = try await changeUndoRollLook(in: fixture)
        _ = try await flagForReplay(frame, in: fixture)
        let withFlag = ReplayState(model, frames: frames)
        let step = try await changeUndoRollLook(to: 1, in: fixture)
        try await checkNativeRoundTrip(3, step: step, throughPopover: throughPopover, frames: frames,
                                       initial: initial, beforeNewest: withFlag, in: fixture)
    }

    @Test func handEditAfterRollAndFlagRedoEndsTheRun() async throws {
        let fixture = try await BatchEditFixture.open()
        defer { fixture.remove() }
        let frame = fixture.frames[1], model = fixture.model
        _ = try await changeUndoRollLook(in: fixture)
        let flag = try await flagForReplay(frame, in: fixture)
        replayNativeSteps(2, on: fixture.manager)
        let applied = ReplayState(model, frames: [frame])
        try await changeReplayFrameByHand(frame, to: 0.25, in: fixture)
        #expect(try await batchCall(.undo, ["step_id": .string(flag.uuidString)], in: fixture).code == .undoUnavailable)
        #expect(throws: AgentCode.undoUnavailable) {
            try AgentUndoHistory.undoAgentEdits(in: model, state: fixture.state, stage: .two)
        }
        fixture.manager.undo()
        #expect(ReplayState(model, frames: [frame]) == applied)
        try await model.flushManualSaves()
    }

    @Test func rawChangeBeforeRollAndFlagRedoCannotRefreshTheFlagReceipt() async throws {
        let fixture = try await BatchEditFixture.open()
        defer { fixture.remove() }
        let frame = fixture.frames[1], model = fixture.model
        _ = try await changeUndoRollLook(in: fixture)
        let flag = try await flagForReplay(frame, in: fixture)
        let receipt = try #require(fixture.state.changes.last?.revisions[frame.url]?.after)
        fixture.manager.undo()
        fixture.manager.undo()

        let source = SourceStamp.of(frame.url)
        var bytes = try Data(contentsOf: frame.url)
        // Change the toy RAW's shutter denominator while preserving its size and capture date.
        let shutter = 8 + 2 + 12 + 4 + 2 + 5 * 12 + 4
        bytes[shutter + 4] ^= 1
        try bytes.write(to: frame.url)
        try #require(SourceStamp.of(frame.url) != source)
        try #require(model.forgetChangedSources())
        _ = try fixture.reference(frame)
        fixture.manager.redo()
        fixture.manager.redo()
        try #require(model.isFlagged(frame))
        #expect(fixture.state.changes.last?.revisions[frame.url]?.after == receipt)
        #expect(try await batchCall(.undo, ["step_id": .string(flag.uuidString)], in: fixture).code == .undoUnavailable)
        #expect(throws: AgentCode.undoUnavailable) {
            try AgentUndoHistory.undoAgentEdits(in: model, state: fixture.state, stage: .two)
        }
        fixture.manager.undo()
        #expect(!model.isFlagged(frame))
    }

    @Test func stockReloadBetweenUndoAndRollRedoOnlyLeavesTheToolReceiptStale() async throws {
        let fixture = try await BatchEditFixture.open()
        defer { fixture.remove() }
        let frame = fixture.frames[1], model = fixture.model
        _ = try await changeUndoRollLook(in: fixture)
        let flag = try await flagForReplay(frame, in: fixture)
        let receipt = try #require(fixture.state.changes.last?.revisions[frame.url]?.after)
        fixture.manager.undo()
        fixture.manager.undo()
        _ = updateUndoFixtureStock(in: model, midGray: 0.2)
        fixture.manager.redo()
        fixture.manager.redo()
        try #require(model.isFlagged(frame))
        #expect(fixture.state.changes.last?.revisions[frame.url]?.after == receipt)
        #expect(try await batchCall(.undo, ["step_id": .string(flag.uuidString)], in: fixture).code == .undoUnavailable)
        try AgentUndoHistory.undoAgentEdits(in: model, state: fixture.state, stage: .two)
        #expect(!model.isFlagged(frame))
        fixture.manager.undo()
        #expect(model.isFlagged(frame))
        fixture.manager.undo()
        #expect(!model.isFlagged(frame))
    }

    @Test(arguments: [1, 2, 3], [false, true])
    func interleavedFramesAcceptPartialAndCompleteNativeRedo(count: Int, throughPopover: Bool) async throws {
        let fixture = try await BatchEditFixture.open()
        defer { fixture.remove() }
        let frames = [fixture.frames[0], fixture.frames[1]], model = fixture.model
        let initial = ReplayState(model, frames: frames)
        _ = try await adjustExposure(0.25, on: frames[0], in: fixture)
        _ = try await adjustExposure(0.5, on: frames[1], in: fixture)
        let beforeNewest = ReplayState(model, frames: frames)
        let step = try await adjustExposure(0.75, on: frames[0], in: fixture)
        let applied = ReplayState(model, frames: frames)
        replayNativeSteps(count, on: fixture.manager)
        try #require(ReplayState(model, frames: frames) == applied)
        try await expectRedoneRunUndo(step, throughPopover: throughPopover, frames: frames,
                                      restored: throughPopover ? initial : beforeNewest, applied: applied, in: fixture)
    }

    @Test(arguments: [false, true])
    func multiFrameBatchKeepsItsPlaceInARedoneRun(throughPopover: Bool) async throws {
        let fixture = try await BatchEditFixture.open()
        defer { fixture.remove() }
        let frames = [fixture.frames[0], fixture.frames[1]], model = fixture.model
        let initial = ReplayState(model, frames: frames)
        _ = try await changeUndoRollLook(in: fixture)
        _ = try await stepID(batchCall(.adjustFrames, [
            "references": .array(try frames.map { try fixture.reference($0).value }),
            "light": .object(["exposure": .number(0.5)]),
        ], in: fixture))
        let withBatch = ReplayState(model, frames: frames)
        let step = try await flagForReplay(frames[0], in: fixture)
        try await checkNativeRoundTrip(3, step: step, throughPopover: throughPopover, frames: frames,
                                       initial: initial, beforeNewest: withBatch, in: fixture)
    }

    @Test(arguments: [false, true])
    func newAgentStepAfterNativeUndoContinuesTheRemainingRun(throughPopover: Bool) async throws {
        let fixture = try await BatchEditFixture.open()
        defer { fixture.remove() }
        let frame = fixture.frames[1], model = fixture.model
        let frames = [frame], initial = ReplayState(model, frames: [frame])
        _ = try await adjustExposure(0.25, on: frame, in: fixture)
        let withFirst = ReplayState(model, frames: frames)
        _ = try await adjustExposure(0.5, on: frame, in: fixture)
        fixture.manager.undo()
        try #require(ReplayState(model, frames: frames) == withFirst)
        let step = try await adjustExposure(0.75, on: frame, in: fixture)
        let applied = ReplayState(model, frames: frames)
        try await expectRedoneRunUndo(step, throughPopover: throughPopover, frames: frames,
                                      restored: throughPopover ? initial : withFirst, applied: applied, in: fixture)
    }

    @Test func handStepAfterNativeUndoKeepsThePopoverUnavailable() async throws {
        let fixture = try await BatchEditFixture.open()
        defer { fixture.remove() }
        let frame = fixture.frames[1], model = fixture.model
        let first = try await adjustExposure(0.25, on: frame, in: fixture)
        let withFirst = ReplayState(model, frames: [frame])
        _ = try await adjustExposure(0.5, on: frame, in: fixture)
        fixture.manager.undo()
        try await changeReplayFrameByHand(frame, to: 0.75, in: fixture)
        #expect(try await batchCall(.undo, ["step_id": .string(first.uuidString)], in: fixture).code == .undoUnavailable)
        #expect(throws: AgentCode.undoUnavailable) {
            try AgentUndoHistory.undoAgentEdits(in: model, state: fixture.state, stage: .two)
        }
        fixture.manager.undo()
        #expect(ReplayState(model, frames: [frame]) == withFirst)
        try await model.flushManualSaves()
    }

    @Test func popoverCanTakeBackAFlagAfterBothGroupsReplay() async throws {
        let fixture = try await BatchEditFixture.open()
        defer { fixture.remove() }
        let model = fixture.model, frame = fixture.frames[1]
        let initial = ReplayState(model, frames: [frame])
        _ = try await flagForReplay(frame, in: fixture)
        let flagged = ReplayState(model, frames: [frame])
        try AgentUndoHistory.undoAgentEdits(in: model, state: fixture.state, stage: .two)
        replayNativeSteps(2, on: fixture.manager)
        try #require(ReplayState(model, frames: [frame]) == initial)
        fixture.manager.undo()
        try #require(ReplayState(model, frames: [frame]) == flagged)
        try AgentUndoHistory.undoAgentEdits(in: model, state: fixture.state, stage: .two)
        #expect(ReplayState(model, frames: [frame]) == initial)
        fixture.manager.undo()
        #expect(ReplayState(model, frames: [frame]) == flagged)
        try await model.flushManualSaves()
    }

    @Test func unregisteredFlagChangesBackToTheSameValueLeaveTheToolReceiptStale() async throws {
        let fixture = try await BatchEditFixture.open()
        defer { fixture.remove() }
        let model = fixture.model, frame = fixture.frames[1]
        let step = try await flagForReplay(frame, in: fixture)
        let receipt = try #require(fixture.state.changes.last?.revisions[frame.url]?.after)
        fixture.manager.undo()
        model.manualUndoManager = nil
        model.setFlag(true, for: frame)
        model.setFlag(false, for: frame)
        model.manualUndoManager = fixture.manager
        fixture.manager.redo()
        try #require(model.isFlagged(frame))
        #expect(fixture.state.changes.last?.revisions[frame.url]?.after == receipt)
        #expect(try await batchCall(.undo, ["step_id": .string(step.uuidString)], in: fixture).code == .undoUnavailable)
        try AgentUndoHistory.undoAgentEdits(in: model, state: fixture.state, stage: .two)
        #expect(!model.isFlagged(frame))
        fixture.manager.undo()
        #expect(model.isFlagged(frame))
        await model.flagSave?.value
    }

    @Test func undoingAHandEditExposesTheEarlierAgentRun() async throws {
        let fixture = try await BatchEditFixture.open()
        defer { fixture.remove() }
        let model = fixture.model, frame = fixture.frames[0]
        let initial = ReplayState(model, frames: [frame])
        for value in [0.25, 0.5, 0.25, 0.5, 0.25] {
            _ = try await adjustExposure(value, on: frame, in: fixture)
        }
        let applied = ReplayState(model, frames: [frame])
        try await changeReplayFrameByHand(frame, to: 0.75, in: fixture)
        fixture.manager.undo()
        try #require(ReplayState(model, frames: [frame]) == applied)
        try AgentUndoHistory.undoAgentEdits(in: model, state: fixture.state, stage: .two)
        #expect(ReplayState(model, frames: [frame]) == initial)
        fixture.manager.undo()
        #expect(ReplayState(model, frames: [frame]) == applied)
        try await model.flushManualSaves()
    }

    @Test func popoverCanTakeBackTheRunAgainAfterOneNativeUndo() async throws {
        let fixture = try await BatchEditFixture.open()
        defer { fixture.remove() }
        let frame = fixture.frames[1], model = fixture.model
        let frames = [frame], initial = ReplayState(model, frames: [frame])
        _ = try await changeUndoRollLook(in: fixture)
        _ = try await adjustExposure(0.5, on: frame, in: fixture)
        let step = try await flagForReplay(frame, in: fixture)
        let applied = ReplayState(model, frames: frames)
        for _ in 0..<2 {
            try await expectRedoneRunUndo(step, throughPopover: true, frames: frames,
                                          restored: initial, applied: applied, in: fixture)
        }
    }

    @Test(arguments: [false, true])
    func nativeRedoPreservesTheOwnersOfAJoinedRun(throughPopover: Bool) async throws {
        let fixture = try await BatchEditFixture.open()
        defer { fixture.remove() }
        let frame = fixture.frames[1], model = fixture.model
        let frames = [frame], initial = ReplayState(model, frames: [frame])
        _ = try await changeUndoRollLook(in: fixture)
        let withLook = ReplayState(model, frames: frames)
        let second = UUID()
        let step = try await flagForReplay(frame, in: fixture, connection: second)
        let applied = ReplayState(model, frames: frames)
        replayNativeSteps(2, on: fixture.manager)
        #expect(try await batchCall(.undo, ["step_id": .string(step.uuidString)], in: fixture).code == .undoUnavailable)
        try await expectRedoneRunUndo(step, throughPopover: throughPopover, frames: frames,
                                      restored: throughPopover ? initial : withLook, applied: applied,
                                      in: fixture, connection: second)
    }

    private func flagForReplay(_ frame: Frame, in fixture: BatchEditFixture, connection: UUID? = nil) async throws -> UUID {
        try await stepID(batchCall(.setFlags, [
            "references": .array([try fixture.reference(frame).value]), "flagged": .bool(true),
        ], in: fixture, connection: connection))
    }

    private func changeReplayFrameByHand(_ frame: Frame, to stops: Float, in fixture: BatchEditFixture) async throws {
        let model = fixture.model
        try await fixture.openInspector(on: frame)
        let adjusted = try model.manualAdjustments(for: frame).setting(.exposure, to: stops)
        fixture.manager.groupsByEvent = false
        fixture.manager.beginUndoGrouping()
        model.beginManualGesture(for: frame)
        let applied = model.setManualAdjustments(adjusted, for: frame)
        model.endManualGesture(for: frame)
        fixture.manager.endUndoGrouping()
        model.closeFrame()
        try #require(applied)
    }

    private func replayNativeSteps(_ count: Int, on manager: UndoManager) {
        for _ in 0..<count { manager.undo() }
        for _ in 0..<count { manager.redo() }
    }

    private func checkNativeRoundTrip(_ count: Int, step: UUID, throughPopover: Bool, frames: [Frame],
                                       initial: ReplayState, beforeNewest: ReplayState, in fixture: BatchEditFixture) async throws {
        let applied = ReplayState(fixture.model, frames: frames)
        for _ in 0..<count { fixture.manager.undo() }
        try #require(ReplayState(fixture.model, frames: frames) == initial)
        for _ in 0..<count { fixture.manager.redo() }
        try #require(ReplayState(fixture.model, frames: frames) == applied)
        try await expectRedoneRunUndo(step, throughPopover: throughPopover, frames: frames,
                                      restored: throughPopover ? initial : beforeNewest, applied: applied, in: fixture)
    }


    @Test(arguments: [false, true])
    func unrelatedStockDoesNotBreakFlagReplay(reloadBeforeUndo: Bool) async throws {
        let fixture = try await BatchEditFixture.open()
        defer { fixture.remove() }
        let model = fixture.model, frame = fixture.frames[1]
        let stock = updateUndoFixtureStock(in: model, midGray: 0.18)
        let digest = model.stockDigests[stock]
        let step = try await flagForReplay(frame, in: fixture)
        if !reloadBeforeUndo { fixture.manager.undo() }
        let reference = try fixture.reference(frame)
        _ = updateUndoFixtureStock(in: model, midGray: 0.2)
        #expect(model.stockDigests[stock] != digest)
        #expect(try fixture.reference(frame) == reference)
        if reloadBeforeUndo { fixture.manager.undo() }
        try #require(!model.isFlagged(frame))
        fixture.manager.redo()
        try #require(model.isFlagged(frame))
        #expect(try await batchCall(.undo, ["step_id": .string(step.uuidString)], in: fixture).code == .undoUnavailable)
        try AgentUndoHistory.undoAgentEdits(in: model, state: fixture.state, stage: .two)
        #expect(!model.isFlagged(frame))
        fixture.manager.undo()
        #expect(model.isFlagged(frame))
        await model.flagSave?.value
    }

    @Test func restoredRecipeValuesStayAvailableAcrossHandUndo() async throws {
        let fixture = try await BatchEditFixture.open()
        defer { fixture.remove() }
        let model = fixture.model, frame = fixture.frames[0]
        let step = try await adjustExposure(0.75, on: frame, in: fixture)
        let reference = try fixture.reference(frame)
        let before = model.undoState(for: frame)
        let groups = fixture.manager.undoCount
        let changed = try recipeSnapshot(0.5, from: before)
        saveUngroupedRecipe(changed, for: frame, in: model)
        #expect(throws: AgentCode.undoUnavailable) {
            try AgentUndoHistory.agentEditsPlan(in: model, state: fixture.state, stage: .two)
        }
        saveUngroupedRecipe(before, for: frame, in: model)
        try await model.flushManualSaves()
        #expect(fixture.manager.undoCount == groups && model.undoState(for: frame) == before)
        #expect(try fixture.reference(frame) != reference)
        _ = try AgentUndoHistory.agentEditsPlan(in: model, state: fixture.state, stage: .two)
        try await changeReplayFrameByHand(frame, to: -0.5, in: fixture)
        fixture.manager.undo()
        #expect(model.undoState(for: frame) == before)
        #expect(try await batchCall(.undo, ["step_id": .string(step.uuidString)], in: fixture).code == .undoUnavailable)
        try AgentUndoHistory.undoAgentEdits(in: model, state: fixture.state, stage: .two)
        #expect(model.manualAdjustments(for: frame).exposureEV == 0)
        fixture.manager.undo()
        #expect(model.undoState(for: frame) == before)
        try await model.flushManualSaves()
    }

    @Test func popoverIncludesRestoredFlagAfterUnverifiedRedoAndNewFlag() async throws {
        let fixture = try await BatchEditFixture.open()
        defer { fixture.remove() }
        let model = fixture.model, a = fixture.frames[0], b = fixture.frames[1]
        let step = try await flagForReplay(b, in: fixture)
        fixture.manager.undo()
        try writeUngroupedFlag(true, for: b, in: model)
        try writeUngroupedFlag(false, for: b, in: model)
        fixture.manager.redo()
        #expect(model.isFlagged(b))
        #expect(try await batchCall(.undo, ["step_id": .string(step.uuidString)], in: fixture).code == .undoUnavailable)
        _ = try await flagForReplay(a, in: fixture)
        try AgentUndoHistory.undoAgentEdits(in: model, state: fixture.state, stage: .two)
        #expect(!model.isFlagged(a) && !model.isFlagged(b))
        fixture.manager.undo()
        #expect(model.isFlagged(a) && model.isFlagged(b))
        await model.flagSave?.value
    }

    @Test func popoverStopsAtRecipeDriftUnderANewerFlag() async throws {
        let fixture = try await BatchEditFixture.open()
        defer { fixture.remove() }
        let model = fixture.model, a = fixture.frames[0], b = fixture.frames[1]
        _ = try await adjustExposure(0.25, on: a, in: fixture)
        let changed = try recipeSnapshot(0.5, from: model.undoState(for: a))
        saveUngroupedRecipe(changed, for: a, in: model)
        _ = try await flagForReplay(b, in: fixture)
        try AgentUndoHistory.undoAgentEdits(in: model, state: fixture.state, stage: .two)
        #expect(model.undoState(for: a) == changed && !model.isFlagged(b))
        fixture.manager.undo()
        #expect(model.undoState(for: a) == changed && model.isFlagged(b))
        try await model.flushManualSaves()
    }

    @Test(arguments: [false, true])
    func replayedPopoverStopsAtTheHandGroupAfterAnUngroupedFlagWrite(throughTool: Bool) async throws {
        let fixture = try await BatchEditFixture.open()
        defer { fixture.remove() }
        let model = fixture.model, a = fixture.frames[0], b = fixture.frames[1], c = fixture.frames[2]
        _ = try await flagForReplay(b, in: fixture)
        fixture.manager.groupsByEvent = false
        fixture.manager.beginUndoGrouping()
        model.setFlag(true, for: c)
        fixture.manager.endUndoGrouping()
        let step = try await flagForReplay(a, in: fixture)
        try AgentUndoHistory.undoAgentEdits(in: model, state: fixture.state, stage: .two)
        fixture.manager.undo()
        fixture.manager.undo()
        fixture.manager.redo()
        try writeUngroupedFlag(false, for: b, in: model)
        try writeUngroupedFlag(true, for: b, in: model)
        fixture.manager.redo()
        #expect(!model.isFlagged(a))
        fixture.manager.undo()
        try #require(model.isFlagged(a) && model.isFlagged(b) && model.isFlagged(c))
        if throughTool {
            // Replaying the person's group must preserve verification for the next agent Redo.
            fixture.manager.undo()
            fixture.manager.redo()
            let result = try await batchCall(.undo, ["step_id": .string(step.uuidString)], in: fixture)
            try #require(result.code == nil)
        } else {
            try AgentUndoHistory.undoAgentEdits(in: model, state: fixture.state, stage: .two)
        }
        #expect(!model.isFlagged(a) && model.isFlagged(b) && model.isFlagged(c))
        fixture.manager.undo()
        #expect(model.isFlagged(a) && model.isFlagged(b) && model.isFlagged(c))
        await model.flagSave?.value
    }

    private func recipeSnapshot(_ exposure: Float, from before: ManualUndoState) throws -> ManualUndoState {
        var edit = try #require(before.edit)
        edit.adjustments = try edit.adjustments.setting(.exposure, to: exposure)
        return ManualUndoState(edit: edit, held: before.held, issue: before.issue)
    }

    private func saveUngroupedRecipe(_ snapshot: ManualUndoState, for frame: Frame, in model: RollModel) {
        _ = model.putBack(snapshot, for: frame)
        model.saveManualFrame(frame)
    }

    private func writeUngroupedFlag(_ flagged: Bool, for frame: Frame, in model: RollModel) throws {
        let identity = try #require(model.flagIdentity(frame))
        model.writeFlags([FrameFlagUpdate(frame: frame, identity: identity, isOn: flagged)])
    }

    private enum ReplayOperation: String, CaseIterable, Sendable {
        case adjust, flag, look, hand, undo, redo, popover
        case outsideAdjust, outsideFlag, outsideStock

        static let native: [Self] = [.adjust, .flag, .look, .hand, .undo, .redo, .popover]
    }

    // Used only to enumerate the seven-operation corpus, which has no ungrouped drift.
    private struct ReplayShape {
        var undo: [Bool] = []
        var redo: [Bool] = []

        mutating func advance(_ operation: ReplayOperation) -> Bool {
            switch operation {
            case .undo:
                guard let group = undo.popLast() else { return false }
                redo.append(group)
            case .redo:
                guard let group = redo.popLast() else { return false }
                undo.append(group)
            default:
                if operation == .popover, undo.last != true { return false }
                undo.append([.adjust, .flag, .look].contains(operation))
                redo.removeAll()
            }
            return true
        }
    }

    private enum ReplayValues: Equatable {
        case adjustment(ManualUndoState), flag(Bool), look(RollLook)

        func matches(_ state: ReplayState) -> Bool {
            switch self {
            case .adjustment(let edit): state.edits[0] == edit
            case .flag(let flag): state.flags[1] == flag
            case .look(let look): state.look == look
            }
        }

        func restore(in state: inout ReplayState) {
            switch self {
            case .adjustment(let edit): state.edits[0] = edit
            case .flag(let flag): state.flags[1] = flag
            case .look(let look): state.look = look
            }
        }
    }

    private struct StackOracle {
        struct Edit {
            let receipt: UUID
            let author: UUID
            let opening: UUID
            let sources: [URL: SourceStamp]
            let before: ReplayValues
            let after: ReplayValues

            func matches(_ state: ReplayState, opening: UUID, sources: [URL: SourceStamp]) -> Bool {
                self.opening == opening && self.sources.allSatisfy { sources[$0.key] == $0.value } && after.matches(state)
            }
        }

        enum Group { case agent(Edit), person }

        var undo: [Group] = []
        var redo: [Group] = []

        var newest: Edit? {
            if case .agent(let edit)? = undo.last { return edit }
            return nil
        }

        mutating func push(_ group: Group) {
            undo.append(group)
            redo.removeAll()
        }

        mutating func move(redo isRedo: Bool) {
            if isRedo {
                if let group = redo.popLast() { undo.append(group) }
            } else if let group = undo.popLast() {
                redo.append(group)
            }
        }

        func takeback(from current: ReplayState, opening: UUID, sources: [URL: SourceStamp]) -> ReplayState? {
            var projected = current
            var matched = false
            for group in undo.reversed() {
                guard case .agent(let edit) = group, edit.matches(projected, opening: opening, sources: sources) else { break }
                edit.before.restore(in: &projected)
                matched = true
            }
            return matched ? projected : nil
        }

        func lookSources() -> [URL: SourceStamp] {
            var sources: [URL: SourceStamp] = [:]
            for group in undo.reversed() {
                guard case .agent(let edit) = group else { break }
                sources.merge(edit.sources) { current, _ in current }
            }
            return sources
        }
    }

    @Test func replayOrdersMatchStackOracle() async throws {
        let env = ProcessInfo.processInfo.environment
        let depth = env["ARGENT_REPLAY_ORACLE_DEPTH"].flatMap(Int.init) ?? 2
        let widened = env["ARGENT_REPLAY_ORACLE_ALPHABET"] != "native"
        try #require((1...(widened ? 5 : 7)).contains(depth))
        let clock = ContinuousClock()
        let start = clock.now
        try await checkOracleDomainBoundaries()
        let alphabet = widened ? ReplayOperation.allCases : ReplayOperation.native
        var orders: [[ReplayOperation]] = []
        func collect(_ path: [ReplayOperation], _ shape: ReplayShape) {
            orders.append(path)
            guard path.count < depth else { return }
            for operation in alphabet {
                var next = shape
                // Ungrouped writes can change whether the popover would push a group.
                // In that corpus run every word, including disabled actions.
                if widened || next.advance(operation) { collect(path + [operation], next) }
            }
        }
        collect([], ReplayShape())
        let counts = widened ? [1, 11, 111, 1_111, 11_111, 111_111]
                             : [1, 5, 28, 155, 896, 5_142, 29_922, 173_472]
        try #require(orders.count == counts[depth])

        let workers = depth >= 4 ? 12 : 1
        let shards = (0..<workers).map { index in stride(from: index, to: orders.count, by: workers).map { orders[$0] } }
        let completed = try await withThrowingTaskGroup(of: Int.self) { group in
            for (index, shard) in shards.enumerated() {
                group.addTask { @Sendable in try await Self.runOracleShard(shard, index: index) }
            }
            var completed = 0
            for try await count in group { completed += count }
            return completed
        }
        try #require(completed == orders.count)
        print("Undo stack oracle checked \(completed) orders through depth \(depth) with the \(widened ? "widened" : "native") alphabet in \(start.duration(to: clock.now))")
    }

    private static func runOracleShard(_ orders: [[ReplayOperation]], index: Int) async throws -> Int {
        try await Self().searchOracleOrders(orders, shard: index)
    }

    private func searchOracleOrders(_ orders: [[ReplayOperation]], shard: Int) async throws -> Int {
        let fixture = try await BatchEditFixture.open()
        defer { fixture.remove() }
        let model = fixture.model, frames = fixture.frames, manager = fixture.manager
        let a = frames[0], b = frames[1]
        let other = UUID()
        manager.groupsByEvent = false
        _ = try fixture.reference(a)
        _ = try fixture.reference(b)
        let opening = try #require(fixture.state.references.synchronize(with: model))
        let aSource = try #require(SourceStamp.of(a.url)), bSource = try #require(SourceStamp.of(b.url))
        let sources = [a.url: aSource, b.url: bSource]
        fixture.state.openingID = opening
        model.selection = a.id
        model.openFrame()
        let initial = ReplayState(model, frames: frames)
        for (index, order) in orders.enumerated() {
            try Task.checkCancellation()
            var oracle = StackOracle()
            var receipts: [UUID] = []
            var freshReceipt: UUID?
            var current = initial
            var outside: (before: ManualUndoState, sentinel: ManualUndoState)?
            var path: [ReplayOperation] = []
            func label() -> String { path.map(\.rawValue).joined(separator: " ") }
            for operation in order {
                let before = current
                path.append(operation)
                // An empty Redo cannot replay a group, so the last write is still fresh.
                if operation != .redo || !oracle.redo.isEmpty { freshReceipt = nil }
                switch operation {
                case .adjust, .flag, .look, .hand:
                    let receipt = try await writeOracleStep(operation, before: before, frames: frames, in: fixture)
                    if let receipt {
                        let after = ReplayState(model, frames: frames)
                        let values: (ReplayValues, ReplayValues, [URL: SourceStamp])
                        switch operation {
                        case .adjust: values = (.adjustment(before.edits[0]), .adjustment(after.edits[0]), [a.url: aSource])
                        case .flag: values = (.flag(before.flags[1]), .flag(after.flags[1]), [b.url: bSource])
                        case .look: values = (.look(before.look), .look(after.look), oracle.lookSources())
                        default: preconditionFailure("Expected an agent writer")
                        }
                        receipts.append(receipt)
                        freshReceipt = receipt
                        oracle.push(.agent(.init(receipt: receipt, author: fixture.connection, opening: opening,
                                                sources: values.2, before: values.0, after: values.1)))
                    } else {
                        oracle.push(.person)
                    }
                case .undo, .redo:
                    oracle.move(redo: operation == .redo)
                    if operation == .undo { manager.undo() } else { manager.redo() }
                case .popover:
                    let target = oracle.takeback(from: before, opening: opening, sources: sources)
                    try checkOracleTakeback(target, path: label(), in: fixture)
                    if target != nil { oracle.push(.person) }
                case .outsideAdjust:
                    if let toggle = outside, toggle.sentinel == before.edits[0] {
                        saveUngroupedRecipe(toggle.before, for: a, in: model)
                        outside = nil
                    } else {
                        let sentinel: Float = before.edits[0].edit?.adjustments.exposureEV == 0.875 ? 0.9375 : 0.875
                        if before.edits[0].edit != nil {
                            saveUngroupedRecipe(try recipeSnapshot(sentinel, from: before.edits[0]), for: a, in: model)
                        } else {
                            try await prepareOracleLight(on: a, in: model)
                            model.manualUndoManager = nil
                            defer { model.manualUndoManager = manager }
                            try writeOracleHand(sentinel, on: a, in: model)
                        }
                        outside = (before.edits[0], model.undoState(for: a))
                    }
                case .outsideFlag:
                    try writeUngroupedFlag(!before.flags[1], for: b, in: model)
                case .outsideStock:
                    _ = updateUndoFixtureStock(in: model, midGray: model.stockVersion.isMultiple(of: 2) ? 0.18 : 0.2)
                }
                current = ReplayState(model, frames: frames)
                try checkOraclePosition(oracle, current: current, opening: opening, sources: sources, path: label(), in: fixture)
            }

            // Each prefix is visited independently. The tool and popover probes can clear Redo
            // here without changing any longer order that starts with the same prefix.
            try await checkOracleTool(oracle, receipts: receipts, freshReceipt: freshReceipt, other: other,
                                      current: current, opening: opening, sources: sources, path: label(), in: fixture)
            let target = oracle.takeback(from: current, opening: opening, sources: sources)
            try checkOracleTakeback(target, path: label(), in: fixture)
            if target != nil {
                manager.undo()
                try #require(ReplayState(model, frames: frames) == current, Comment(rawValue: label()))
            }

            try await resetOracleFixture(initial, in: fixture)
            if (index + 1).isMultiple(of: 1000) {
                print("Undo stack oracle shard \(shard) checked \(index + 1)/\(orders.count) orders")
            }
        }
        try await model.flushManualSaves()
        return orders.count
    }

    private func checkOraclePosition(_ oracle: StackOracle, current: ReplayState, opening: UUID,
                                     sources: [URL: SourceStamp], path: String, in fixture: BatchEditFixture) throws {
        try #require(fixture.manager.canUndo == !oracle.undo.isEmpty, Comment(rawValue: path))
        try #require(fixture.manager.canRedo == !oracle.redo.isEmpty, Comment(rawValue: path))
        let available = (try? AgentUndoHistory.agentEditsPlan(in: fixture.model, state: fixture.state, stage: .two)) != nil
        try #require(available == (oracle.takeback(from: current, opening: opening, sources: sources) != nil),
                     Comment(rawValue: path))
    }

    private func checkOracleTakeback(_ target: ReplayState?, path: String, in fixture: BatchEditFixture) throws {
        if let target {
            try AgentUndoHistory.undoAgentEdits(in: fixture.model, state: fixture.state, stage: .two)
            try #require(ReplayState(fixture.model, frames: fixture.frames) == target, Comment(rawValue: path))
        } else {
            let before = ReplayState(fixture.model, frames: fixture.frames)
            #expect(throws: AgentCode.undoUnavailable, Comment(rawValue: path)) {
                try AgentUndoHistory.undoAgentEdits(in: fixture.model, state: fixture.state, stage: .two)
            }
            try #require(ReplayState(fixture.model, frames: fixture.frames) == before, Comment(rawValue: path))
        }
    }

    private func checkOracleTool(_ oracle: StackOracle, receipts: [UUID], freshReceipt: UUID?, other: UUID,
                                 current: ReplayState, opening: UUID, sources: [URL: SourceStamp], path: String,
                                 in fixture: BatchEditFixture) async throws {
        let newest = oracle.newest
        if let wrong = newest?.receipt ?? receipts.last {
            let result = try await batchCall(.undo, ["step_id": .string(wrong.uuidString)], in: fixture, connection: other)
            try #require(result.code == .undoUnavailable, Comment(rawValue: path))
        }
        if let older = receipts.last(where: { $0 != newest?.receipt }) {
            let result = try await batchCall(.undo, ["step_id": .string(older.uuidString)], in: fixture)
            try #require(result.code == .undoUnavailable, Comment(rawValue: path))
        }
        if let newest {
            let matches = newest.matches(current, opening: opening, sources: sources)
            let result = try await batchCall(.undo, ["step_id": .string(newest.receipt.uuidString)],
                                             in: fixture, connection: newest.author)
            if newest.receipt == freshReceipt && matches {
                try #require(result.code == nil, Comment(rawValue: "Fresh author undo: \(path)"))
                try #require(result.fields["outcome"] == .string("applied"), Comment(rawValue: path))
            }
            if result.code == nil {
                try #require(matches, Comment(rawValue: path))
                try #require(result.fields["undone_step_id"] == .string(newest.receipt.uuidString), Comment(rawValue: path))
                var restored = current
                newest.before.restore(in: &restored)
                try #require(ReplayState(fixture.model, frames: fixture.frames) == restored, Comment(rawValue: path))
                fixture.manager.undo()
            } else {
                try #require(result.code == .undoUnavailable, Comment(rawValue: path))
            }
        }
        try #require(ReplayState(fixture.model, frames: fixture.frames) == current, Comment(rawValue: path))
    }

    private func checkOracleDomainBoundaries() async throws {
        for changeOpening in [false, true] {
            let fixture = try await BatchEditFixture.open()
            defer { fixture.remove() }
            let model = fixture.model, b = fixture.frames[1]
            let receipt = try await flagForReplay(b, in: fixture)
            let opening = try #require(fixture.state.openingID)
            let source = try #require(SourceStamp.of(b.url))
            let before = ReplayState(model, frames: fixture.frames)
            var oracle = StackOracle()
            oracle.push(.agent(.init(receipt: receipt, author: fixture.connection, opening: opening,
                                     sources: [b.url: source], before: .flag(false), after: .flag(true))))
            if changeOpening {
                // Keep the native group attached while replacing the agent opening.
                fixture.state.references.clear()
                fixture.state.openingID = fixture.state.references.synchronize(with: model)
                try #require(fixture.state.openingID != opening)
            } else {
                let bytes = try Data(contentsOf: b.url)
                try (bytes + Data([0])).write(to: b.url)
                try #require(SourceStamp.of(b.url) != source)
            }
            try #require(ReplayState(model, frames: fixture.frames) == before)
            let current = try #require(fixture.state.openingID)
            let sources = [b.url: try #require(SourceStamp.of(b.url))]
            try checkOraclePosition(oracle, current: before, opening: current, sources: sources,
                                    path: changeOpening ? "flag new-opening" : "flag replace-raw", in: fixture)
            await model.flagSave?.value
        }
    }

    private func oracleExposure(_ operation: ReplayOperation, before: ReplayState) -> Float {
        let old = before.edits[0].edit?.adjustments.exposureEV ?? 0
        return operation == .adjust ? (old == 0.25 ? 0.5 : 0.25) : (old == -0.25 ? -0.5 : -0.25)
    }

    private func oracleRating(_ before: ReplayState) -> RollControls.RatedAt {
        before.look.controls.ratedAt == .oneStopUnder ? .oneStopOver : .oneStopUnder
    }

    private func writeOracleStep(_ operation: ReplayOperation, before: ReplayState, frames: [Frame],
                                 in fixture: BatchEditFixture) async throws -> UUID? {
        let model = fixture.model
        func reference(_ frame: Frame) throws -> AgentValue {
            try #require(fixture.state.references.reference(for: frame, in: model)).value
        }
        let frame = frames[0]
        if [.adjust, .hand].contains(operation) { try await prepareOracleLight(on: frame, in: model) }
        switch operation {
        case .adjust:
            return try await stepID(batchCall(.adjustFrames, [
                "reference": try reference(frame),
                "light": .object(["exposure": .number(Double(oracleExposure(operation, before: before)))]),
            ], in: fixture))
        case .flag:
            return try await stepID(batchCall(.setFlags, [
                "references": .array([try reference(frames[1])]), "flagged": .bool(!before.flags[1]),
            ], in: fixture))
        case .look:
            return try await changeUndoRollLook(to: oracleRating(before).stops, in: fixture)
        case .hand:
            fixture.manager.beginUndoGrouping()
            defer { fixture.manager.endUndoGrouping() }
            try writeOracleHand(oracleExposure(operation, before: before), on: frame, in: model)
            return nil
        default: preconditionFailure("Expected a writer")
        }
    }

    private func prepareOracleLight(on frame: Frame, in model: RollModel) async throws {
        guard !model.hasManualAdjustments(frame) else { return }
        _ = try #require(await model.settledDecision())
        let index = model.stockIndex(for: frame)
        model.recordVisibleAutomatic(for: frame, stock: index, aim: model.printAim(for: frame),
                                     settings: model.settings(for: frame, stock: index))
    }

    private func writeOracleHand(_ exposure: Float, on frame: Frame, in model: RollModel) throws {
        let adjustment = try model.manualAdjustments(for: frame).setting(.exposure, to: exposure)
        model.beginManualGesture(for: frame)
        defer { model.endManualGesture(for: frame) }
        let applied = model.setManualAdjustments(adjustment, for: frame)
        try #require(applied)
    }

    private func resetOracleFixture(_ initial: ReplayState, in fixture: BatchEditFixture) async throws {
        let model = fixture.model, a = fixture.frames[0], b = fixture.frames[1]
        fixture.manager.removeAllActions()
        model.agentEdits.clearParts()
        fixture.state.changes.removeAll(keepingCapacity: true)
        if model.undoState(for: a) != initial.edits[0] {
            _ = model.putBack(initial.edits[0], for: a)
        }
        if model.isFlagged(b) != initial.flags[1] {
            let identity = try #require(model.flagIdentity(b))
            model.writeFlags([FrameFlagUpdate(frame: b, identity: identity, isOn: initial.flags[1])])
        }
        if model.rollLook != initial.look {
            _ = model.writeRollLook(initial.look)
        }
        for task in Array(model.manualSaveTasks.values) { await task.value }
        await model.flagSave?.value
        try #require(ReplayState(model, frames: fixture.frames) == initial)
    }

    private struct ReplayState: Equatable {
        var look: RollLook
        var edits: [ManualUndoState]
        let own: [FrameControls]
        var flags: [Bool]

        @MainActor
        init(_ model: RollModel, frames: [Frame]) {
            look = model.rollLook
            edits = frames.map(model.undoState)
            own = frames.map(model.frameControls)
            flags = frames.map(model.isFlagged)
        }
    }

    private func changeUndoRollLook(to stops: Int = -1, in fixture: BatchEditFixture) async throws -> UUID {
        let opening = try #require(fixture.state.references.synchronize(with: fixture.model))
        let revision = try #require(fixture.state.references.rollLook(in: fixture.model).revision)
        return try await stepID(batchCall(.setRollLook, [
            "opening_id": .string(opening.uuidString), "revision": .string(revision),
            "rated_at_stops": .integer(Int64(stops)),
        ], in: fixture))
    }

    private func expectRedoneRunUndo(_ step: UUID, throughPopover: Bool, frames: [Frame],
                                     restored: ReplayState, applied: ReplayState, in fixture: BatchEditFixture,
                                     connection: UUID? = nil) async throws {
        if throughPopover {
            try AgentUndoHistory.undoAgentEdits(in: fixture.model, state: fixture.state, stage: .two)
        } else {
            let result = try await batchCall(.undo, ["step_id": .string(step.uuidString)], in: fixture, connection: connection)
            try #require(result.code == nil)
            #expect(result.fields["undone_step_id"] == .string(step.uuidString))
        }
        #expect(ReplayState(fixture.model, frames: frames) == restored)
        fixture.manager.undo()
        #expect(ReplayState(fixture.model, frames: frames) == applied)
        try await fixture.model.flushManualSaves()
    }

    private func adjustExposure(_ stops: Double, on frame: Frame, in fixture: BatchEditFixture) async throws -> UUID {
        try await stepID(batchCall(.adjustFrames, [
            "references": .array([try fixture.reference(frame).value]),
            "light": .object(["exposure": .number(stops)]),
        ], in: fixture))
    }

    private func batchCall(_ handler: AgentToolHandler, _ arguments: AgentObject = [:],
                           in fixture: BatchEditFixture, stage: AgentStage = .two,
                           connection: UUID? = nil) async throws -> AgentToolResult {
        let connection = connection ?? fixture.connection
        let state = fixture.state, model = fixture.model
        let opening = try #require(state.references.synchronize(with: model))
        state.openingID = opening
        if state.connections[connection] == nil {
            state.connect(hostName: "Undo fixture", id: connection)
            _ = try? state.admit(connection, opening: opening)
            try #require(state.allow(connection, opening: opening, changeEdits: true, seePreviews: false))
        }
        let context = AgentToolContext(model: model, state: state, connectionID: connection, openingID: opening,
            stage: stage, deadline: .now + .seconds(4), checkAccess: { _ in }, reportProgress: { _, _ in })
        return try await handler.run(AgentCall(tool: handler.name, arguments: arguments), context)
    }

    private func updateUndoFixtureStock(in model: RollModel, midGray: Float) -> Int {
        let stock = Stock(id: "undo-pin-test", displayName: "Undo Pin Test", status: "synthetic", boxSpeed: 200,
                          densityRange: 2.5, negative: LUT3D.identity(size: 2, encoding: LogEncoding(midGray: midGray)),
                          print: LUT3D.identity(size: 2), origin: .userImported, hasSpec: true)
        let stocks = model.installedStocks.filter { $0.id != stock.id } + [stock]
        model.films?.reloadStocks(stocks)
        model.stockDigests = stocks.map(\.digest)
        model.stockVersion += 1
        return stocks.count - 1
    }

    private func expectUndoRefusedWithoutWrites(_ step: UUID, on frame: Frame, in fixture: BatchEditFixture) async throws {
        let model = fixture.model
        try await model.flushManualSaves()
        try #require(model.adjustmentIssue(for: frame) == nil)
        let reference = try fixture.reference(frame)
        let writes = model.editRevision
        let action = fixture.manager.undoActionName
        let recipe = RecipeStore.besideRaw(frame.url)
        let saved = try Data(contentsOf: recipe)
        let status = try await batchCall(.status, in: fixture)
        try #require(status.fields["newest_step"] == .string(step.uuidString))

        let result = try await batchCall(.undo, ["step_id": .string(step.uuidString)], in: fixture)
        #expect(result.code == .undoUnavailable)
        #expect(try fixture.reference(frame) == reference)
        #expect(model.editRevision == writes)
        #expect(try Data(contentsOf: recipe) == saved)
        #expect(fixture.manager.undoActionName == action)
        #expect(AgentUndoHistory.top(in: model)?.consumed == false)
        #expect(try await batchCall(.status, in: fixture).fields["newest_step"] == .string(step.uuidString))
        #expect(model.adjustmentIssue(for: frame) == nil)
    }

    private func openFixture() async throws -> OpenFrameEditFixture {
        let fixture = try await OpenFrameEditFixture.open()
        do {
            try await Task.sleep(for: .seconds(2))
            return fixture
        } catch {
            fixture.remove()
            throw error
        }
    }

    private func references(for frames: [Frame], in fixture: OpenFrameEditFixture) throws -> [AgentFrameReference] {
        try frames.map { frame in
            _ = try SourceDigests.shared.digest(of: frame.url)
            let reference = try #require(fixture.state.references.reference(for: frame, in: fixture.model))
            try #require(reference.revision != nil)
            return reference
        }
    }

    private func context(in fixture: OpenFrameEditFixture, connection: UUID? = nil,
                         access: @escaping (AgentAccess) throws(AgentCode) -> Void = { _ in }) throws -> AgentToolContext {
        let opening = try fixture.reference().openingID
        fixture.state.openingID = opening
        return AgentToolContext(model: fixture.model, state: fixture.state,
                                connectionID: connection ?? fixture.connection, openingID: opening,
                                stage: .two, deadline: ContinuousClock.now + .seconds(3),
                                checkAccess: access, reportProgress: { _, _ in })
    }

    private func flags(_ refs: [AgentFrameReference], isOn: Bool, in fixture: OpenFrameEditFixture,
                       context supplied: AgentToolContext? = nil) async throws -> AgentToolResult {
        let call = AgentCall(tool: "set_flags", arguments: ["references": .array(refs.map(\.value)), "flagged": .bool(isOn)])
        let context = try supplied ?? context(in: fixture)
        return try await AgentToolHandler.setFlags.run(call, context)
    }

    private func undo(_ id: UUID, in fixture: OpenFrameEditFixture, connection: UUID? = nil) async throws -> AgentToolResult {
        let call = AgentCall(tool: "undo", arguments: ["step_id": .string(id.uuidString)])
        return try await AgentToolHandler.undo.run(call, context(in: fixture, connection: connection))
    }

    private func stepID(_ result: AgentToolResult) throws -> UUID {
        guard case .string(let value)? = result.fields["step_id"] else {
            Issue.record("Missing step ID")
            throw AgentCode.internalError
        }
        return try #require(UUID(uuidString: value))
    }

    private func outcomes(_ result: AgentToolResult) throws -> [AgentObject] {
        guard case .array(let values)? = result.fields["frames"] else {
            Issue.record("Missing frame outcomes")
            throw AgentCode.internalError
        }
        return try values.map { value in
            guard case .object(let row) = value else {
                Issue.record("Frame outcome is not an object")
                throw AgentCode.internalError
            }
            return row
        }
    }
}

private final class DeferredSkyFill: SmartMaskEngine {
    private let gate = AsyncStream<Void>.makeStream()
    let raster: MaskRaster
    var pins: SmartModelPins { SmartModelPins() }

    init() throws {
        raster = try MaskRaster(width: 16, height: 16, plane: Array(repeating: 127, count: 256))
    }

    func availability(of kind: SmartKind) -> SmartAvailability { .available }
    func release() { gate.continuation.finish() }

    func picture(of frame: Frame, lens: LensSettings, stopped: @escaping @Sendable () -> Bool) async -> SmartPictureHandle? {
        SmartPictureHandle(frame: frame.url, content: 0)
    }

    func find(_ kind: SmartKind, on picture: SmartPictureHandle, frame: Frame, sourceSHA256: String,
              stage: @escaping @Sendable (SmartStage) -> Void) async throws -> (SmartResult, MaskFrame) {
        for await _ in gate.stream {}
        let shape = try MaskFrame(orientation: 1, width: 1200, height: 600, decoder: .raw9, lensCorrection: false)
        let provenance = RasterProvenance(engine: "test", engineRevision: "1", parameters: [:], operatingSystem: "test", app: "test",
            input: .init(kind: "neutral-print", width: 1200, height: 600, colorSpace: "sRGB", sourceSHA256: sourceSHA256),
            created: Date(timeIntervalSince1970: 0))
        return (.seed(SmartSeed(kind: kind, raster: raster, provenance: provenance)), shape)
    }

    func unloadSky() async -> Bool { false }
    func releasePictures() {}
}

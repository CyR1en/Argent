import AppKit
import ArgentAgent
@testable import ArgentApp
import ArgentCore
@testable import ArgentRoll
import ArgentTestSupport
import Foundation
import Testing

@MainActor
struct AgentAdjustFramesTests {
    @Test func stageOneExampleUsesTheSameFrameAndANewRevision() throws {
        let tool = try #require(AgentCatalogue.tools(at: .one).first { $0.name == "adjust_frames" })
        let example = try MCPValidation.fixtureExample(for: tool, at: .one)
        let before = try AgentFrameReference(#require(example.arguments["reference"]))
        let after = try AgentFrameReference(#require(example.result["reference"]))
        #expect(before.openingID == after.openingID)
        #expect(before.frameID == after.frameID)
        #expect(before.revision != after.revision)
        #expect(example.result["outcome"] == .string("applied"))
    }

    @Test func firstEditMatchesInspectorAfterReopenAndUndo() async throws {
        let agent = try await OpenFrameEditFixture.open(prepareInspector: false)
        defer { agent.remove() }
        let hand = try await OpenFrameEditFixture.open()
        defer { hand.remove() }

        let reference = try agent.reference()
        let result = try await agent.adjust(reference: reference, light: ["exposure": .number(0.75)])
        #expect(result.fields["outcome"] == .string("applied"))
        #expect(result.fields["save"] == .string("saved"))
        #expect(result.fields["published"] == .bool(true))
        let after = try AgentFrameReference(#require(result.fields["reference"]))
        #expect(after.revision != reference.revision)

        hand.model.beginLightAdjusting(for: hand.frame)
        hand.model.moveLight(.light(.exposure), to: 0.75, for: hand.frame)
        hand.model.endLightAdjusting(for: hand.frame)
        await hand.model.manualSaveTasks[hand.frame.url]?.value

        let agentRecipe = try agent.journal()
        let handRecipe = try hand.journal()
        #expect(agentRecipe.raw.sha256 == handRecipe.raw.sha256)
        #expect(agentRecipe.manual == handRecipe.manual)
        #expect(agentRecipe.render == handRecipe.render)
        #expect(agentRecipe.editLineage != handRecipe.editLineage)
        #expect(agentRecipe.editDate != nil && handRecipe.editDate != nil)
        #expect(try agent.sidecar() == agentRecipe)
        #expect(try hand.sidecar() == handRecipe)

        let agentReopened = try await agent.reopen()
        let handReopened = try await hand.reopen()
        let af = try #require(agentReopened.shownFrame)
        let hf = try #require(handReopened.shownFrame)
        #expect(agentReopened.manualEdits[af.url] == handReopened.manualEdits[hf.url])
        #expect(agentReopened.settings(for: af, stock: 0) == handReopened.settings(for: hf, stock: 0))

        let step = try #require(agent.state.changes.first)
        #expect(step.connectionID == agent.connection)
        #expect(step.revisions[agent.frame.url]?.before == reference.revision)
        #expect(step.revisions[agent.frame.url]?.after == after.revision)
        #expect(result.fields["step_id"] == .string(step.id.uuidString))
        #expect(agent.manager.undoActionName == "Agent: Exposure on 1 Frame")
        #expect(agent.manager.groupsByEvent)
        #expect(agent.manager.groupingLevel == 0)

        var developed = agentRecipe
        let receipt = Recipe.Develop(date: Date(timeIntervalSince1970: 42), software: "Fixture",
            output: OutputSettings(), file: agent.fixture.root.appendingPathComponent("fixture.jpg").path,
            width: 40, height: 20, render: agentRecipe.render, decode: nil, readback: nil,
            stockDigest: agentRecipe.stock.digest, renderVersion: nil)
        developed.develops = [receipt]
        _ = try await RecipeWriter.shared.mergeExport(recipe: developed, for: agent.frame, library: agent.model.recipeLibrary)

        let other = try #require(agent.model.roll?.frames.first { $0.url != agent.frame.url })
        agent.model.showRoll()
        agent.model.selection = other.id
        agent.model.beginManualGesture(for: other)
        let selected = agent.model.selected
        agent.manager.undo()
        #expect(agent.model.selected == selected)
        #expect(agent.model.workspacePage == .roll)
        #expect(agent.model.shownFrame == nil)
        #expect(agent.model.manualGestures[other.url] != nil)
        #expect(agent.model.manualEdits[agent.frame.url] == nil)
        await agent.model.manualSaveTasks[agent.frame.url]?.value

        let undone = try agent.journal()
        #expect(undone.manual == nil)
        #expect(undone.editRevision == agentRecipe.editRevision.map { $0 + 1 })
        #expect(undone.editLineage == agentRecipe.editLineage)
        #expect(undone.develops == [receipt])
        let reopenUndone = try await agent.reopen()
        #expect(reopenUndone.manualEdits[agent.frame.url] == nil)
        #expect(reopenUndone.manualRecipes[agent.frame.url]?.develops == [receipt])

        agent.manager.redo()
        #expect(agent.model.selected == selected)
        #expect(agent.model.shownFrame == nil)
        #expect(agent.model.manualGestures[other.url] != nil)
        #expect(agent.model.manualEdits[agent.frame.url] == agentRecipe.manual)
        await agent.model.manualSaveTasks[agent.frame.url]?.value
        agent.model.cancelManualGesture(for: other)
    }

    @Test func preservesOmittedValuesAndRefusesARepeatedRevision() async throws {
        let fixture = try await OpenFrameEditFixture.open()
        defer { fixture.remove() }
        let before = try fixture.reference()
        let unchanged = try await fixture.adjust(reference: before, light: ["exposure": .integer(0)])
        #expect(unchanged.fields["outcome"] == .string("unchanged"))
        #expect(unchanged.fields["step_id"] == nil)
        #expect(fixture.state.changes.isEmpty)
        #expect(!fixture.manager.canUndo)

        let first = try await fixture.adjust(reference: before,
            light: ["exposure": .number(0.5), "contrast": .integer(-31), "highlights": .integer(32),
                    "shadows": .integer(-33), "whites": .integer(34), "blacks": .integer(-35)],
            presence: ["texture": .integer(41), "clarity": .integer(-42), "dehaze": .integer(43),
                       "vibrance": .integer(-44), "saturation": .integer(45)])
        #expect(first.code == nil)
        let firstEdit = fixture.model.manualAdjustments(for: fixture.frame)
        #expect(firstEdit.exposureEV == 0.5)
        #expect(firstEdit.contrast == -31)
        #expect(firstEdit.highlights == 32)
        #expect(firstEdit.shadows == -33)
        #expect(firstEdit.whites == 34)
        #expect(firstEdit.blacks == -35)
        #expect(firstEdit.presence == (try Presence([.texture: 41, .clarity: -42, .dehaze: 43, .vibrance: -44, .saturation: 45])))
        let after = try AgentFrameReference(#require(first.fields["reference"]))
        await #expect(throws: AgentCode.editChanged) {
            try await fixture.adjust(reference: before, light: ["exposure": .number(0.5)])
        }
        #expect(fixture.state.changes.count == 1)
        let result = try await fixture.adjust(reference: after, light: ["exposure": .number(1.25)])
        #expect(result.code == nil)
        #expect(fixture.model.manualAdjustments(for: fixture.frame) == (try firstEdit.setting(.exposure, to: 1.25)))
    }

    @Test func undoKeepsTheSliderHeldOnTheSameFrame() async throws {
        let fixture = try await OpenFrameEditFixture.open()
        defer { fixture.remove() }
        try await fixture.adjust(light: ["exposure": .integer(1)])
        let model = fixture.model, frame = fixture.frame
        model.beginLightAdjusting(for: frame)
        model.moveLight(.light(.contrast), to: 25, for: frame)

        fixture.manager.undo()
        #expect(model.lightAdjusting == frame.url)
        #expect(model.manualGestures[frame.url] != nil)
        model.endLightAdjusting(for: frame)
        await model.manualSaveTasks[frame.url]?.value
        #expect(model.manualAdjustments(for: frame).exposureEV == 0)
        #expect(model.manualAdjustments(for: frame).contrast == 25)
        #expect(try fixture.journal().manual?.adjustments.contrast == 25)
    }

    @Test func undoKeepsDrawingAMaskUntilThePersonReleasesIt() async throws {
        let fixture = try await OpenFrameEditFixture.open()
        defer { fixture.remove() }
        try await fixture.adjust(light: ["exposure": .integer(1)])
        let model = fixture.model, frame = fixture.frame
        let full = MaskPoint(x: 0.2, y: 0.4), released = MaskPoint(x: 0.8, y: 0.4)
        let start = MaskShape.linear(.init(full: full, zero: MaskPoint(x: 0.6, y: 0.4)))
        let end = MaskShape.linear(.init(full: full, zero: released))
        let drawn = try #require(model.beginDrawnShape(start, tool: .linear, operation: nil, for: frame))

        fixture.manager.undo()
        #expect(model.manualAdjustments(for: frame).exposureEV == 0)
        #expect(model.mask(drawn.mask, for: frame) != nil)
        await model.manualSaveTasks[frame.url]?.value
        #expect(try fixture.journal().manual == nil)

        model.setComponentShape(end, of: drawn.mask, component: drawn.component ?? 0, for: frame)
        model.endManualGesture(for: frame, actionName: "Add Linear Gradient")
        await model.manualSaveTasks[frame.url]?.value
        let saved = try #require(try fixture.journal().manual)
        #expect(saved.adjustments.exposureEV == 0)
        #expect(saved.adjustments.masks.masks.first?.id == drawn.mask)
        guard case .linear(let gradient)? = saved.adjustments.masks.masks.first?.components.first?.shape else {
            Issue.record("The saved mask lost its linear gradient")
            return
        }
        #expect(gradient.full == full)
        #expect(gradient.zero == released)

        fixture.manager.undo()
        #expect(model.manualEdits[frame.url] == nil)
        await model.manualSaveTasks[frame.url]?.value
    }

    @Test func undoAndRedoLeaveAHeldCurveOutOfTheSavedStep() async throws {
        let fixture = try await OpenFrameEditFixture.open()
        defer { fixture.remove() }
        try await fixture.adjust(light: ["exposure": .integer(1)])
        let model = fixture.model, frame = fixture.frame
        model.beginManualGesture(for: frame)
        let curves = model.manualAdjustments(for: frame).curves
        let tone = try curves.tone.setting(.shadows, to: 25)
        model.setToneCurves(try curves.setting(.tone, to: tone), for: frame)

        fixture.manager.undo()
        #expect(model.manualAdjustments(for: frame).exposureEV == 0)
        #expect(model.manualAdjustments(for: frame).curves.tone.regions.shadows == 25)
        await model.manualSaveTasks[frame.url]?.value
        #expect(try fixture.journal().manual == nil)

        fixture.manager.redo()
        #expect(model.manualAdjustments(for: frame).exposureEV == 1)
        #expect(model.manualAdjustments(for: frame).curves.tone.regions.shadows == 25)
        await model.manualSaveTasks[frame.url]?.value
        #expect(try fixture.journal().manual?.adjustments.curves.tone.regions.shadows == 0)

        model.endManualGesture(for: frame, actionName: "Adjust Curves")
        await model.manualSaveTasks[frame.url]?.value
        #expect(try fixture.journal().manual?.adjustments.curves.tone.regions.shadows == 25)
    }

    @Test func redoKeepsTheAutoPinOfTheMaskBeingDrawn() async throws {
        let fixture = try await OpenFrameEditFixture.open()
        defer { fixture.remove() }
        let model = fixture.model, frame = fixture.frame
        try await fixture.adjust(light: ["exposure": .integer(1)])
        let oldPin = try #require(model.manualEdits[frame.url]?.baseline)
        var newAim = oldPin.aim
        newAim.level += 1
        model.printAims[frame.url] = newAim
        try await fixture.adjust(light: ["exposure": .integer(0)])
        #expect(model.manualEdits[frame.url] == nil)
        fixture.showAutomatic()

        let shape = MaskShape.linear(.init(full: MaskPoint(x: 0.2, y: 0.4), zero: MaskPoint(x: 0.6, y: 0.4)))
        let drawn = try #require(model.beginDrawnShape(shape, tool: .linear, operation: nil, for: frame))
        let drawnPin = try #require(model.manualEdits[frame.url]?.baseline)
        #expect(drawnPin.aim == newAim)

        fixture.manager.undo()
        #expect(model.manualAdjustments(for: frame).exposureEV == 1)
        #expect(model.manualEdits[frame.url]?.baseline == oldPin)
        fixture.manager.redo()
        #expect(model.manualAdjustments(for: frame).exposureEV == 0)
        #expect(model.manualEdits[frame.url]?.baseline == drawnPin)
        model.endManualGesture(for: frame, actionName: "Add Linear Gradient")
        await model.manualSaveTasks[frame.url]?.value
        let saved = try #require(try fixture.journal().manual)
        #expect(saved.baseline == drawnPin)
        #expect(saved.adjustments.masks.masks.first?.id == drawn.mask)
    }

    @Test func sharedPutBackLeavesAHeldLensValueOutOfTheRestoredEdit() async throws {
        let fixture = try await OpenFrameEditFixture.open()
        defer { fixture.remove() }
        let model = fixture.model, frame = fixture.frame
        let before = model.undoState(for: frame)
        try await fixture.adjust(light: ["exposure": .integer(1)])
        model.beginLightAdjusting(for: frame)
        model.moveLight(.lens(.vignette), to: 25, for: frame)

        _ = model.putBack(before, for: frame)
        #expect(model.printedEdit(for: frame)?.adjustments.exposureEV == 0)
        #expect(model.lensSettings(for: frame).value(for: .vignette) == 25)
        #expect(model.lightAdjusting == frame.url)
        model.saveManualFrame(frame)
        await model.manualSaveTasks[frame.url]?.value
        #expect(try fixture.journal().manual == nil)

        model.endLightAdjusting(for: frame)
        await model.manualSaveTasks[frame.url]?.value
        #expect(try fixture.journal().manual?.adjustments.lens.value(for: .vignette) == 25)
    }

    @Test(arguments: [true, false])
    func rawReadinessDistinguishesSettlingFromUnavailable(readable: Bool) async throws {
        let fixture = try await OpenFrameEditFixture.open()
        defer { fixture.remove() }
        let reference = try fixture.reference()
        let context = try fixture.context()
        let url = fixture.frame.url
        if readable {
            try FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
        } else {
            try FileManager.default.removeItem(at: url)
        }
        #expect(SourceDigests.shared.known(url) == nil)

        await #expect(throws: readable ? AgentCode.notReady : AgentCode.sourceUnavailable) {
            try await fixture.adjust(reference: reference, light: ["exposure": .integer(1)], context: context)
        }
        #expect(fixture.model.manualEdits[url] == nil)
        #expect(fixture.state.changes.isEmpty)
    }

    @Test(arguments: [false, true])
    func firstRestoreAdvancesTheReferenceOnlyWhenItRestoresAChange(savedEdit: Bool) async throws {
        let fixture = try await OpenFrameEditFixture.open()
        defer { fixture.remove() }
        let model = fixture.model, frame = fixture.frame
        let roll = try #require(model.roll)
        if savedEdit {
            try await fixture.adjust(light: ["exposure": .integer(1)])
        }
        if SourceDigests.shared.known(frame.url) == nil {
            try await Task.sleep(for: .milliseconds(2100))
            _ = try SourceDigests.shared.digest(of: frame.url)
        }
        try #require(SourceDigests.shared.known(frame.url) != nil)

        model.clearManualSession()
        model.restoreManualSession(roll)
        let before = try fixture.reference()
        try #require(before.revision != nil)
        #expect(model.agentEdits.changeCount(for: frame.url) == 0)
        await #expect(throws: AgentCode.notReady) {
            try await fixture.adjust(reference: before, light: ["exposure": .integer(2)])
        }
        await model.manualRestoreTask?.value
        fixture.showAutomatic()
        await model.prepareManualAdjustments(for: frame)

        #expect(model.manualAdjustments(for: frame).exposureEV == (savedEdit ? 1 : 0))
        #expect(model.agentEdits.changeCount(for: frame.url) == (savedEdit ? 1 : 0))
        #expect((try fixture.reference() == before) == !savedEdit)
        if savedEdit {
            await #expect(throws: AgentCode.editChanged) {
                try await fixture.adjust(reference: before, light: ["exposure": .integer(2)])
            }
        } else {
            let reply = try await fixture.adjust(reference: before, light: ["exposure": .integer(2)])
            #expect(reply.fields["outcome"] == .string("applied"))
        }
    }

    @Test func removingAFrameEndsTheOldOpeningAndItsTypedParts() async throws {
        final class Part {}
        let fixture = try await OpenFrameEditFixture.open()
        defer { fixture.remove() }
        let model = fixture.model
        let removed = try #require(model.roll?.frames.first { $0.url != fixture.frame.url })
        let before = try fixture.reference()
        let part = model.agentEdits.part(Part.self, make: Part.init)
        #expect(part === model.agentEdits.part(Part.self, make: Part.init))

        model.dropFrames([removed.url])
        let replacement = model.agentEdits.part(Part.self, make: Part.init)
        #expect(replacement !== part)
        let after = try fixture.reference()
        #expect(after.openingID != before.openingID)
        #expect(replacement === model.agentEdits.part(Part.self, make: Part.init))
        await #expect(throws: AgentCode.rollChanged) {
            try await fixture.adjust(reference: before, light: ["exposure": .integer(1)])
        }
    }

    @Test func revisionsAdvanceForTheInspectorPasteResetAndRestore() async throws {
        let fixture = try await OpenFrameEditFixture.open()
        defer { fixture.remove() }
        let model = fixture.model, frame = fixture.frame
        let before = try fixture.reference()
        let other = try #require(model.roll?.frames.first { $0.url != frame.url })
        let otherBefore = fixture.state.references.reference(for: other, in: model)
        model.beginLightAdjusting(for: frame)
        model.moveLight(.light(.exposure), to: 1, for: frame)
        #expect(try fixture.reference() == before)
        model.endLightAdjusting(for: frame)
        let hand = try fixture.reference()
        #expect(hand.revision != before.revision)
        await model.manualSaveTasks[frame.url]?.value
        #expect(try fixture.reference() == hand)
        #expect(fixture.state.references.reference(for: other, in: model) == otherBefore)

        model.copyAdjustments(from: frame)
        model.pasteAdjustments(to: other, parts: .light)
        let pasted = await model.pasteTask?.value
        #expect(pasted?.pasted == [other.url])
        let afterPaste = fixture.state.references.reference(for: other, in: model)
        #expect(afterPaste?.revision != otherBefore?.revision)
        #expect(try fixture.reference() == hand)
        await model.manualSaveTasks[other.url]?.value

        let reopened = try await fixture.reopen()
        let restored = try #require(reopened.shownFrame)
        #expect(reopened.agentEdits.changeCount(for: restored.url) > 0)
        #expect(reopened.manualEdits[restored.url]?.adjustments.exposureEV == 1)

        model.resetManualAdjustments(for: frame)
        let reset = try fixture.reference()
        #expect(reset.revision != hand.revision)
        #expect(reset.revision != before.revision)
        #expect(model.manualEdits[frame.url] == nil)
        await model.manualSaveTasks[frame.url]?.value
    }

    @Test func anUntouchedFrameGetsANewRevisionWhenTheRollLookReturns() async throws {
        let fixture = try await OpenFrameEditFixture.open()
        defer { fixture.remove() }
        let before = try fixture.reference()
        let first = fixture.model.controls
        fixture.model.controls.labBalance = first.labBalance == .warm ? .cool : .warm
        let changed = try fixture.reference()
        #expect(changed.revision != before.revision)
        fixture.model.controls = first
        let restored = try fixture.reference()
        #expect(restored.revision != changed.revision)
        #expect(restored.revision != before.revision)
        #expect(try fixture.reference() == restored)
    }

    @Test func rangeErrorNamesTheControlAndBothLimits() async throws {
        let fixture = try await OpenFrameEditFixture.open()
        defer { fixture.remove() }
        let raw = try await fixture.adjust(light: ["contrast": .integer(250)])
        let tool = try #require(AgentCatalogue.all.first { $0.name == "adjust_frames" })
        let result = AgentResultBuilder.build(raw, for: tool, stage: .one)
        #expect(result.code == .outOfRange)
        #expect(result.fields["field"] == .string("arguments.light.contrast"))
        #expect(result.fields["minimum"] == .integer(-100))
        #expect(result.fields["maximum"] == .integer(100))
        #expect(fixture.model.manualEdits[fixture.frame.url] == nil)
        #expect(!fixture.manager.canUndo)
    }

    @Test func dispatchReturnsTheChangedReferenceAndEchoesAStaleRequest() async throws {
        let fixture = try await OpenFrameEditFixture.open()
        defer { fixture.remove() }
        let container = try agentTestContainer()
        defer { try? FileManager.default.removeItem(at: container) }
        let service = AgentService(container: container)
        service.start(for: fixture.model)
        try service.setEnabled(true)
        let connection = service.state.connect(hostName: "Fixture")
        let status = AgentCall(tool: "status")
        #expect(await service.dispatch(status, from: connection)?.code == .waitingForPerson)
        let opening = try #require(service.state.openingID)
        #expect(service.allow(connection, opening: opening, changeEdits: true, seePreviews: false))
        let initial = try #require(await service.dispatch(status, from: connection))
        let reference = try #require(agentTestObject(initial.fields["open_frame"])["reference"])
        let call = AgentCall(tool: "adjust_frames", arguments: [
            "reference": reference, "light": .object(["exposure": .number(0.75)]),
        ])
        let result = try #require(await service.dispatch(call, from: connection))
        #expect(result.fields["outcome"] == .string("applied"))
        #expect(result.fields["reference"] != reference)
        let repeated = try #require(await service.dispatch(call, from: connection))
        #expect(repeated.code == .editChanged)
        #expect(repeated.fields["reference"] == reference)
        await service.stop()
    }

    @Test func aLockedSidecarAndAFailedJournalHaveDifferentOutcomes() async throws {
        let fixture = try await OpenFrameEditFixture.open()
        defer { fixture.remove() }
        let faults = MaskWriteFaults.shared
        faults.inject(.sidecarBesideRaw, library: fixture.model.recipeLibrary)
        defer { faults.clear(library: fixture.model.recipeLibrary) }
        let saved = try await fixture.adjust(light: ["exposure": .integer(1)])
        #expect(saved.fields["save"] == .string("saved"))
        #expect(saved.fields["published"] == .bool(false))
        #expect(try fixture.journal().manual?.adjustments.exposureEV == 1)
        #expect(!FileManager.default.fileExists(atPath: RecipeStore.besideRaw(fixture.frame.url).path))

        let path = try fixture.journalURL()
        try FileManager.default.removeItem(at: path)
        try FileManager.default.createDirectory(at: path, withIntermediateDirectories: false)
        let failed = try await fixture.adjust(light: ["exposure": .integer(2)])
        #expect(failed.fields["outcome"] == .string("applied"))
        #expect(failed.fields["save"] == .string("save_failed"))
        #expect(failed.fields["published"] == .bool(false))
        #expect(fixture.model.manualAdjustments(for: fixture.frame).exposureEV == 2)
        await RecipeWriter.shared.discardPending(for: [fixture.frame], library: fixture.model.recipeLibrary)
    }

    @Test func nativeEditsWithGroupsByEventCloseTheirUndoGroupForAgentWrites() async throws {
        let fixture = try await OpenFrameEditFixture.open()
        defer { fixture.remove() }
        #expect(fixture.manager.groupsByEvent && fixture.manager.groupingLevel == 0)

        let manual = try ManualAdjustments(exposureEV: 0.25)
        #expect(fixture.model.setManualAdjustments(manual, for: fixture.frame))
        #expect(fixture.manager.groupsByEvent && fixture.manager.groupingLevel == 0)

        fixture.model.resetManualAdjustments(for: fixture.frame)
        #expect(fixture.manager.groupsByEvent && fixture.manager.groupingLevel == 0)

        fixture.model.toggleFlag(fixture.frame)
        #expect(fixture.manager.groupsByEvent && fixture.manager.groupingLevel == 0)

        let result = try await fixture.adjust(light: ["exposure": .number(0.5)],
                                              context: try fixture.context(deadline: .milliseconds(500)))
        #expect(result.fields["outcome"] == .string("applied"))
        #expect(fixture.model.manualAdjustments(for: fixture.frame).exposureEV == 0.5)
        #expect(fixture.manager.groupsByEvent && fixture.manager.groupingLevel == 0)
    }

    @Test func adjustFramesPreparesAnAlreadyEditedOpenFrameWithoutOpeningInspector() async throws {
        let fixture = try await OpenFrameEditFixture.open()
        defer { fixture.remove() }
        let first = try await fixture.adjust(light: ["exposure": .number(0.5)])
        #expect(first.fields["outcome"] == .string("applied"))
        let afterFirst = try AgentFrameReference(#require(first.fields["reference"]))

        // Simulate reopening a roll with a saved edit while the Adjust inspector stays closed:
        // FrameView's print triggers background preparation so `canAdjust` becomes true.
        fixture.model.manualReadySources[fixture.frame.url] = nil
        #expect(!fixture.model.canAdjust(fixture.frame))
        fixture.showAutomatic()
        let readyDeadline = ContinuousClock.now + .seconds(2)
        while !fixture.model.canAdjust(fixture.frame), ContinuousClock.now < readyDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(fixture.model.canAdjust(fixture.frame))

        // Even if `adjust_frames` arrives before background preparation finishes, `waitForOpenFrame`
        // kicks off preparation instead of spinning until `timed_out`.
        if SourceDigests.shared.known(fixture.frame.url) == nil {
            try await Task.sleep(for: .milliseconds(2100))
            _ = try SourceDigests.shared.digest(of: fixture.frame.url)
        }
        fixture.model.manualReadySources[fixture.frame.url] = nil
        #expect(!fixture.model.canAdjust(fixture.frame))

        let second = try await fixture.adjust(reference: afterFirst, light: ["exposure": .number(0.75)],
                                              context: try fixture.context(deadline: .seconds(2)))
        #expect(second.fields["outcome"] == .string("applied"))
        #expect(fixture.model.manualAdjustments(for: fixture.frame).exposureEV == 0.75)
        #expect(fixture.model.canAdjust(fixture.frame))
    }
}

@MainActor
final class OpenFrameEditFixture {
    let fixture: AgentFixtureRoll
    let model: RollModel
    let frame: Frame
    let state = AgentState()
    let connection = UUID()
    let manager = UndoManager()

    private init(fixture: AgentFixtureRoll, model: RollModel, frame: Frame) {
        self.fixture = fixture
        self.model = model
        self.frame = frame
        model.manualUndoManager = manager
    }

    static func open(visible: Bool = true, prepareInspector: Bool = true) async throws -> OpenFrameEditFixture {
        let fixture = try AgentFixtureRoll.make()
        do {
            let model = try await openModel(fixture)
            let frame = try #require(model.shownFrame)
            if prepareInspector { await model.prepareManualAdjustments(for: frame) }
            let opened = OpenFrameEditFixture(fixture: fixture, model: model, frame: frame)
            if visible {
                opened.showAutomatic()
                let deadline = ContinuousClock.now + .seconds(3)
                while !model.canAdjust(frame), ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(10))
                }
                try #require(model.canAdjust(frame))
            }
            return opened
        } catch {
            try? fixture.remove()
            throw error
        }
    }

    private static func openModel(_ fixture: AgentFixtureRoll) async throws -> RollModel {
        let model = agentFixtureModel(fixture)
        model.measureFrame = { frame in
            guard let source = SourceStamp.of(frame.url) else { return .stopped }
            let analysis = ExposureAnalysis(meanStops: -1, validWeight: 1, grayEstimate: [0, 0, 0])
            return .measured(FrameMeasurement(analysis: analysis, source: source), nil)
        }
        await model.open(fixture.roll)
        await model.manualRestoreTask?.value
        _ = try #require(await model.settledDecision())
        model.showFrame()
        return model
    }

    func reopen() async throws -> RollModel { try await Self.openModel(fixture) }

    func showAutomatic() {
        let stock = model.stockIndex(for: frame)
        model.recordVisibleAutomatic(for: frame, stock: stock, aim: model.printAim(for: frame),
                                     settings: model.settings(for: frame, stock: stock))
    }

    func reference() throws -> AgentFrameReference {
        try #require(state.references.reference(for: frame, in: model))
    }

    func context(deadline: Duration = .seconds(3),
                 checkAccess: @escaping (AgentAccess) throws(AgentCode) -> Void = { _ in }) throws -> AgentToolContext {
        AgentToolContext(model: model, state: state, connectionID: connection, openingID: try reference().openingID,
                         stage: .one, deadline: ContinuousClock.now + deadline, checkAccess: checkAccess,
                         reportProgress: { _, _ in })
    }

    @discardableResult
    func adjust(reference: AgentFrameReference? = nil, light: AgentObject? = nil, presence: AgentObject? = nil,
                context: AgentToolContext? = nil) async throws -> AgentToolResult {
        var arguments: AgentObject = ["reference": try (reference ?? self.reference()).value]
        arguments["light"] = light.map(AgentValue.object)
        arguments["presence"] = presence.map(AgentValue.object)
        let result = try await AgentToolHandler.adjustFrames.run(AgentCall(tool: "adjust_frames", arguments: arguments),
                                                                 context ?? self.context())
        if let code = result.code, code != .outOfRange { throw code }
        return result
    }

    func journalURL() throws -> URL {
        let recipe = try #require(model.manualRecipes[frame.url])
        return try RecipeWriter.journalURL(sha256: #require(recipe.raw.sha256), lineage: #require(recipe.editLineage),
                                           library: model.recipeLibrary)
    }

    func journal() throws -> Recipe { try Recipe.decodeStrict(Data(contentsOf: journalURL())) }
    func sidecar() throws -> Recipe { try Recipe.decodeStrict(Data(contentsOf: RecipeStore.besideRaw(frame.url))) }

    func remove() {
        model.analysisTask?.cancel()
        model.clearManualSession()
        try? fixture.remove()
    }
}

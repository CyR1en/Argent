@testable import ArgentCore
import ArgentRoll
import AppKit
import Foundation
import Testing
@testable import ArgentApp

@MainActor @Suite(.serialized) struct RemoveRollTests {
    struct Opened {
        let model: RollModel
        let measurements: MeasurementGate
        let frames: [Frame]
        let steps: FakeRemovalSteps
    }

    private func open(_ fixture: AutoDecisionStateTests.Fixture, gate: RunGate? = nil) async throws -> Opened {
        let model = fixture.model(), measurements = MeasurementGate()
        try await AutoDecisionStateTests.open(fixture, in: model, through: measurements)
        let frames = try #require(model.roll?.frames)
        measurements.openAll(frames)
        _ = try #require(await model.settledDecision())
        model.askAboutUnsavableAdjustments = { _ in .proceed }
        model.manualUndoManager = UndoManager()
        model.manualUndoManager?.groupsByEvent = false
        let steps = FakeRemovalSteps(gate: gate, library: fixture.library)
        model.removalRuns.steps = steps
        model.removalRuns.showsTab = true
        return Opened(model: model, measurements: measurements, frames: frames, steps: steps)
    }

    private func show(_ model: RollModel, _ frame: Frame) async {
        await model.prepareManualAdjustments(for: frame)
        let stock = model.stockIndex
        model.recordVisibleAutomatic(for: frame, stock: stock, aim: model.printAim(for: frame), settings: model.settings(for: frame, stock: stock))
    }

    private func step(_ model: RollModel, _ change: () -> Void) {
        model.manualUndoManager?.beginUndoGrouping()
        change()
        model.manualUndoManager?.endUndoGrouping()
    }

    @Test func aRemovalIsAFramesFirstEditPinnedOnAutoAndSavedWithIt() async throws {
        try await AutoDecisionStateTests.withRoll { fixture in
            let opened = try await open(fixture), model = opened.model, frame = opened.frames[0]
            defer { AutoDecisionStateTests.close(model, opened.measurements) }
            #expect(model.films != nil, "the previews were made with the library's patches")
            await show(model, frame)
            try #require(model.canAdjust(frame) && !model.hasManualAdjustments(frame))

            model.removeObject(on: frame)
            await model.removalsSettled()
            let edit = try #require(model.manualEdits[frame.url])
            let made = edit.adjustments.removals
            #expect(made.count == 1 && edit.baseline.origin == .auto && edit.baseline.aim == model.printAim(for: frame))
            #expect(edit.adjustments.withoutRemovals.isIdentity && model.manualUndoManager?.undoActionName == "Remove Object")
            #expect(model.lensSettings(for: frame).removals == made, "the previews are given the removal with the lens settings")

            try await model.flushManualSaves()
            #expect(model.manualRecipes[frame.url]?.manual?.adjustments.removals == made)

            model.manualUndoManager?.undo()
            #expect(model.manualEdits[frame.url] == nil && model.removalRows(for: frame).isEmpty)
            model.manualUndoManager?.redo()
            #expect(model.manualEdits[frame.url] == edit && opened.steps.runs.count == 1)

            model.deleteRemoval(made[0].id, on: frame)
            #expect(model.manualEdits[frame.url] == nil && model.manualUndoManager?.undoActionName == "Delete Removal")
            try await model.flushManualSaves()
        }
    }

    @Test func aPasteOfEverythingKeepsTheFramesOwnRemovalsAndBringsNone() async throws {
        try await AutoDecisionStateTests.withRoll { fixture in
            let opened = try await open(fixture), model = opened.model
            defer { AutoDecisionStateTests.close(model, opened.measurements) }
            let removed = opened.frames[0], source = opened.frames[1], plain = opened.frames[2]
            for frame in [removed, source, plain] { await show(model, frame) }
            step(model) { model.setManualAdjustments(try! ManualAdjustments(exposureEV: 0.4), for: removed) }
            model.removeObject(on: removed)
            await model.removalsSettled()
            let made = model.manualAdjustments(for: removed).removals
            try #require(made.count == 1)
            let values = try ManualAdjustments(exposureEV: -0.7, contrast: 15).settingLens(try LensSettings.default.setting(.vignette, to: 30))
            step(model) { model.setManualAdjustments(values, for: source) }

            model.copyAdjustments(from: source)
            model.pasteAdjustments(to: removed)
            var report = try #require(await model.pasteTask?.value)
            #expect(report.pasted == [removed.url])
            let pasted = model.manualAdjustments(for: removed)
            #expect(pasted.removals == made && pasted.withoutRemovals == values)
            #expect(model.manualAdjustments(for: source).removals.isEmpty)
            #expect(model.manualUndoManager?.undoActionName == "Paste Adjustments")
            model.manualUndoManager?.undo()
            #expect(model.manualAdjustments(for: removed).removals == made && model.manualAdjustments(for: removed).exposureEV == 0.4)
            model.manualUndoManager?.redo()

            model.copyAdjustments(from: removed)
            #expect(model.adjustmentsClipboard?.adjustments.removals.isEmpty == true)
            model.pasteAdjustments(to: plain)
            report = try #require(await model.pasteTask?.value)
            #expect(report.pasted == [plain.url])
            #expect(model.manualAdjustments(for: plain) == values && model.removalRows(for: plain).isEmpty)

            step(model) { model.resetLight(for: removed) }
            step(model) { model.resetLens(for: removed) }
            let untouched = opened.frames[3]
            await show(model, untouched)
            let nothing = AdjustmentsClipboard(source: untouched.url, sourceName: untouched.name, origin: .auto, adjustments: .identity,
                                               maskNotes: .none, frameControls: FrameControls())
            report = try #require(await model.paste(nothing, parts: .all, to: [removed], batch: false)?.value)
            #expect(report.pasted == [removed.url] && model.manualAdjustments(for: removed).removals == made)
            #expect(opened.steps.runs.count == 1, "no paste runs the model")
            model.dismissClipboardNotice()
            try await model.flushManualSaves()
        }
    }

    @Test func aDevelopStartedDuringARunTellsTheQueueBeforeAndAfter() async throws {
        try await AutoDecisionStateTests.withRoll { fixture in
            let gate = RunGate()
            let opened = try await open(fixture, gate: gate), model = opened.model, frame = opened.frames[0], steps = opened.steps
            defer { AutoDecisionStateTests.close(model, opened.measurements) }
            await show(model, frame)
            model.removeObject(on: frame)
            await gate.arrived(1)

            var atTheJobs: [FakeRemovalSteps.Event] = []
            model.observeDevelopJobs = { _ in
                atTheJobs = steps.events.filter { $0 != .noteUse }
                model.stopDevelop()
            }
            model.startDevelop(to: fixture.folder.appendingPathComponent("Export"))
            await model.developTask?.value
            #expect(atTheJobs == [.developWillStart], "the model is sent away before the develop makes its frames")
            #expect(steps.events.filter { $0 != .noteUse } == [.developWillStart, .developDidEnd])
            #expect(model.lastDevelop?.wasStopped == true)

            let rows = model.removalRows(for: frame)
            #expect(gate.holding == 1 && rows.count == 1 && rows[0].isPending && !model.hasManualAdjustments(frame))
            gate.release()
            await model.removalsSettled()
            #expect(model.manualAdjustments(for: frame).removals.count == 1)
            try await model.flushManualSaves()
        }
    }

    @Test func aDevelopOfASessionThatRemovedNothingMakesNoModel() async throws {
        try await AutoDecisionStateTests.withRoll { fixture in
            let model = fixture.model(), measurements = MeasurementGate()
            try await AutoDecisionStateTests.open(fixture, in: model, through: measurements)
            defer { AutoDecisionStateTests.close(model, measurements) }
            measurements.openAll(try #require(model.roll?.frames))
            _ = try #require(await model.settledDecision())
            var made = 0
            model.removalRuns.makeSteps = {
                made += 1
                return nil
            }
            model.observeDevelopJobs = { _ in model.stopDevelop() }
            model.startDevelop(to: fixture.folder.appendingPathComponent("Export"))
            await model.developTask?.value
            #expect(made == 0 && model.removalRuns.steps == nil && model.lastDevelop?.wasStopped == true)
        }
    }
}

import ArgentCore
import ArgentRoll
import Foundation
import Testing
@testable import ArgentApp

@MainActor @Suite(.serialized) struct BaselineUpdateRaceTests {
    enum LaterAction: CaseIterable { case reset, edit, undo, redo }

    @Test(arguments: LaterAction.allCases)
    func aLaterActionKeepsItsEdit(_ action: LaterAction) async throws {
        try await withUnsettledEdit { model, frames, frame, gate, undo in
            let newer = try model.manualAdjustments(for: frame).setting(.light(.exposure), to: 1.5)
            if action == .undo || action == .redo { step(undo) { model.setManualAdjustments(newer, for: frame) } }
            if action == .redo { undo.undo() }
            let startingEdit = try #require(model.manualEdits[frame.url])
            let asked = gate.asked
            model.updateAutomaticBaseline(for: frame)
            let replacement = try #require(model.baselineReplacementTasks[frame.url])
            try await waitUntil { gate.asked > asked }
            #expect(!model.isBalanced)

            switch action {
            case .reset: step(undo) { model.resetManualAdjustments(for: frame) }
            case .edit: step(undo) { model.setManualAdjustments(newer, for: frame) }
            case .undo: undo.undo()
            case .redo: undo.redo()
            }
            let expected = model.manualEdits[frame.url], canRedo = undo.canRedo
            try #require(expected != startingEdit)

            // The app groups by event. Opening an empty group here would clear Redo on its own.
            undo.groupsByEvent = true
            gate.openAll(frames)
            await replacement.value

            #expect(model.manualEdits[frame.url] == expected)
            #expect(undo.canRedo == canRedo)
            try await model.flushManualSaves()
            let saved = try #require(try await RecipeWriter.shared.load(for: frame, library: model.recipeLibrary))
            #expect(saved.manual == expected)
        }
    }

    @Test(arguments: [false, true])
    func aHeldLightDragKeepsItsValuesAndTheUpdatedPresenceVersion(continues: Bool) async throws {
        try await withUnsettledEdit { model, frames, frame, gate, undo in
            let asked = gate.asked
            model.updateAutomaticBaseline(for: frame)
            let replacement = try #require(model.baselineReplacementTasks[frame.url])
            try await waitUntil { gate.asked > asked }
            #expect(!model.isBalanced)
            model.beginLightAdjusting(for: frame)
            model.moveLight(.light(.contrast), to: 25, for: frame)
            try #require(model.printedEdit(for: frame)?.adjustments.contrast == 25)

            undo.beginUndoGrouping()
            gate.openAll(frames)
            await replacement.value
            undo.endUndoGrouping()

            #expect(model.manualEdits[frame.url]?.curveVersion == ManualRenderSettings.currentVersion)
            #expect(model.printedEdit(for: frame)?.adjustments.presence.version == Presence.currentVersion)
            #expect(model.printedEdit(for: frame)?.adjustments.contrast == 25)
            if continues { model.moveLight(.light(.contrast), to: 30, for: frame) }
            step(undo) { model.endLightAdjusting(for: frame) }
            let edit = try #require(model.manualEdits[frame.url])
            #expect(edit.adjustments.contrast == (continues ? 30 : 25) && edit.adjustments.presence.vibrance == 35)
            #expect(edit.adjustments.presence.version == Presence.currentVersion)
            try await model.flushManualSaves()
            let saved = try #require(try await RecipeWriter.shared.load(for: frame, library: model.recipeLibrary))
            #expect(saved.manual?.adjustments.presence.version == Presence.currentVersion)
            #expect(saved.manual == edit)
        }
    }

    /// Leaves the other frames' measurements waiting while a readable older edit is already adjustable.
    private func withUnsettledEdit(
        _ body: (RollModel, [Frame], Frame, MeasurementGate, UndoManager) async throws -> Void
    ) async throws {
        try await AutoDecisionStateTests.withRoll { fixture in
            let model = fixture.model(), gate = MeasurementGate()
            try await AutoDecisionStateTests.open(fixture, in: model, through: gate)
            defer { AutoDecisionStateTests.close(model, gate) }
            let frames = try #require(model.roll?.frames), frame = frames[0]
            try await gate.waitUntilWaiting(for: frames.count)
            gate.release(frame.url)
            await model.analyze(frame)
            let verified = try SourceDigests.shared.digest(of: frame.url)
            model.manualReadySources[frame.url] = verified
            let stock = try #require(model.stock(for: frame)), grain = model.grain(for: frame)
            let baseline = AutomaticBaseline(sourceSHA256: verified.sha256, stockID: stock.id,
                stockDigest: model.stockDigests[model.stockIndex(for: frame)], controls: model.controls(for: frame),
                aim: model.printAim(for: frame), analysisVersion: ExposureAnalysis.currentVersion,
                baseRender: Recipe.Render(settings: model.settings(for: frame, stock: model.stockIndex(for: frame)), grain: grain))
            let presence = try Presence([.vibrance: 35], version: "2026-11-11-1")
            let adjustments = try ManualAdjustments(exposureEV: 1, highlights: -50, presence: presence)
            model.manualEdits[frame.url] = ManualEdit(adjustments: adjustments, baseline: baseline,
                curveVersion: ManualRenderSettings.exposedBaseVersion)
            try #require(model.canAdjust(frame) && model.maskCompilerGate(for: frame) == .needsUpdate)
            let undo = UndoManager()
            undo.groupsByEvent = false
            model.manualUndoManager = undo
            try await body(model, frames, frame, gate, undo)
        }
    }

    private func step(_ undo: UndoManager, _ action: () -> Void) {
        undo.beginUndoGrouping()
        action()
        undo.endUndoGrouping()
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        try #require(condition())
    }
}

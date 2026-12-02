import ArgentCore
import ArgentRoll
import Foundation
import Testing
@testable import ArgentApp

@MainActor @Suite(.serialized) struct LookUndoTests {
    @Test func theRollControlsUndoInOrderAndRedo() async throws {
        try await AutoDecisionStateTests.withRoll { fixture in
            let model = fixture.model(), gate = MeasurementGate()
            try await AutoDecisionStateTests.open(fixture, in: model, through: gate)
            defer { AutoDecisionStateTests.close(model, gate) }
            let undo = UndoManager()
            model.manualUndoManager = undo

            model.controls.ratedAt = .oneStopUnder
            model.controls.labBalance = .warm
            model.controls.monochromeFilter = .yellow
            model.controls.paperGrade = .hard
            model.controls.paperGrade = .hard

            #expect(undo.groupingLevel == 0 && undo.undoCount == 4 && undo.groupsByEvent)
            #expect(undo.undoActionName == "Paper grade")
            undo.undo()
            #expect(model.controls.paperGrade == nil && model.controls.monochromeFilter == .yellow)
            #expect(undo.redoActionName == "Paper grade" && undo.undoActionName == "Lens filter")
            undo.undo()
            #expect(model.controls.monochromeFilter == nil && model.controls.labBalance == .warm)
            #expect(undo.undoActionName == "Lab balance")
            undo.undo()
            #expect(model.controls.labBalance == .auto && model.controls.ratedAt == .oneStopUnder)
            #expect(undo.undoActionName == "Rated at")
            undo.undo()
            #expect(model.controls == RollControls() && !undo.canUndo)
            for _ in 0..<4 { undo.redo() }
            #expect(model.controls == RollControls(ratedAt: .oneStopUnder, labBalance: .warm,
                                                   monochromeFilter: .yellow, paperGrade: .hard))
        }
    }

    @Test func selectingStockAndAnExplicitRollWriteUseTheirOwnTargets() async throws {
        try await AutoDecisionStateTests.withRoll { fixture in
            try AutoDecisionStateTests.writeToyStock("alternate", in: fixture.stocks)
            let model = fixture.model(), gate = MeasurementGate()
            try await AutoDecisionStateTests.open(fixture, in: model, through: gate)
            defer { AutoDecisionStateTests.close(model, gate) }
            let frame = try #require(model.selectedFrame)
            let start = try #require(model.currentStock?.id)
            let index = try #require(model.installedStocks.indices.first { $0 != model.stockIndex })
            let alternate = model.installedStocks[index].id
            let undo = UndoManager()
            model.manualUndoManager = undo
            model.openFrame()

            model.selectStock(index)
            #expect(model.frameControls(frame).stock == alternate && model.currentStock?.id == start)
            #expect(undo.undoActionName == "Stock")
            let controls = RollControls(ratedAt: .oneStopOver, labBalance: .cool)
            let result = try model.setRollLook(for: fixture.roll, stockID: alternate, controls: controls)
            #expect(result == .saved)
            #expect(model.frameControls(frame).stock == alternate && model.currentStock?.id == alternate)
            #expect(model.controls == controls && undo.undoCount == 2)
            undo.undo()
            #expect(model.shownFrame == frame && model.frameControls(frame).stock == alternate)
            #expect(model.currentStock?.id == start && model.controls == RollControls())
            undo.undo()
            #expect(!model.hasOwnStock(frame) && model.stock(for: frame)?.id == start)
            undo.redo()
            undo.redo()
            #expect(model.frameControls(frame).stock == alternate && model.currentStock?.id == alternate)
            #expect(model.controls == controls && !undo.canRedo)

            model.showRoll()
            model.selectStock(index)
            #expect(undo.undoCount == 2)
            try await model.flushManualSaves()
        }
    }

    @Test func restoringAFrameLookPreservesItsExplicitValues() async throws {
        try await AutoDecisionStateTests.withRoll { fixture in
            let model = fixture.model(), gate = MeasurementGate()
            try await AutoDecisionStateTests.open(fixture, in: model, through: gate)
            defer { AutoDecisionStateTests.close(model, gate) }
            let frame = try #require(model.selectedFrame)
            let own = FrameControls(ratedAt: model.controls.ratedAt, labBalance: .warm, grain: .off,
                                    halation: model.output.halation, monochromeFilter: .orange, paperGrade: .hard)
            model.setRestoredFrameControls(own, url: frame.url)
            let undo = UndoManager()
            model.manualUndoManager = undo

            model.setRatedAt(.oneStopOver, for: frame)
            undo.undo()
            #expect(model.frameControls(frame) == own)
            model.setRatedAt(model.controls.ratedAt, for: frame)
            #expect(model.frameControls(frame).ratedAt == nil)
            undo.undo()
            #expect(model.frameControls(frame) == own)
            model.setLabBalance(.cool, for: frame)
            model.setFrameLook(.red, for: frame, at: \.monochromeFilter, actionName: "Lens filter")
            model.setFrameLook(.soft, for: frame, at: \.paperGrade, actionName: "Paper grade")
            model.clearOverrides(for: frame)
            #expect(model.frameControls(frame).isEmpty && undo.undoCount == 4)
            undo.undo()
            #expect(model.frameControls(frame).grain == .off)
            undo.undo()
            undo.undo()
            undo.undo()
            #expect(model.frameControls(frame) == own && !undo.canUndo)
            try await model.flushManualSaves()
        }
    }

    @Test func oneHalationDragIsOneStepOnTheRollAndOnAFrame() async throws {
        let stored = UserDefaults.standard.data(forKey: "outputSettings")
        defer { UserDefaults.standard.set(stored, forKey: "outputSettings") }
        try await AutoDecisionStateTests.withRoll { fixture in
            let model = fixture.model(), gate = MeasurementGate()
            try await AutoDecisionStateTests.open(fixture, in: model, through: gate)
            defer { AutoDecisionStateTests.close(model, gate) }
            let frame = try #require(model.selectedFrame)
            let undo = UndoManager()
            model.manualUndoManager = undo
            model.output.halation = 100

            model.beginHalationAdjusting(for: nil)
            model.moveHalation(120, for: nil)
            model.moveHalation(140, for: nil)
            #expect(model.output.halation == 100 && !undo.canUndo)
            model.endHalationAdjusting()
            #expect(model.output.halation == 140 && undo.undoCount == 1 && undo.undoActionName == "Halation")

            model.beginHalationAdjusting(for: frame)
            model.moveHalation(130, for: frame)
            model.moveHalation(150, for: frame)
            #expect(model.halation(for: frame) == 140 && undo.undoCount == 1)
            model.endHalationAdjusting()
            #expect(model.frameControls(frame).halation == 150 && undo.undoCount == 2)
            undo.undo()
            #expect(model.frameControls(frame).halation == nil && model.output.halation == 140)
            undo.undo()
            #expect(model.output.halation == 100 && !undo.canUndo)
            undo.redo()
            undo.redo()
            #expect(model.output.halation == 140 && model.frameControls(frame).halation == 150)

            model.beginHalationAdjusting(for: frame)
            model.moveHalation(150, for: frame)
            model.endHalationAdjusting()
            #expect(undo.undoCount == 2)
            try await model.flushManualSaves()
        }
    }

    @Test func undoRestoresAStockIDThatWasRemoved() async throws {
        try await AutoDecisionStateTests.withRoll { fixture in
            try AutoDecisionStateTests.writeToyStock("vanished", in: fixture.stocks)
            let model = fixture.model(), gate = MeasurementGate()
            try await AutoDecisionStateTests.open(fixture, in: model, through: gate)
            defer { AutoDecisionStateTests.close(model, gate) }
            let frame = try #require(model.selectedFrame)
            let undo = UndoManager()
            model.manualUndoManager = undo
            try #require(model.setFrameLook(for: frame, stockID: "vanished"))
            try await model.flushManualSaves()
            try FileManager.default.removeItem(at: fixture.stocks.appendingPathComponent("vanished"))
            model.reloadUserStocks()

            #expect(model.unavailableStockReason(for: frame)?.contains("Vanished") == true)
            model.setFrameLook(for: frame, stockID: nil)
            #expect(model.unavailableStockReason(for: frame) == nil)
            undo.undo()
            #expect(model.frameControls(frame).stock == "vanished")
            #expect(model.unavailableStockReason(for: frame) != nil && model.stock(for: frame)?.id == "toy")
            undo.redo()
            #expect(model.frameControls(frame).stock == nil)
            #expect(!model.setFrameLook(for: frame, stockID: "vanished") && undo.undoCount == 2)
            do {
                try model.setRollLook(for: fixture.roll, stockID: "vanished")
                Issue.record("Expected a missing stock error")
            } catch RollLookError.stockMissing(let id) {
                #expect(id == "vanished")
            }
            #expect(model.currentStock?.id == "toy" && undo.undoCount == 2)
            try await model.flushManualSaves()
        }
    }

    @Test func aRollWithoutRecipesReopensWithItsLastLook() async throws {
        try await AutoDecisionStateTests.withRoll { fixture in
            try AutoDecisionStateTests.writeToyStock("alternate", in: fixture.stocks)
            let model = fixture.model(), gate = MeasurementGate()
            try await AutoDecisionStateTests.open(fixture, in: model, through: gate)
            defer { AutoDecisionStateTests.close(model, gate) }
            let frames = try #require(model.roll?.frames)
            let start = try #require(model.currentStock?.id)
            let alternate = try #require(model.installedStocks.first { $0.id != start }?.id)
            let undo = UndoManager()
            model.manualUndoManager = undo
            let controls = RollControls(ratedAt: .oneStopUnder, labBalance: .warm)
            let result = try model.setRollLook(for: fixture.roll, stockID: alternate, controls: controls)
            #expect(result == .saved)
            undo.undo()
            #expect(model.currentStock?.id == start && model.controls == RollControls())
            undo.redo()
            try await model.flushManualSaves()
            #expect(frames.allSatisfy { RecipeStore.read(for: $0, library: fixture.library) == nil })

            let reopened = fixture.model(), next = MeasurementGate()
            try await AutoDecisionStateTests.open(fixture, in: reopened, through: next)
            defer { AutoDecisionStateTests.close(reopened, next) }
            #expect(reopened.currentStock?.id == alternate && reopened.controls == controls)
        }
    }
}

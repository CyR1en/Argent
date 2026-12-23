import AppKit
import ArgentRoll
import SwiftUI
import Testing
@testable import ArgentApp

/// A roll opened again has the same frames, so what waits for a frame or its picture to change never hears of it.
@MainActor struct ReopenedRollTests {
    @Test func theInspectorStillUpPreparesItsFrameAgain() async throws {
        try await withRoll { model, fixture in
            let frame = try #require(model.roll?.frames.first)
            model.selection = frame.id
            model.showFrame()
            let (window, _) = ContextMenuTests.window(ManualAdjustmentsView(frame: frame).environment(model), size: CGSize(width: 360, height: 900))
            defer { window.close() }
            #expect(try await prepared(frame, in: model))

            await model.open(fixture.roll)
            #expect(model.manualReadySources.isEmpty)
            model.showFrame()
            #expect(try await prepared(frame, in: model))
        }
    }

    @Test func aPictureThatLandsBeforeTheFrameIsShownLeavesTheNextToPrepareIt() async throws {
        try await withRoll { model, _ in
            let frame = try #require(model.roll?.frames.first), stock = model.stockIndex(for: frame)
            model.selection = frame.id
            @MainActor func land() {
                model.recordVisibleAutomatic(for: frame, stock: stock, aim: model.printAim(for: frame),
                                             settings: model.settings(for: frame, stock: stock))
            }
            land()
            model.showFrame()
            land()
            #expect(try await prepared(frame, in: model))
            #expect(model.canAdjust(frame))
        }
    }

    private func prepared(_ frame: Frame, in model: RollModel) async throws -> Bool {
        for _ in 0..<300 where model.manualReadySources[frame.url] == nil { try await Task.sleep(for: .milliseconds(10)) }
        return model.manualReadySources[frame.url] != nil
    }

    private func withRoll(_ body: (RollModel, AutoDecisionStateTests.Fixture) async throws -> Void) async throws {
        try await AutoDecisionStateTests.withRoll { fixture in
            let model = fixture.model(), gate = MeasurementGate()
            try await AutoDecisionStateTests.open(fixture, in: model, through: gate)
            defer { AutoDecisionStateTests.close(model, gate) }
            gate.openAll(try #require(model.roll?.frames))
            _ = try #require(await model.settledDecision())
            try await body(model, fixture)
        }
    }
}

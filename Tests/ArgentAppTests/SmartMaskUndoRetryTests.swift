import ArgentCore
import ArgentRoll
import AppKit
import Foundation
import Testing
@testable import ArgentApp

@MainActor @Suite(.serialized) struct SmartMaskUndoRetryTests {
    private func withFrame(_ body: (AutoDecisionStateTests.Fixture, RollModel, Frame, UndoManager, SessionSmartEngine) async throws -> Void) async throws {
        try await AutoDecisionStateTests.withRoll { fixture in
            let model = fixture.model(), gate = MeasurementGate()
            try await AutoDecisionStateTests.open(fixture, in: model, through: gate)
            defer { AutoDecisionStateTests.close(model, gate) }
            let frames = try #require(model.roll?.frames), frame = frames[0]
            gate.openAll(frames)
            await model.prepareManualAdjustments(for: frame)
            let undo = UndoManager()
            undo.groupsByEvent = false
            model.manualUndoManager = undo
            let engine = SessionSmartEngine()
            model.smartMasks.inference = MaskInference(engine: engine, turns: DecodeTurns())
            model.smartMasks.defaults = ScratchDefaults()
            undo.beginUndoGrouping()
            model.startFromOriginal(for: frame)
            undo.endUndoGrouping()
            try #require(model.manualEdits[frame.url]?.baseline.origin == .original)
            try await body(fixture, model, frame, undo, engine)
            try await model.flushManualSaves()
        }
    }

    private func sky(on source: String, value: UInt8, recipe: String = "da3-test-1") -> SmartSeed {
        let seed = SessionSmartEngine.seed(.sky, value: value, recipe: recipe)
        var provenance = seed.provenance
        provenance.input.sourceSHA256 = source
        return SmartSeed(kind: seed.kind, raster: seed.raster, provenance: provenance)
    }

    @Test func redoReapplyAsksForTheReplacementRawsSelection() async throws {
        try await withFrame { fixture, model, frame, undo, engine in
            let originalSHA = try #require(model.manualEdits[frame.url]?.baseline.sourceSHA256)
            let original = sky(on: originalSHA, value: 200)
            engine.lock.withLock { engine.answers[.sky] = .seed(original) }
            undo.beginUndoGrouping()
            model.addSmartMask(.sky, for: frame)
            undo.endUndoGrouping()
            var pendingOriginal = try #require(model.manualEdits[frame.url])
            await model.waitForSelections(on: [frame.url])
            let mask = try #require(model.masks(for: frame).first)
            try #require(model.manualAdjustments(for: frame).masks.rasters == [original.raster.ref])
            undo.beginUndoGrouping()
            model.setMaskValue(.exposure, to: -0.7, mask: mask.id, for: frame)
            undo.endUndoGrouping()
            try await model.flushManualSaves()

            try fixture.replace(0)
            _ = model.forgetChangedSources()
            try #require(model.heldManualEdits[frame.url]?.baseline.sourceSHA256 == originalSHA)
            let replacementSHA = try SourceDigests.shared.digest(of: frame.url).sha256
            try #require(replacementSHA != originalSHA)
            let replacement = sky(on: replacementSHA, value: 240)
            engine.lock.withLock { engine.answers[.sky] = .seed(replacement) }

            undo.beginUndoGrouping()
            model.reapplyManualAdjustments(for: frame)
            let deadline = ContinuousClock.now + .seconds(10)
            while model.manualEdits[frame.url] == nil, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(5))
            }
            undo.endUndoGrouping()
            try #require(model.manualEdits[frame.url]?.baseline.sourceSHA256 == replacementSHA)
            try #require(model.mask(mask.id, for: frame)?.pendingSmart == [.sky])
            undo.undo()
            try #require(model.manualEdits[frame.url] == nil)
            undo.redo()
            #expect(model.mask(mask.id, for: frame)?.pendingSmart == [.sky])
            await model.waitForSelections(on: [frame.url])
            #expect(model.manualAdjustments(for: frame).masks.rasters == [replacement.raster.ref])
            #expect(model.mask(mask.id, for: frame)?.adjustments.exposureEV == -0.7)
            #expect(engine.lock.withLock { engine.finds } == [.sky, .sky])
            try await model.flushManualSaves()
            #expect(model.manualRecipes[frame.url]?.manual?.adjustments.masks.rasters == [replacement.raster.ref])

            let restoredOriginal = model.fillArrivals(in: &pendingOriginal)
            #expect(restoredOriginal)
            #expect(pendingOriginal.adjustments.masks.rasters == [original.raster.ref])
        }
    }

    enum UpdateFailure: CaseIterable { case inference, storage }

    @Test(arguments: UpdateFailure.allCases)
    func tryAgainRepeatsAFailedUpdateAndUndoRestoresTheOldSeed(_ failure: UpdateFailure) async throws {
        try await withFrame { _, model, frame, undo, engine in
            let sha = try #require(model.manualEdits[frame.url]?.baseline.sourceSHA256)
            let old = sky(on: sha, value: 200)
            engine.lock.withLock { engine.answers[.sky] = .seed(old) }
            undo.beginUndoGrouping()
            model.addSmartMask(.sky, for: frame)
            undo.endUndoGrouping()
            await model.waitForSelections(on: [frame.url])
            let mask = try #require(model.masks(for: frame).first)
            try #require(model.manualAdjustments(for: frame).masks.rasters == [old.raster.ref])
            try await model.flushManualSaves()

            let new = sky(on: sha, value: 240, recipe: "da3-test-2")
            engine.lock.withLock {
                engine.current = SmartModelPins(sky: ModelProvenance(recipeID: "da3-test-2", weightsSHA256: "w", canarySHA256: "c", fileSHA256: "f"))
                engine.answers[.sky] = .seed(new)
            }
            model.smartMasks.modelsChanged()
            try #require(model.smartStatus(of: mask, for: frame)?.actions == [.update, .keep])
            let destination = model.maskSeedStore.url(for: new.raster.ref.id)
            switch failure {
            case .inference:
                engine.lock.withLock { engine.failure = MaskError.invalid("model failed") }
            case .storage:
                try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
            }

            model.perform(.update, on: mask.id, for: frame)
            await model.waitForSelections(on: [frame.url])
            let failed = try #require(model.smartStatus(of: mask, for: frame))
            try #require(failed.actions == [.retry, .remove])
            #expect(failed.detail != nil)
            #expect(model.manualAdjustments(for: frame).masks.rasters == [old.raster.ref])
            #expect(try model.maskSeedStore.load(old.raster.ref) == old.raster)
            #expect(undo.undoActionName == "Add Sky Mask")
            switch failure {
            case .inference:
                engine.lock.withLock { engine.failure = nil }
            case .storage:
                try FileManager.default.removeItem(at: destination)
            }

            undo.beginUndoGrouping()
            model.perform(.retry, on: mask.id, for: frame)
            #expect(model.smartStatus(of: mask, for: frame)?.text == "Updating the sky…")
            #expect(model.manualAdjustments(for: frame).masks.rasters == [old.raster.ref])
            await model.waitForSelections(on: [frame.url])
            undo.endUndoGrouping()
            #expect(engine.lock.withLock { engine.finds } == [.sky, .sky, .sky])
            #expect(model.manualAdjustments(for: frame).masks.rasters == [new.raster.ref])
            #expect(undo.undoActionName == "Update Mask")
            undo.undo()
            #expect(model.manualAdjustments(for: frame).masks.rasters == [old.raster.ref])
        }
    }
}

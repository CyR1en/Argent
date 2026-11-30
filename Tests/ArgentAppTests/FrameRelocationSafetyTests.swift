import AppKit
import ArgentCore
import ArgentRoll
import Foundation
import Testing
@testable import ArgentApp

@MainActor @Suite(.serialized) struct FrameRelocationSafetyTests {
    @Test(arguments: [false, true])
    func aLostSeedKeepsTheEntireBatchInItsRoll(removing: Bool) async throws {
        try await FrameSelectionTests.withModel { model, frames, fixture in
            let affected = frames[0], other = frames[1]
            let seed = try MaskRaster(width: 16, height: 16, plane: Array(repeating: 127, count: 256))
            let raster = try await model.storeMaskSeed(seed)
            let geometry = try MaskFrame(orientation: 1, width: 7008, height: 4672, decoder: .raw9, lensCorrection: true)
            let mask = Mask(components: [MaskComponent(shape: .smart(SmartSelection(kind: .sky, raster: raster, frame: geometry)))],
                            adjustments: try ManualAdjustments(exposureEV: -0.7))
            let masks = try MaskSet(masks: [mask])
            try await edit(0.5, on: affected, in: model)
            model.manualEdits[affected.url]?.adjustments = try ManualAdjustments(exposureEV: 0.5, masks: masks)
            model.saveManualFrame(affected)
            try await model.flushManualSaves()
            let pack = RecipeStore.masksBesideRaw(affected.url)
            try FileManager.default.removeItem(at: model.maskSeedStore.url(for: raster.id))
            try FileManager.default.removeItem(at: pack)
            model.manualEdits[affected.url]?.adjustments = try ManualAdjustments(exposureEV: 0.8, masks: masks)
            model.saveManualFrame(affected)
            try await model.flushManualSaves()
            try #require(model.maskSeedUnsaved == [affected.url])
            let saved = try Recipe.decodeStrict(Data(contentsOf: RecipeStore.besideRaw(affected.url)))
            #expect(saved.manual?.adjustments.exposureEV == 0.5)

            let (id, destination) = try FrameSelectionTests.otherRoll("Destination", in: fixture, model: model)
            if removing {
                model.askAboutRemovingFrames = { _ in true }
                model.removeFromRoll([other, affected])
            } else {
                model.moveFrames([other, affected], toRoll: id)
            }
            await model.frameMoveTask?.value

            #expect(model.roll?.frames.map(\.url) == frames.map(\.url))
            #expect([other, affected].allSatisfy { FileManager.default.fileExists(atPath: $0.url.path) })
            #expect(FrameSelectionTests.names(in: destination).isEmpty)
            #expect(FrameSelectionTests.names(in: fixture.folder.appendingPathComponent("Trash")).isEmpty)
            #expect(model.manualAdjustments(for: affected).exposureEV == 0.8)
            #expect(model.clipboardNotice?.kind == .failed)
            #expect(model.clipboardNotice?.text.contains("missing") == true)

            guard model.maskSeedUnsaved.contains(affected.url) else { return }
            model.moveFrames([other], toRoll: id)
            await model.frameMoveTask?.value
            #expect(FrameSelectionTests.names(in: destination) == [other.url.lastPathComponent])
            #expect(model.manualAdjustments(for: affected).exposureEV == 0.8)
        }
    }

    @Test func relocationStopsAQueuedPasteBeforeTransferringFiles() async throws {
        try await FrameSelectionTests.withModel { model, frames, _ in
            let target = frames[1]
            let (wait, release) = AsyncStream<Void>.makeStream()
            defer { release.finish() }
            model.pasteTask = Task { for await _ in wait { break }; return nil }
            let paste = try #require(model.paste(try clipboard(from: frames[0]), parts: .light, to: [target], batch: false))
            model.askAboutRemovingFrames = { _ in true }
            model.trashFrames = { urls in
                #expect(paste.isCancelled)
                release.finish()
                return urls.map { _ in .failed("The Trash refused the frame") }
            }

            model.removeFromRoll([target])
            await model.frameMoveTask?.value

            #expect(await paste.value == nil)
            #expect(model.manualAdjustments(for: target).exposureEV == 0)
        }
    }

    @Test func aPasteRechecksRelocationAfterWaiting() async throws {
        try await AutoDecisionStateTests.withRoll { fixture in
            let model = fixture.model(), background = MeasurementGate()
            try await AutoDecisionStateTests.open(fixture, in: model, through: background)
            defer { AutoDecisionStateTests.close(model, background) }
            let frames = try #require(model.roll?.frames)
            try await background.waitUntilWaiting(for: frames.count)
            let preparation = MeasurementGate()
            preparation.analyses = background.analyses
            model.measureFrame = { await preparation.measure($0) }
            defer { preparation.releaseAll() }
            let target = frames[1]
            let paste = try #require(model.paste(try clipboard(from: frames[0]), parts: .light, to: [target], batch: false))
            try await preparation.waitUntilWaiting(for: 1)
            // The RAW is still at its source, as it can be while an earlier frame in the transfer is copying.
            model.frameMove = "Moving frames…"
            model.movingFrames = [target.url]
            preparation.release(target.url)
            defer {
                model.frameMove = nil
                model.movingFrames = []
            }

            #expect(await paste.value == nil)
            #expect(model.manualAdjustments(for: target).exposureEV == 0)
        }
    }

    @Test(arguments: [false, true])
    func manualUndoDoesNotChangeAnOutgoingOrFilteredFrame(leaving: Bool) async throws {
        try await FrameSelectionTests.withModel { model, frames, fixture in
            let edited = frames[0], outgoing = leaving ? edited : frames[1]
            if !leaving {
                FlagStateTests.flag(model, [1, 2])
                model.showFrames(.flagged)
            }
            model.select(outgoing)
            let undo = makeUndoManager(for: model)
            undo.beginUndoGrouping()
            try await edit(0.5, on: edited, in: model)
            undo.endUndoGrouping()
            try #require(undo.canUndo)
            let (id, destination) = try FrameSelectionTests.otherRoll("Destination", in: fixture, model: model)

            model.moveFrames([outgoing], toRoll: id)
            undo.undo()
            #expect(model.manualAdjustments(for: edited).exposureEV == 0.5)
            #expect(model.selectedFrame?.url == outgoing.url)
            await model.frameMoveTask?.value

            if leaving {
                let moved = destination.appendingPathComponent(outgoing.url.lastPathComponent)
                let saved = try Recipe.decodeStrict(Data(contentsOf: RecipeStore.besideRaw(moved)))
                #expect(saved.manual?.adjustments.exposureEV == 0.5)
            } else {
                #expect(model.selectedFrame?.url == frames[2].url)
            }
        }
    }

    @Test(arguments: [false, true])
    func pasteUndoAndRedoLeaveTheEditAndSelectionAloneDuringRelocation(redoing: Bool) async throws {
        try await FrameSelectionTests.withModel { model, frames, fixture in
            let edited = frames[0], outgoing = frames[1]
            let undo = makeUndoManager(for: model)
            let paste = try #require(model.paste(try clipboard(from: frames[2]), parts: .light, to: [edited], batch: false))
            try #require(await paste.value?.pasted == [edited.url])
            if redoing {
                undo.undo()
                model.closeFrame()
                try #require(undo.canRedo)
            }
            model.select(outgoing)
            let before = model.pasteUndoState(for: edited)
            let (id, _) = try FrameSelectionTests.otherRoll("Destination", in: fixture, model: model)

            model.moveFrames([outgoing], toRoll: id)
            if redoing { undo.redo() } else { undo.undo() }
            #expect(model.pasteUndoState(for: edited) == before)
            #expect(model.selectedFrame?.url == outgoing.url)
            await model.frameMoveTask?.value
        }
    }

    private func edit(_ exposure: Float, on frame: Frame, in model: RollModel) async throws {
        await model.prepareManualAdjustments(for: frame)
        _ = try #require(await model.settledDecision())
        let stock = model.stockIndex
        model.recordVisibleAutomatic(for: frame, stock: stock, aim: model.printAim(for: frame), settings: model.settings(for: frame, stock: stock))
        model.setManualAdjustments(try ManualAdjustments(exposureEV: exposure), for: frame)
        try #require(model.manualAdjustments(for: frame).exposureEV == exposure)
    }

    private func makeUndoManager(for model: RollModel) -> UndoManager {
        let undo = UndoManager()
        undo.groupsByEvent = false
        model.manualUndoManager = undo
        return undo
    }

    private func clipboard(from frame: Frame) throws -> AdjustmentsClipboard {
        AdjustmentsClipboard(source: frame.url, sourceName: frame.name, origin: .original,
                             adjustments: try ManualAdjustments(exposureEV: 0.7), maskNotes: .none, frameControls: .init())
    }
}

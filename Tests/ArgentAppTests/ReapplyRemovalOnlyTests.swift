import ArgentCore
import ArgentRoll
import Foundation
import Testing
@testable import ArgentApp

@MainActor @Suite(.serialized) struct ReapplyRemovalOnlyTests {
    @Test(arguments: [AutomaticBaseline.Origin.auto, .original], [false, true])
    func reapplyWithOnlyRemovalsKeepsTheStartingPoint(origin: AutomaticBaseline.Origin, missingPatch: Bool) async throws {
        try await AutoDecisionStateTests.withRoll { fixture in
            let model = fixture.model(), gate = MeasurementGate()
            try await AutoDecisionStateTests.open(fixture, in: model, through: gate)
            defer { AutoDecisionStateTests.close(model, gate) }
            let frames = try #require(model.roll?.frames), original = frames[0]
            gate.openAll(frames)
            _ = try #require(await model.settledDecision())
            await model.prepareManualAdjustments(for: original)
            let stockIndex = model.stockIndex(for: original)
            model.recordVisibleAutomatic(for: original, stock: stockIndex, aim: model.printAim(for: original),
                                         settings: model.settings(for: original, stock: stockIndex))
            if origin == .original { model.startFromOriginal(for: original) }
            let removal = try Self.removal(library: fixture.library)
            model.setManualAdjustments(try ManualAdjustments.identity.settingRemovals([removal]), for: original)
            try await model.flushManualSaves()
            let originalRecipe = try #require(try await RecipeWriter.shared.load(for: original, library: fixture.library))
            let originalEdit = try #require(originalRecipe.manual)
            try #require(originalEdit.baseline.origin == origin && originalEdit.adjustments.removals == [removal])

            let patch = PatchStore(library: fixture.library).url(for: removal.patch.id)
            let patchBytes = missingPatch ? try Data(contentsOf: patch) : nil
            if missingPatch {
                try FileManager.default.removeItem(at: patch)
                try FileManager.default.removeItem(at: RecipeStore.patchesBesideRaw(original.url))
            }
            try fixture.replace(0)
            try #require(model.forgetChangedSources())
            let replacement = try #require(model.roll?.frames.first { $0.url == original.url })
            try #require(model.manualIssueRequiresReapply(for: replacement))
            _ = try #require(await model.settledDecision())
            let aimBefore = model.printAim(for: replacement)

            let undo = UndoManager()
            undo.groupsByEvent = false
            model.manualUndoManager = undo
            undo.beginUndoGrouping()
            model.reapplyManualAdjustments(for: replacement)
            let deadline = ContinuousClock.now + .seconds(10)
            while model.manualIssueRequiresReapply(for: replacement), ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            undo.endUndoGrouping()
            try #require(!model.manualIssueRequiresReapply(for: replacement))
            try await model.flushManualSaves()
            #expect(model.manualIssue(for: replacement) == nil)
            #expect(model.startingPoint(for: replacement) == origin)

            let saved = try Recipe.decodeStrict(Data(contentsOf: RecipeStore.besideRaw(replacement.url)))
            let replacementSHA = try SourceDigests.shared.digest(of: replacement.url).sha256
            #expect(saved.raw.sha256 == replacementSHA && replacementSHA != originalRecipe.raw.sha256)
            #expect(saved.heldManual == nil)
            if origin == .auto {
                #expect(saved.manual == nil)
                #expect(!model.hasManualAdjustments(replacement))

                let neighbor = frames[2]
                try FileManager.default.removeItem(at: neighbor.url)
                try #require(model.forgetChangedSources())
                gate.failing.insert(neighbor.url.lastPathComponent)
                model.rebalanceRoll()
                _ = try #require(await model.settledDecision())
                let aimAfter = model.printAim(for: replacement)
                try #require(aimAfter != aimBefore)
                let stock = try #require(model.stock(for: replacement))
                let live = model.controls(for: replacement).settings(for: stock, aim: aimAfter)
                #expect(model.settings(for: replacement, stock: stockIndex).labBalance == live.labBalance)
            } else {
                let edit = try #require(saved.manual)
                #expect(edit.baseline.sourceSHA256 == saved.raw.sha256)
                #expect(edit.baseline.origin == .original && edit.adjustments.isIdentity)
            }

            let reopened = fixture.model(), reopenedGate = MeasurementGate()
            defer { AutoDecisionStateTests.close(reopened, reopenedGate) }
            try await AutoDecisionStateTests.open(fixture, in: reopened, through: reopenedGate)
            let reopenedFrames = try #require(reopened.roll?.frames)
            reopenedGate.openAll(reopenedFrames)
            let reopenedFrame = try #require(reopenedFrames.first { $0.url == replacement.url })
            #expect(reopened.startingPoint(for: reopenedFrame) == origin)
            #expect(reopened.hasManualAdjustments(reopenedFrame) == (origin == .original))
            #expect(reopened.manualIssue(for: reopenedFrame) == nil)

            if let patchBytes { try patchBytes.write(to: patch, options: .atomic) }
            try #require(undo.canUndo)
            undo.undo()
            try await model.flushManualSaves()
            #expect(model.manualIssueRequiresReapply(for: replacement))
            let undone = try #require(try await RecipeWriter.shared.load(for: replacement, library: fixture.library))
            #expect(undone.manual == nil && undone.heldManual == originalEdit)
            undo.redo()
            try await model.flushManualSaves()
            let redone = try #require(try await RecipeWriter.shared.load(for: replacement, library: fixture.library))
            #expect(redone.manual == saved.manual && redone.heldManual == nil)
        }
    }

    private static func removal(library: URL) throws -> Removal {
        let side = RemovalPatch.leastWorkingSide, count = side * side
        let patch = try RemovalPatch(box: .init(x: 0, y: 0, width: side, height: side), width: side, height: side,
                                     rgb: Array(repeating: 0.18, count: count * 3),
                                     objectAlpha: Array(repeating: 255, count: count),
                                     effectsAlpha: Array(repeating: 255, count: count))
        return Removal(patch: try PatchStore(library: library).store(patch))
    }
}

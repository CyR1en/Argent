import ArgentCore
import ArgentRoll
import Foundation
import Observation
import Testing
@testable import ArgentApp

@MainActor @Suite(.serialized) struct ReapplyRemovalOnlyTests {
    @Test(arguments: [(AutomaticBaseline.Origin.auto, false), (.original, false), (.original, true)])
    func reapplyWithOnlyRemovalsKeepsTheStartingPoint(origin: AutomaticBaseline.Origin, missingPatch: Bool) async throws {
        try await AutoDecisionStateTests.withRoll { fixture in
            let model = fixture.model(), gate = MeasurementGate()
            try await AutoDecisionStateTests.open(fixture, in: model, through: gate)
            defer { AutoDecisionStateTests.close(model, gate) }
            let frames = try #require(model.roll?.frames), original = frames[0]
            gate.openAll(frames)
            _ = try #require(await model.settledDecision())
            let (removal, originalRecipe) = try await Self.saveRemoval(on: original, in: model, origin: origin)
            let originalEdit = try #require(originalRecipe.manual)
            let stockIndex = model.stockIndex(for: original)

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

    @Test(arguments: [false, true])
    func reapplyWithMissingPatchesKeepsTheSavedEdit(replacementAlreadySaved: Bool) async throws {
        try await AutoDecisionStateTests.withRoll { fixture in
            let model = fixture.model(), gate = MeasurementGate()
            try await AutoDecisionStateTests.open(fixture, in: model, through: gate)
            defer { AutoDecisionStateTests.close(model, gate) }
            let frames = try #require(model.roll?.frames), original = frames[0]
            gate.openAll(frames)
            _ = try #require(await model.settledDecision())
            let (removal, originalRecipe) = try await Self.saveRemoval(on: original, in: model)
            let originalEdit = try #require(originalRecipe.manual)
            try fixture.replace(0)
            try #require(model.forgetChangedSources())
            let url = original.url, replacement = try #require(model.roll?.frames.first { $0.url == url })
            _ = try #require(await model.settledDecision())
            if replacementAlreadySaved {
                model.saveManualFrame(replacement)
                try await model.flushManualSaves()
                try #require(model.manualRecipes[url]?.heldManual == originalEdit)
            }

            let patch = PatchStore(library: fixture.library).url(for: removal.patch.id)
            try FileManager.default.removeItem(at: patch)
            try FileManager.default.removeItem(at: RecipeStore.patchesBesideRaw(url))
            let sidecar = RecipeStore.besideRaw(url), savedBefore = try Data(contentsOf: sidecar)
            let issueBefore = try #require(model.manualIssue(for: replacement))

            // Start quitting as soon as Reapply tries to alter the held edit. The quit flush still
            // waits for a write already queued by that main-actor turn.
            withObservationTracking { _ = model.manualIssueRequiresReapply(for: replacement) } onChange: {
                MainActor.assumeIsolated { model.isQuitting = true }
            }
            model.reapplyManualAdjustments(for: replacement)
            let deadline = ContinuousClock.now + .seconds(10)
            while !model.isQuitting, !model.maskSeedUnsaved.contains(url), ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            try #require(model.isQuitting || model.maskSeedUnsaved.contains(url))
            model.isQuitting = true
            model.askAboutUnsavableAdjustments = { _ in .proceed }
            #expect(await model.saveAdjustmentsForQuit())

            #expect(model.heldManualEdits[url] == originalEdit)
            #expect(model.manualIssue(for: replacement) == issueBefore)
            #expect(try Data(contentsOf: sidecar) == savedBefore)

            let reopened = fixture.model(), reopenedGate = MeasurementGate()
            defer { AutoDecisionStateTests.close(reopened, reopenedGate) }
            try await AutoDecisionStateTests.open(fixture, in: reopened, through: reopenedGate)
            #expect(reopened.heldManualEdits[url] == originalEdit)
        }
    }

    @Test func reapplyingToAReplacementCannotClearTheOriginalWhenItReturns() async throws {
        try await AutoDecisionStateTests.withRoll { fixture in
            let model = fixture.model(), gate = MeasurementGate()
            try await AutoDecisionStateTests.open(fixture, in: model, through: gate)
            defer { AutoDecisionStateTests.close(model, gate) }
            let frames = try #require(model.roll?.frames), original = frames[0], url = original.url
            gate.openAll(frames)
            _ = try #require(await model.settledDecision())
            let (_, originalRecipe) = try await Self.saveRemoval(on: original, in: model)
            let originalEdit = try #require(originalRecipe.manual)
            let originalBytes = try Data(contentsOf: url)
            try fixture.replace(0)
            try #require(model.forgetChangedSources())
            let replacement = try #require(model.roll?.frames.first { $0.url == url })
            _ = try #require(await model.settledDecision())

            // Put back the old RAW at the transition out of the held state, before a save
            // that picks its source bytes after that transition can read the replacement.
            withObservationTracking { _ = model.manualIssueRequiresReapply(for: replacement) } onChange: {
                do { try originalBytes.write(to: url, options: .atomic) }
                catch { Issue.record("Could not restore the original RAW: \(error)") }
            }
            model.reapplyManualAdjustments(for: replacement)
            let deadline = ContinuousClock.now + .seconds(10)
            while model.manualIssueRequiresReapply(for: replacement), ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            try #require(!model.manualIssueRequiresReapply(for: replacement))
            try await model.flushManualSaves()
            try #require(try Data(contentsOf: url) == originalBytes)

            let reopened = fixture.model(), reopenedGate = MeasurementGate()
            defer { AutoDecisionStateTests.close(reopened, reopenedGate) }
            try await AutoDecisionStateTests.open(fixture, in: reopened, through: reopenedGate)
            #expect(reopened.manualEdits[url] == originalEdit)
        }
    }

    private static func saveRemoval(on frame: Frame, in model: RollModel,
                                    origin: AutomaticBaseline.Origin = .auto) async throws -> (Removal, Recipe) {
        await model.prepareManualAdjustments(for: frame)
        let stockIndex = model.stockIndex(for: frame)
        model.recordVisibleAutomatic(for: frame, stock: stockIndex, aim: model.printAim(for: frame),
                                     settings: model.settings(for: frame, stock: stockIndex))
        if origin == .original { model.startFromOriginal(for: frame) }
        let removal = try removal(library: model.recipeLibrary)
        model.setManualAdjustments(try ManualAdjustments.identity.settingRemovals([removal]), for: frame)
        try await model.flushManualSaves()
        let recipe = try #require(try await RecipeWriter.shared.load(for: frame, library: model.recipeLibrary))
        let edit = try #require(recipe.manual)
        try #require(edit.baseline.origin == origin && edit.adjustments.removals == [removal])
        return (removal, recipe)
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

import ArgentCore
import ArgentRoll
import Foundation
import Observation
import Testing
@testable import ArgentApp

@MainActor @Suite(.serialized) struct ReapplyRemovalOnlyTests {
    @Test(arguments: [(AutomaticBaseline.Origin.auto, false), (.auto, true), (.original, false), (.original, true)])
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
            try await model.flushManualSaves()
            let aimBefore = model.printAim(for: replacement)
            let revisionBefore = model.editRevision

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
            // Wait for Reapply's own write before flushing. A flush also retries older missing-patch saves.
            await model.manualSaveTasks[replacement.url]?.value
            try await model.flushManualSaves()
            #expect(model.manualIssue(for: replacement) == nil)
            #expect(model.startingPoint(for: replacement) == origin)

            let saved = try Recipe.decodeStrict(Data(contentsOf: RecipeStore.besideRaw(replacement.url)))
            let replacementSHA = try SourceDigests.shared.digest(of: replacement.url).sha256
            #expect(saved.raw.sha256 == replacementSHA && replacementSHA != originalRecipe.raw.sha256)
            #expect(saved.heldManual == nil)
            if origin == .auto {
                #expect(saved.editRevision == revisionBefore + 1)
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
            #expect(!model.manualIssueRequiresReapply(for: replacement))
            let redone = try #require(try await RecipeWriter.shared.load(for: replacement, library: fixture.library))
            #expect(redone.manual == saved.manual && redone.heldManual == nil)
        }
    }

    @Test(arguments: [(false, false), (false, true), (true, false), (true, true)])
    func quittingDuringReapplyWithMissingPatchesKeepsACompleteRecord(replacementAlreadySaved: Bool, resetFails: Bool) async throws {
        try await AutoDecisionStateTests.withRoll { fixture in
            let model = fixture.model(), gate = MeasurementGate()
            try await AutoDecisionStateTests.open(fixture, in: model, through: gate)
            defer { AutoDecisionStateTests.close(model, gate) }
            let frames = try #require(model.roll?.frames), original = frames[0]
            gate.openAll(frames)
            _ = try #require(await model.settledDecision())
            let (removal, originalRecipe) = try await Self.saveRemoval(on: original, in: model)
            let originalEdit = try #require(originalRecipe.manual)
            let url = original.url
            let patch = PatchStore(library: fixture.library).url(for: removal.patch.id)
            let pack = RecipeStore.patchesBesideRaw(url)
            if !replacementAlreadySaved {
                try FileManager.default.removeItem(at: patch)
                try FileManager.default.removeItem(at: pack)
            }
            try fixture.replace(0)
            try #require(model.forgetChangedSources())
            let replacement = try #require(model.roll?.frames.first { $0.url == url })
            _ = try #require(await model.settledDecision())
            try await model.flushManualSaves()
            if replacementAlreadySaved {
                try #require(model.manualRecipes[url]?.heldManual == originalEdit)
                try FileManager.default.removeItem(at: patch)
                try FileManager.default.removeItem(at: pack)
            }

            let sidecar = RecipeStore.besideRaw(url), savedBefore = try Data(contentsOf: sidecar)
            let previous = try Recipe.decodeStrict(savedBefore)
            if replacementAlreadySaved { try #require(previous.heldManual == originalEdit) }
            else { try #require(previous.manual == originalEdit) }
            let (journals, _) = try Self.replacementJournal(for: replacement, in: model)
            if resetFails { try Self.setWritable(false, at: journals) }
            defer { try? Self.setWritable(true, at: journals) }

            // Quit when the frame follows Auto again, before its new recipe can reach disk.
            withObservationTracking { _ = model.manualIssueRequiresReapply(for: replacement) } onChange: {
                MainActor.assumeIsolated { model.isQuitting = true }
            }
            model.reapplyManualAdjustments(for: replacement)
            let deadline = ContinuousClock.now + .seconds(10)
            while !model.isQuitting, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
            try #require(model.isQuitting)
            #expect(!model.manualIssueRequiresReapply(for: replacement))
            model.askAboutUnsavedAdjustments = { _ in .discard }

            #expect(await model.saveAdjustmentsForQuit())
            #expect(model.manualSaveFailed == resetFails)
            // A new app process cannot read the failed commit still pending in this process.
            await RecipeWriter.shared.discardPending(for: [replacement], library: fixture.library)
            if resetFails { #expect(try Data(contentsOf: sidecar) == savedBefore) }

            let reopened = fixture.model(), reopenedGate = MeasurementGate()
            defer { AutoDecisionStateTests.close(reopened, reopenedGate) }
            try await AutoDecisionStateTests.open(fixture, in: reopened, through: reopenedGate)
            #expect(reopened.manualEdits[url] == nil)
            #expect(reopened.heldManualEdits[url] == (resetFails ? originalEdit : nil))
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
            try await model.flushManualSaves()
            let sidecar = RecipeStore.besideRaw(url), savedBefore = try Data(contentsOf: sidecar)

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
            try #require(try Data(contentsOf: url) == originalBytes)
            await model.manualSaveTasks[url]?.value
            #expect(try Data(contentsOf: sidecar) == savedBefore)
            try #require(model.forgetChangedSources())
            try await model.flushManualSaves()
            #expect(model.manualEdits[url] == originalEdit && model.heldManualEdits[url] == nil)

            let reopened = fixture.model(), reopenedGate = MeasurementGate()
            defer { AutoDecisionStateTests.close(reopened, reopenedGate) }
            try await AutoDecisionStateTests.open(fixture, in: reopened, through: reopenedGate)
            #expect(reopened.manualEdits[url] == originalEdit)
        }
    }

    @Test func reapplyRestoresTheOriginalEditWithItsMissingRemoval() async throws {
        try await AutoDecisionStateTests.withRoll { fixture in
            let model = fixture.model(), gate = MeasurementGate()
            try await AutoDecisionStateTests.open(fixture, in: model, through: gate)
            defer { AutoDecisionStateTests.close(model, gate) }
            let frames = try #require(model.roll?.frames), original = frames[0], url = original.url
            gate.openAll(frames)
            _ = try #require(await model.settledDecision())
            let (removal, originalRecipe) = try await Self.saveRemoval(on: original, in: model)
            let originalEdit = try #require(originalRecipe.manual)
            let originalBytes = try Data(contentsOf: url)
            let sidecar = RecipeStore.besideRaw(url), savedBefore = try Data(contentsOf: sidecar)

            try fixture.replace(0)
            try FileManager.default.removeItem(at: PatchStore(library: fixture.library).url(for: removal.patch.id))
            try FileManager.default.removeItem(at: RecipeStore.patchesBesideRaw(url))
            try #require(model.forgetChangedSources())
            let heldSave = try #require(model.manualSaveTasks[url])
            await heldSave.value
            try originalBytes.write(to: url, options: .atomic)
            try #require(model.forgetChangedSources())
            let restored = try #require(model.roll?.frames.first { $0.url == url })
            let restoreSave = try #require(model.manualSaveTasks[url])
            try #require(restoreSave != heldSave)
            await restoreSave.value
            try #require(model.maskSeedUnsaved.contains(url) && model.heldManualEdits[url] == originalEdit)
            try #require(try Data(contentsOf: sidecar) == savedBefore)

            model.reapplyManualAdjustments(for: restored)
            let deadline = ContinuousClock.now + .seconds(10)
            while model.manualIssueRequiresReapply(for: restored), ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            try #require(!model.manualIssueRequiresReapply(for: restored))
            let reappliedSave = try #require(model.manualSaveTasks[url])
            try #require(reappliedSave != restoreSave)
            await reappliedSave.value
            #expect(model.manualEdits[url] == originalEdit && model.heldManualEdits[url] == nil)
            _ = model.removalRows(for: restored)
            await model.removalsSettled()
            #expect(model.maskSeedUnsaved.contains(url) && model.missingPatchIssue(for: restored) != nil)
            #expect(try Data(contentsOf: sidecar) == savedBefore)

            let reopened = fixture.model(), reopenedGate = MeasurementGate()
            defer { AutoDecisionStateTests.close(reopened, reopenedGate) }
            try await AutoDecisionStateTests.open(fixture, in: reopened, through: reopenedGate)
            let reopenedFrame = try #require(reopened.roll?.frames.first { $0.url == url })
            #expect(reopened.manualEdits[url] == originalEdit && reopened.heldManualEdits[url] == nil)
            _ = reopened.removalRows(for: reopenedFrame)
            await reopened.removalsSettled()
            #expect(reopened.missingPatchIssue(for: reopenedFrame) != nil)
        }
    }

    @Test func olderHeldSaveCannotDisarmReapplyWhenTheOriginalReturns() async throws {
        try await AutoDecisionStateTests.withRoll { fixture in
            let model = fixture.model(), gate = MeasurementGate()
            try await AutoDecisionStateTests.open(fixture, in: model, through: gate)
            defer { AutoDecisionStateTests.close(model, gate) }
            let frames = try #require(model.roll?.frames), original = frames[0], url = original.url
            gate.openAll(frames)
            _ = try #require(await model.settledDecision())
            let (_, originalRecipe) = try await Self.saveRemoval(on: original, in: model)
            let originalEdit = try #require(originalRecipe.manual)
            let originalBytes = try Data(contentsOf: url), sidecar = RecipeStore.besideRaw(url)

            // Queue the held save behind a gate so Reapply can queue its reset before either save writes.
            let (wait, finish) = AsyncStream<Void>.makeStream()
            defer { finish.finish() }
            model.manualSaveTasks[url] = Task { for await _ in wait {} }
            try fixture.replace(0)
            try #require(model.forgetChangedSources())
            let replacement = try #require(model.roll?.frames.first { $0.url == url })
            let heldSave = try #require(model.manualSaveTasks[url])
            model.reapplyManualAdjustments(for: replacement)
            let deadline = ContinuousClock.now + .seconds(10)
            while model.manualIssueRequiresReapply(for: replacement), ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            try #require(!model.manualIssueRequiresReapply(for: replacement))
            let resetSave = try #require(model.manualSaveTasks[url])
            try #require(resetSave != heldSave)

            // Acknowledging the held save updates the session's recipe before the reset can read the RAW.
            withObservationTracking { _ = model.manualRecipes[url] } onChange: {
                MainActor.assumeIsolated {
                    do {
                        let saved = try Recipe.decodeStrict(Data(contentsOf: sidecar))
                        #expect(saved.heldManual == originalEdit && saved.raw.sha256 != originalRecipe.raw.sha256)
                        #expect(model.releasedHeldEdits[url]?.edit == originalEdit)
                        try originalBytes.write(to: url, options: .atomic)
                    } catch { Issue.record("Could not return the original RAW after the held save: \(error)") }
                }
            }
            finish.finish()
            await resetSave.value
            try #require(try Data(contentsOf: url) == originalBytes)
            _ = model.forgetChangedSources()
            try await model.flushManualSaves()

            let saved = try Recipe.decodeStrict(Data(contentsOf: sidecar))
            #expect(saved.raw.sha256 == originalRecipe.raw.sha256 && saved.manual == originalEdit)
            #expect(model.manualEdits[url] == originalEdit && model.heldManualEdits[url] == nil)
            let reopened = fixture.model(), reopenedGate = MeasurementGate()
            defer { AutoDecisionStateTests.close(reopened, reopenedGate) }
            try await AutoDecisionStateTests.open(fixture, in: reopened, through: reopenedGate)
            #expect(reopened.manualEdits[url] == originalEdit && reopened.heldManualEdits[url] == nil)
        }
    }

    @Test func rollAutosaveKeepsReapplyAndItsUndo() async throws {
        try await AutoDecisionStateTests.withRoll { fixture in
            let model = fixture.model(), gate = MeasurementGate()
            try await AutoDecisionStateTests.open(fixture, in: model, through: gate)
            defer { AutoDecisionStateTests.close(model, gate) }
            let (replacement, originalEdit) = try await Self.replaceAfterSavingRemoval(in: fixture, model: model, gate: gate)
            let url = replacement.url
            let undo = UndoManager()
            undo.groupsByEvent = false
            model.manualUndoManager = undo
            undo.beginUndoGrouping()

            let choice: RollControls.LabBalance = .warm
            let firstRevision = model.editRevision
            let sidecar = RecipeStore.besideRaw(url)
            let changeRollChoice: @MainActor @Sendable () -> Void = {
                do {
                    let beforeAutosave = try Recipe.decodeStrict(Data(contentsOf: sidecar))
                    try #require(beforeAutosave.manual == originalEdit || beforeAutosave.heldManual == originalEdit)
                    let resetSave = model.manualSaveTasks[url]
                    model.controls.labBalance = choice
                    #expect(model.manualSaveTasks[url] != resetSave)
                } catch { Issue.record("Could not queue roll autosave during Reapply: \(error)") }
            }
            withObservationTracking { _ = model.editRevision } onChange: {
                Task { @MainActor in
                    // Follow the reset revision if Reapply first queues a write of the held edit.
                    if model.manualIssueRequiresReapply(for: replacement), model.editRevision == firstRevision + 1 {
                        withObservationTracking { _ = model.editRevision } onChange: {
                            Task { @MainActor in changeRollChoice() }
                        }
                    } else { changeRollChoice() }
                }
            }
            model.reapplyManualAdjustments(for: replacement)
            let deadline = ContinuousClock.now + .seconds(10)
            while model.controls.labBalance != choice, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
            try #require(model.controls.labBalance == choice)
            try await model.flushManualSaves()
            undo.endUndoGrouping()

            #expect(!model.manualIssueRequiresReapply(for: replacement))
            let reopened = fixture.model(), reopenedGate = MeasurementGate()
            defer { AutoDecisionStateTests.close(reopened, reopenedGate) }
            try await AutoDecisionStateTests.open(fixture, in: reopened, through: reopenedGate)
            #expect(reopened.controls.labBalance == choice)
            #expect(reopened.manualRecipes[url]?.roll.labBalance == choice)
            #expect(reopened.manualEdits[url] == nil && reopened.heldManualEdits[url] == nil)

            try #require(undo.canUndo)
            undo.undo()
            try await model.flushManualSaves()
            #expect(model.heldManualEdits[url] == originalEdit)
            let undone = try Recipe.decodeStrict(Data(contentsOf: sidecar))
            #expect(undone.manual == nil && undone.heldManual == originalEdit)
        }
    }

    @Test func retryAfterFailedReapplySavesTheReset() async throws {
        try await AutoDecisionStateTests.withRoll { fixture in
            let model = fixture.model(), gate = MeasurementGate()
            try await AutoDecisionStateTests.open(fixture, in: model, through: gate)
            defer { AutoDecisionStateTests.close(model, gate) }
            let (replacement, originalEdit) = try await Self.replaceAfterSavingRemoval(in: fixture, model: model, gate: gate)
            let url = replacement.url
            let (journals, journal) = try Self.replacementJournal(for: replacement, in: model)
            defer { try? Self.setWritable(true, at: journals) }
            let sidecar = RecipeStore.besideRaw(url)

            // Lock the journal after any held write lands and before the reset can write.
            withObservationTracking {
                _ = model.manualRecipes[url]
                _ = model.manualIssueRequiresReapply(for: replacement)
            } onChange: {
                do { try Self.setWritable(false, at: journals) }
                catch { Issue.record("Could not lock the journal: \(error)") }
            }
            model.reapplyManualAdjustments(for: replacement)
            try await Self.waitForSaveFailure(in: model)
            let stillHeld = try Recipe.decodeStrict(Data(contentsOf: journal))
            #expect(stillHeld.heldManual == originalEdit && stillHeld.manual == nil)
            #expect(try Data(contentsOf: sidecar) == Data(contentsOf: journal))

            try Self.setWritable(true, at: journals)
            model.retryManualSave()
            try await model.flushManualSaves()
            #expect(!model.manualSaveFailed && model.manualSaveMessage == nil)
            #expect(!model.manualIssueRequiresReapply(for: replacement))
            let reopened = fixture.model(), reopenedGate = MeasurementGate()
            defer { AutoDecisionStateTests.close(reopened, reopenedGate) }
            try await AutoDecisionStateTests.open(fixture, in: reopened, through: reopenedGate)
            #expect(reopened.manualRecipes[url]?.raw.sha256 == stillHeld.raw.sha256)
            #expect(reopened.manualEdits[url] == nil && reopened.heldManualEdits[url] == nil)
        }
    }

    @Test(arguments: [false, true])
    func undoAndRedoAfterFailedReapplyMatchDisk(flushFirst: Bool) async throws {
        try await AutoDecisionStateTests.withRoll { fixture in
            let model = fixture.model(), gate = MeasurementGate()
            try await AutoDecisionStateTests.open(fixture, in: model, through: gate)
            defer { AutoDecisionStateTests.close(model, gate) }
            let (replacement, originalEdit) = try await Self.replaceAfterSavingRemoval(in: fixture, model: model, gate: gate)
            let url = replacement.url
            let (journals, journal) = try Self.replacementJournal(for: replacement, in: model)
            try Self.setWritable(false, at: journals)
            defer { try? Self.setWritable(true, at: journals) }
            let undo = UndoManager()
            undo.groupsByEvent = false
            model.manualUndoManager = undo
            undo.beginUndoGrouping()
            model.reapplyManualAdjustments(for: replacement)
            try await Self.waitForSaveFailure(in: model)
            undo.endUndoGrouping()
            #expect(!model.manualIssueRequiresReapply(for: replacement))
            #expect(try Recipe.decodeStrict(Data(contentsOf: journal)).heldManual == originalEdit)
            try Self.setWritable(true, at: journals)

            if flushFirst {
                let releaseRevision = try #require(model.releasedHeldEdits[url]?.revision)
                try await model.flushManualSaves()
                let flushed = try Recipe.decodeStrict(Data(contentsOf: journal))
                #expect(flushed.manual == nil && flushed.heldManual == nil)
                #expect(flushed.editRevision == releaseRevision)
                #expect(model.releasedHeldEdits[url] == nil)
            }
            try #require(undo.canUndo)
            undo.undo()
            try await model.flushManualSaves()
            #expect(model.heldManualEdits[url] == originalEdit)
            let undone = try Recipe.decodeStrict(Data(contentsOf: journal))
            #expect(undone.manual == nil && undone.heldManual == originalEdit)

            try #require(undo.canRedo)
            undo.redo()
            try await model.flushManualSaves()
            #expect(!model.manualIssueRequiresReapply(for: replacement))
            let redone = try Recipe.decodeStrict(Data(contentsOf: journal))
            #expect(redone.manual == nil && redone.heldManual == nil)
        }
    }

    private static func replaceAfterSavingRemoval(in fixture: AutoDecisionStateTests.Fixture, model: RollModel,
                                                  gate: MeasurementGate) async throws -> (Frame, ManualEdit) {
        let frames = try #require(model.roll?.frames), original = frames[0]
        gate.openAll(frames)
        _ = try #require(await model.settledDecision())
        let (_, recipe) = try await saveRemoval(on: original, in: model)
        let edit = try #require(recipe.manual)
        try fixture.replace(0)
        try #require(model.forgetChangedSources())
        let replacement = try #require(model.roll?.frames.first { $0.url == original.url })
        _ = try #require(await model.settledDecision())
        try await model.flushManualSaves()
        try #require(model.heldManualEdits[replacement.url] == edit)
        return (replacement, edit)
    }

    private static func replacementJournal(for frame: Frame, in model: RollModel) throws -> (URL, URL) {
        let sha = try SourceDigests.shared.digest(of: frame.url).sha256
        let lineage = try #require(model.manualLineages[frame.url])
        let journal = RecipeWriter.journalURL(sha256: sha, lineage: lineage, library: model.recipeLibrary)
        let directory = journal.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return (directory, journal)
    }

    private nonisolated static func setWritable(_ writable: Bool, at directory: URL) throws {
        try FileManager.default.setAttributes([.posixPermissions: writable ? 0o755 : 0o555], ofItemAtPath: directory.path)
    }

    private static func waitForSaveFailure(in model: RollModel) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while !model.manualSaveFailed, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        try #require(model.manualSaveFailed)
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

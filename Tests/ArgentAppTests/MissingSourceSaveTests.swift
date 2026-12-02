import ArgentCore
@testable import ArgentRoll
import Foundation
import Testing
@testable import ArgentApp

@MainActor @Suite(.serialized) struct MissingSourceSaveTests {
    @Test(arguments: [false, true])
    func aMissingRawKeepsItsSavedEditAndDoesNotBlockASurvivingFrame(saveQueued: Bool) async throws {
        try await AutoDecisionStateTests.withRoll { fixture in
            let model = fixture.model(), gate = MeasurementGate()
            try await AutoDecisionStateTests.open(fixture, in: model, through: gate)
            defer { AutoDecisionStateTests.close(model, gate) }
            let frames = try #require(model.roll?.frames), removed = frames[0], survivor = frames[1]
            gate.openAll(frames)
            _ = try #require(await model.settledDecision())
            let edit = try await saveEdit(for: removed, in: model)
            _ = try await saveEdit(for: survivor, in: model)
            let sidecar = RecipeStore.besideRaw(removed.url)
            let saved = try Data(contentsOf: sidecar)

            if saveQueued { model.saveManualFrame(removed) }
            try FileManager.default.removeItem(at: removed.url)
            #expect(model.forgetChangedSources())
            #expect(model.heldManualEdits[removed.url] == edit)
            await model.manualSaveTasks[removed.url]?.value
            let revision = model.editRevision
            model.retryManualSave()
            #expect(model.editRevision == revision)

            model.controls.ratedAt = .oneStopOver
            model.chooseDestination(fixture.folder.appendingPathComponent("Export"))
            let jobs = FlagStateTests.capture(model)
            await FlagStateTests.develop(model) { model.developFrame(survivor) }
            #expect(jobs.runs.map { $0.map(\.frame.url) } == [[survivor.url]])
            #expect(model.manualSaveFailed == false)
            #expect(try await RecipeWriter.shared.load(for: survivor, library: model.recipeLibrary)?.roll.ratedAt == .oneStopOver)
            #expect(try Data(contentsOf: sidecar) == saved)

            model.askAboutUnsavedAdjustments = { _ in
                Issue.record("Opening the surviving roll should not present a save warning")
                return .keep
            }
            await model.open(fixture.roll)
            if let restore = model.manualRestoreTask { await restore.value }
            #expect(model.roll?.frames.count == frames.count - 1)
        }
    }

    @Test func aPendingWriteWaitsForItsRawWithoutBlockingTheRoll() async throws {
        try await AutoDecisionStateTests.withRoll { fixture in
            let model = fixture.model(), gate = MeasurementGate()
            try await AutoDecisionStateTests.open(fixture, in: model, through: gate)
            defer { AutoDecisionStateTests.close(model, gate) }
            let frame = try #require(model.roll?.frames.first)
            let edit = try await saveEdit(for: frame, in: model)
            let journal = RecipeWriter.journalURL(sha256: edit.baseline.sourceSHA256, lineage: "locked", library: model.recipeLibrary)
            let directory = journal.deletingLastPathComponent()
            try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: directory.path)
            defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.path) }
            model.manualEdits[frame.url]?.adjustments = try ManualAdjustments(exposureEV: 1)
            model.saveManualFrame(frame)
            await model.manualSaveTasks[frame.url]?.value
            try #require(model.manualSaveFailed)

            let raw = try Data(contentsOf: frame.url)
            try FileManager.default.removeItem(at: frame.url)
            #expect(model.forgetChangedSources())
            try await model.flushManualSaves()
            #expect(model.manualSaveFailed == false)

            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.path)
            try raw.write(to: frame.url)
            let persisted = try await RecipeWriter.shared.flush(library: model.recipeLibrary)
            #expect(persisted[frame.url]?.manual?.adjustments.exposureEV == 1)
        }
    }

    @Test(arguments: [false, true])
    func quittingWarnsAboutAnUnsavedEditOnAMissingRaw(afterSwitch: Bool) async throws {
        try await AutoDecisionStateTests.withRoll { fixture in
            let model = fixture.model(), gate = MeasurementGate()
            try await AutoDecisionStateTests.open(fixture, in: model, through: gate)
            defer { AutoDecisionStateTests.close(model, gate) }
            let frame = try #require(model.roll?.frames.first)
            let edit = try await saveEdit(for: frame, in: model)
            let journal = RecipeWriter.journalURL(sha256: edit.baseline.sourceSHA256, lineage: "locked", library: model.recipeLibrary)
            let directory = journal.deletingLastPathComponent()
            try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: directory.path)
            defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.path) }
            model.manualEdits[frame.url]?.adjustments = try ManualAdjustments(exposureEV: 1)
            model.saveManualFrame(frame)
            await model.manualSaveTasks[frame.url]?.value
            try #require(model.manualSaveFailed)

            let raw = try Data(contentsOf: frame.url)
            try FileManager.default.removeItem(at: frame.url)
            #expect(model.forgetChangedSources())
            try await model.flushManualSaves()

            var warnings: [String] = []
            model.askAboutUnsavedAdjustments = { unsaved in
                warnings.append(unsaved.discard)
                return .keep
            }
            if afterSwitch {
                await model.open(fixture.roll)
                #expect(model.roll?.frames.contains(frame) == false)
                #expect(warnings.isEmpty)
            }
            model.isQuitting = true
            #expect(await model.saveAdjustmentsForQuit() == false)
            #expect(warnings == ["Quit Without Saving"])
            #expect(model.isQuitting == false)
            try await model.flushManualSaves()

            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.path)
            try raw.write(to: frame.url)
            model.isQuitting = true
            #expect(await model.saveAdjustmentsForQuit())
            #expect(warnings == ["Quit Without Saving"])
            #expect(try await RecipeWriter.shared.load(for: frame, library: model.recipeLibrary)?.manual?.adjustments.exposureEV == 1)
        }
    }

    @Test func quittingDoesNotWarnWhenTheMissingRawAlreadyHasItsLatestEdit() async throws {
        try await AutoDecisionStateTests.withRoll { fixture in
            let model = fixture.model(), gate = MeasurementGate()
            try await AutoDecisionStateTests.open(fixture, in: model, through: gate)
            defer { AutoDecisionStateTests.close(model, gate) }
            let frame = try #require(model.roll?.frames.first)
            let edit = try await saveEdit(for: frame, in: model)
            let journal = RecipeWriter.journalURL(sha256: edit.baseline.sourceSHA256, lineage: "locked", library: model.recipeLibrary)
            let directory = journal.deletingLastPathComponent()
            try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: directory.path)
            defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.path) }
            model.saveManualFrame(frame)
            await model.manualSaveTasks[frame.url]?.value
            try #require(model.manualSaveFailed)

            try FileManager.default.removeItem(at: frame.url)
            try await model.flushManualSaves()
            model.askAboutUnsavedAdjustments = { _ in
                Issue.record("The current adjustments were saved before the RAW disappeared")
                return .keep
            }
            #expect(await model.saveAdjustmentsForQuit())
            await RecipeWriter.shared.discardPending(for: [frame], library: model.recipeLibrary)
        }
    }

    @Test func rollChoicesPreserveTheMissingRawsJournalWhenAnUntouchedCopyRemains() async throws {
        try await AutoDecisionStateTests.withRoll { fixture in
            let files = FileManager.default
            let originalURL = fixture.raw(0), copyURL = fixture.raw(1)
            try files.removeItem(at: copyURL)
            try files.copyItem(at: originalURL, to: copyURL)
            for index in AutoDecisionStateTests.names.indices.dropFirst(2) {
                try files.removeItem(at: fixture.raw(index))
            }

            let model = fixture.model(), gate = MeasurementGate()
            try await AutoDecisionStateTests.open(fixture, in: model, through: gate)
            defer { AutoDecisionStateTests.close(model, gate) }
            let frames = try #require(model.roll?.frames)
            let original = try #require(frames.first { $0.url.lastPathComponent == originalURL.lastPathComponent })
            let copy = try #require(frames.first { $0.url.lastPathComponent == copyURL.lastPathComponent })
            let faults = MaskWriteFaults.shared
            faults.inject(.sidecarBesideRaw, library: model.recipeLibrary)
            defer { faults.clear(library: model.recipeLibrary) }

            let edit = try await saveEdit(for: original, in: model)
            try #require(!files.fileExists(atPath: RecipeStore.besideRaw(original.url).path))
            let recipe = try #require(model.manualRecipes[original.url])
            let lineage = try #require(recipe.editLineage)
            let journal = RecipeWriter.journalURL(sha256: edit.baseline.sourceSHA256, lineage: lineage, library: model.recipeLibrary)
            let saved = try Data(contentsOf: journal)
            let moved = fixture.folder.appendingPathComponent(original.url.lastPathComponent)
            try files.moveItem(at: original.url, to: moved)
            #expect(model.forgetChangedSources())

            model.controls.labBalance = .warm
            try await model.flushManualSaves()
            #expect(try Data(contentsOf: journal) == saved)

            try files.moveItem(at: moved, to: original.url)
            #expect(try await RecipeWriter.shared.load(for: original, library: model.recipeLibrary)?.manual == edit)
            #expect(try await RecipeWriter.shared.load(for: copy, library: model.recipeLibrary) == nil)
        }
    }

    @Test(arguments: [false, true])
    func rollChoicesSurviveReopeningWithoutASurvivingRecipe(refreshFirst: Bool) async throws {
        try await AutoDecisionStateTests.withRoll { fixture in
            let model = fixture.model(), gate = MeasurementGate()
            let unreadableSidecar = RecipeStore.besideRaw(fixture.raw(1))
            let unreadable = Data("unreadable recipe".utf8)
            try unreadable.write(to: unreadableSidecar)
            try await AutoDecisionStateTests.open(fixture, in: model, through: gate)
            defer { AutoDecisionStateTests.close(model, gate) }
            let frames = try #require(model.roll?.frames)
            let removed = frames[0], survivor = frames[2]
            let survivorSidecar = RecipeStore.besideRaw(survivor.url)
            let files = FileManager.default

            model.controls.labBalance = .cool
            try await model.flushManualSaves()
            #expect(!files.fileExists(atPath: survivorSidecar.path))
            _ = try await saveEdit(for: removed, in: model)
            try files.removeItem(at: removed.url)
            if refreshFirst {
                #expect(model.forgetChangedSources())
                try await model.flushManualSaves()
                #expect(!files.fileExists(atPath: survivorSidecar.path))
            }

            model.controls.ratedAt = .oneStopOver
            model.controls.labBalance = .warm
            try await model.flushManualSaves()
            #expect(model.controls.ratedAt == .oneStopOver)
            #expect(model.controls.labBalance == .warm)
            #expect(try Data(contentsOf: unreadableSidecar) == unreadable)
            #expect(try await RecipeWriter.shared.load(for: survivor, library: model.recipeLibrary) == nil)

            await model.open(fixture.roll)
            if let restore = model.manualRestoreTask { await restore.value }
            #expect(model.controls == RollControls(ratedAt: .oneStopOver, labBalance: .warm))
            #expect(model.roll?.frames.contains(removed) == false)
        }
    }

    @Test func rollFilmChoicesAreRefusedWhileAnotherRollIsOpening() async throws {
        try await AutoDecisionStateTests.withRoll { fixture in
            try AutoDecisionStateTests.writeToyStock("other", in: fixture.stocks)
            let model = fixture.model(), gate = MeasurementGate()
            try await AutoDecisionStateTests.open(fixture, in: model, through: gate)
            defer { AutoDecisionStateTests.close(model, gate) }
            let frame = try #require(model.roll?.frames.first)
            _ = try await saveEdit(for: frame, in: model)
            let controls = model.controls, stock = model.stockIndex
            let otherStock = try #require(model.stockNames.indices.first { $0 != stock })
            let next = fixture.folder.appendingPathComponent("Next", isDirectory: true)
            try FileManager.default.createDirectory(at: next, withIntermediateDirectories: true)
            try writeSequenceHeader(next.appendingPathComponent("NEXT.ARW"), captured: AutoDecisionStateTests.captured(0), tail: Data())

            let flagWrite = AsyncStream<Void>.makeStream()
            defer { flagWrite.continuation.finish() }
            model.flagSave = Task { for await _ in flagWrite.stream {} }
            let opening = Task { await model.open(next) }
            let deadline = ContinuousClock.now + .seconds(10)
            while !model.isScanning, ContinuousClock.now < deadline { await Task.yield() }
            try #require(model.isScanning)
            model.controls.ratedAt = .oneStopOver
            model.controls.labBalance = .warm
            model.selectStock(otherStock)
            #expect(model.controls == controls)
            #expect(model.stockIndex == stock)
            flagWrite.continuation.finish()
            await opening.value
            #expect(model.roll?.folder == next)

            await model.open(fixture.roll)
            if let restore = model.manualRestoreTask { await restore.value }
            #expect(model.controls == controls && model.stockIndex == stock)
        }
    }

    private func saveEdit(for frame: Frame, in model: RollModel) async throws -> ManualEdit {
        let source = try SourceDigests.shared.digest(of: frame.url)
        let stock = try #require(model.currentStock)
        let baseline = AutomaticBaseline(sourceSHA256: source.sha256, stockID: stock.id, stockDigest: stock.digest,
            controls: .init(), aim: PrintAim(), analysisVersion: ExposureAnalysis.currentVersion,
            baseRender: Recipe.Render(settings: DevelopSettings(), grain: .off))
        let edit = ManualEdit(adjustments: try ManualAdjustments(exposureEV: 0.5), baseline: baseline)
        model.manualEdits[frame.url] = edit
        model.saveManualFrame(frame)
        try await model.flushManualSaves()
        #expect(try await RecipeWriter.shared.load(for: frame, library: model.recipeLibrary)?.manual == edit)
        return edit
    }
}

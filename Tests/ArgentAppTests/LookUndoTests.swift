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
            #expect(model.rollLookChangeCount == 0)

            model.selectStock(index)
            #expect(model.frameControls(frame).stock == alternate && model.currentStock?.id == start)
            #expect(undo.undoActionName == "Stock")
            #expect(model.rollLookChangeCount == 0)
            let controls = RollControls(ratedAt: .oneStopOver, labBalance: .cool)
            let result = try model.setRollLook(for: fixture.roll, stockID: alternate, controls: controls)
            #expect(result == .saved)
            #expect(model.frameControls(frame).stock == alternate && model.currentStock?.id == alternate)
            #expect(model.controls == controls && undo.undoCount == 2)
            #expect(model.rollLook.controls == controls && model.rollLookChangeCount == 1)
            undo.undo()
            #expect(model.shownFrame == frame && model.frameControls(frame).stock == alternate)
            #expect(model.currentStock?.id == start && model.controls == RollControls())
            #expect(model.rollLook.controls == RollControls() && model.rollLookChangeCount == 2)
            undo.undo()
            #expect(!model.hasOwnStock(frame) && model.stock(for: frame)?.id == start)
            undo.redo()
            undo.redo()
            #expect(model.frameControls(frame).stock == alternate && model.currentStock?.id == alternate)
            #expect(model.controls == controls && !undo.canRedo)
            #expect(model.rollLook.controls == controls && model.rollLookChangeCount == 3)

            model.showRoll()
            model.selectStock(index)
            #expect(undo.undoCount == 2 && model.rollLookChangeCount == 3)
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

    @Test func aFailedPristineLookSaveStaysPendingUntilQuitCanWriteIt() async throws {
        try await AutoDecisionStateTests.withRoll { fixture in
            let model = fixture.model(), gate = MeasurementGate()
            try await AutoDecisionStateTests.open(fixture, in: model, through: gate)
            defer { AutoDecisionStateTests.close(model, gate) }
            let blocked = fixture.library.appendingPathComponent("Roll Looks")
            try FileManager.default.createDirectory(at: fixture.library, withIntermediateDirectories: true)
            try Data().write(to: blocked)
            let look = RollControls(ratedAt: .oneStopOver)
            let result = try model.setRollLook(for: fixture.roll, controls: look)
            guard case .saveFailed = result else {
                Issue.record("Expected a save failure")
                return
            }
            #expect(model.controls == look)

            var prompts = 0
            model.askAboutUnsavedAdjustments = { _ in prompts += 1; return .keep }
            #expect(await model.saveAdjustmentsForQuit() == false)
            #expect(prompts == 1)
            try FileManager.default.removeItem(at: blocked)
            #expect(await model.saveAdjustmentsForQuit())
            #expect(prompts == 1)

            let reopened = fixture.model(), next = MeasurementGate()
            try await AutoDecisionStateTests.open(fixture, in: reopened, through: next)
            defer { AutoDecisionStateTests.close(reopened, next) }
            #expect(reopened.controls == look)
        }
    }

    @Test func aSameValueLookRequestReportsHowThePendingSaveEnded() async throws {
        try await AutoDecisionStateTests.withRoll { fixture in
            let model = fixture.model(), gate = MeasurementGate()
            try await AutoDecisionStateTests.open(fixture, in: model, through: gate)
            defer { AutoDecisionStateTests.close(model, gate) }
            let undo = UndoManager()
            model.manualUndoManager = undo
            let blocked = fixture.library.appendingPathComponent("Roll Looks")
            try FileManager.default.createDirectory(at: fixture.library, withIntermediateDirectories: true)
            try Data().write(to: blocked)
            let look = RollControls(labBalance: .warm)
            let first = try model.setRollLook(for: fixture.roll, controls: look)
            guard case .saveFailed = first else {
                Issue.record("Expected a save failure")
                return
            }
            #expect(try model.setRollLook(for: fixture.roll, controls: look) == first)
            try FileManager.default.removeItem(at: blocked)
            #expect(try model.setRollLook(for: fixture.roll, controls: look) == .saved)
            #expect(try model.setRollLook(for: fixture.roll, controls: look) == .unchanged)
            #expect(undo.undoCount == 1)
            #expect(SavedRollLook.read(from: SavedRollLook.file(for: fixture.roll, library: fixture.library))?.look.controls == look)
        }
    }

    @Test func aSavedLookFollowsTheFolderWhenItsOldPathIsReused() async throws {
        try await AutoDecisionStateTests.withRoll { fixture in
            let model = fixture.model(), gate = MeasurementGate()
            try await AutoDecisionStateTests.open(fixture, in: model, through: gate)
            let firstLook = RollControls(ratedAt: .oneStopUnder)
            try model.setRollLook(for: fixture.roll, controls: firstLook)
            AutoDecisionStateTests.close(model, gate)

            let renamed = fixture.folder.appendingPathComponent("Renamed Roll", isDirectory: true)
            try FileManager.default.moveItem(at: fixture.roll, to: renamed)
            try FileManager.default.createDirectory(at: fixture.roll, withIntermediateDirectories: true)
            let copied = renamed.appendingPathComponent(fixture.raw(0).lastPathComponent)
            try FileManager.default.copyItem(at: copied, to: fixture.raw(0))

            let replacement = fixture.model(), replacementGate = MeasurementGate()
            try await AutoDecisionStateTests.open(fixture, in: replacement, through: replacementGate)
            defer { AutoDecisionStateTests.close(replacement, replacementGate) }
            #expect(replacement.controls == RollControls())
            try replacement.setRollLook(for: fixture.roll, controls: RollControls(labBalance: .warm))

            let reopened = fixture.model(), next = MeasurementGate()
            reopened.measureFrame = { await next.measure($0) }
            await reopened.open(renamed)
            defer { AutoDecisionStateTests.close(reopened, next) }
            await reopened.manualRestoreTask?.value
            #expect(reopened.controls == firstLook)
        }
    }

    @Test func aRenameWithoutVolumeIdentityReopensFromTheRecipes() async throws {
        try await AutoDecisionStateTests.withRoll { fixture in
            let model = fixture.model(), gate = MeasurementGate()
            try await AutoDecisionStateTests.open(fixture, in: model, through: gate)
            let kept = RollControls(ratedAt: .oneStopUnder, labBalance: .warm)
            let original = try #require(model.selectedFrame)
            let halation = model.output.halation == 125 ? 126 : 125
            model.setHalation(halation, for: original)
            model.controls = kept
            try await model.flushManualSaves()
            let written = try #require(RecipeStore.read(for: original, library: fixture.library))
            #expect(written.roll == kept && written.frame.halation == halation)
            AutoDecisionStateTests.close(model, gate)

            let stable = SavedRollLook.file(for: fixture.roll, library: fixture.library)
            let fallback = SavedRollLook.file(for: fixture.roll, library: fixture.library, resources: nil)
            if stable != fallback { try FileManager.default.moveItem(at: stable, to: fallback) }
            #expect(SavedRollLook.read(from: fallback)?.look.controls == kept)
            let renamed = fixture.folder.appendingPathComponent("Renamed Roll", isDirectory: true)
            try FileManager.default.moveItem(at: fixture.roll, to: renamed)
            let renamedFallback = SavedRollLook.file(for: renamed, library: fixture.library, resources: nil)
            #expect(fallback != renamedFallback && SavedRollLook.read(from: renamedFallback) == nil)
            #expect(SavedRollLook.read(from: SavedRollLook.file(for: renamed, library: fixture.library)) == nil)

            let reopened = fixture.model(), next = MeasurementGate()
            reopened.measureFrame = { await next.measure($0) }
            await reopened.open(renamed)
            defer { AutoDecisionStateTests.close(reopened, next) }
            await reopened.manualRestoreTask?.value
            let frame = try #require(reopened.roll?.frames.first { $0.url.lastPathComponent == original.url.lastPathComponent })
            #expect(reopened.controls == kept && reopened.frameControls(frame) == written.frame)
            print("recipe fallback stock=\(reopened.currentStock?.id ?? "nil") rating=\(reopened.controls.ratedAt.rawValue) balance=\(reopened.controls.labBalance.rawValue) halation=\(reopened.frameControls(frame).halation ?? -1)")
        }
    }

    @Test(arguments: [false, true])
    func aRollReopensWithItsNewerLocalLook(recipeIsNewer: Bool) async throws {
        try await AutoDecisionStateTests.withRoll { fixture in
            let model = fixture.model(), gate = MeasurementGate()
            try await AutoDecisionStateTests.open(fixture, in: model, through: gate)
            defer { AutoDecisionStateTests.close(model, gate) }
            let frame = try #require(model.selectedFrame)
            let stock = try #require(model.currentStock)
            let original = RollControls(ratedAt: .oneStopUnder)
            try model.setRollLook(for: fixture.roll, controls: original)

            let recipeLook = RollControls(labBalance: .cool)
            var recipe = Recipe(frame: frame, byteCount: RecipeStore.byteCount(of: frame.url),
                                stock: stock, stockDigest: stock.digest, roll: recipeLook, own: FrameControls(),
                                editRevision: recipeIsNewer ? model.editRevision + 1 : model.editRevision - 1)
            recipe.raw.sha256 = try SourceDigests.shared.digest(of: frame.url).sha256
            try recipe.encoded().write(to: RecipeStore.besideRaw(frame.url))

            let reopened = fixture.model(), next = MeasurementGate()
            try await AutoDecisionStateTests.open(fixture, in: reopened, through: next)
            defer { AutoDecisionStateTests.close(reopened, next) }
            #expect(reopened.controls == (recipeIsNewer ? recipeLook : original))
        }
    }

    @Test(arguments: [false, true])
    func aSavedLookSurvivesAnUnrevisionedOrArrivingRecipe(arriving: Bool) async throws {
        try await AutoDecisionStateTests.withRoll { fixture in
            let model = fixture.model(), gate = MeasurementGate()
            try await AutoDecisionStateTests.open(fixture, in: model, through: gate)
            let frames = try #require(model.roll?.frames)
            let first = try #require(frames.first)
            let stock = try #require(model.currentStock)
            let original = RollControls(ratedAt: .oneStopOver)
            try model.setRollLook(for: fixture.roll, controls: original)
            AutoDecisionStateTests.close(model, gate)

            let fileManager = FileManager.default
            let raw: URL
            if arriving {
                let source = fixture.folder.appendingPathComponent("Other Roll", isDirectory: true)
                try fileManager.createDirectory(at: source, withIntermediateDirectories: true)
                raw = source.appendingPathComponent(first.url.lastPathComponent)
                try fileManager.copyItem(at: first.url, to: raw)
                for frame in frames { try fileManager.removeItem(at: frame.url) }
            } else {
                raw = first.url
            }
            let frame = Frame(id: 0, url: raw, info: first.info)
            var recipe = Recipe(frame: frame, byteCount: RecipeStore.byteCount(of: raw),
                                stock: stock, stockDigest: stock.digest, roll: RollControls(labBalance: .cool),
                                own: FrameControls(), editRevision: arriving ? model.editRevision + 1 : nil)
            recipe.raw.sha256 = try SourceDigests.shared.digest(of: raw).sha256
            recipe.editDate = Date().addingTimeInterval(1)
            try recipe.encoded().write(to: RecipeStore.besideRaw(raw))
            if arriving {
                let destination = fixture.roll.appendingPathComponent(raw.lastPathComponent)
                try #require(FrameFiles.move([raw], into: fixture.roll) == [.moved(destination)])
            }

            let reopened = fixture.model(), next = MeasurementGate()
            try await AutoDecisionStateTests.open(fixture, in: reopened, through: next)
            defer { AutoDecisionStateTests.close(reopened, next) }
            #expect(reopened.controls == original)
        }
    }

    @Test func aNewerArrivalCannotLendItsRevisionToAnOlderResidentLook() async throws {
        try await AutoDecisionStateTests.withRoll { fixture in
            try AutoDecisionStateTests.writeToyStock("alternate", in: fixture.stocks)
            let model = fixture.model(), gate = MeasurementGate()
            try await AutoDecisionStateTests.open(fixture, in: model, through: gate)
            let frames = try #require(model.roll?.frames)
            let resident = try #require(frames.first)
            let arrivingStock = try #require(model.installedStocks.first { $0.id == "toy" })
            let saved = RollControls(ratedAt: .oneStopOver, labBalance: .warm)
            let recipeLook = RollControls(labBalance: .cool)
            try model.setRollLook(for: fixture.roll, stockID: "alternate", controls: saved)
            let revision = model.editRevision
            AutoDecisionStateTests.close(model, gate)

            let source = fixture.folder.appendingPathComponent("Other Roll", isDirectory: true)
            try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
            let moved = source.appendingPathComponent("Arrival.ARW")
            let second = try #require(frames.dropFirst().first)
            try FileManager.default.copyItem(at: second.url, to: moved)
            let arrival = Frame(id: second.id, url: moved, info: second.info)
            for (frame, recipeRevision) in [(resident, revision - 1), (arrival, revision + 1)] {
                var recipe = Recipe(frame: frame, byteCount: RecipeStore.byteCount(of: frame.url),
                                    stock: arrivingStock, stockDigest: arrivingStock.digest, roll: recipeLook,
                                    own: FrameControls(), editRevision: recipeRevision)
                recipe.raw.sha256 = try SourceDigests.read(frame.url).sha256
                try recipe.encoded().write(to: RecipeStore.besideRaw(frame.url))
            }
            let destination = fixture.roll.appendingPathComponent(moved.lastPathComponent)
            try #require(FrameFiles.move([moved], into: fixture.roll) == [.moved(destination)])

            let reopened = fixture.model(), next = MeasurementGate()
            try await AutoDecisionStateTests.open(fixture, in: reopened, through: next)
            defer { AutoDecisionStateTests.close(reopened, next) }
            let arrived = try #require(reopened.roll?.frames.first { $0.url.canonicalPath == destination.canonicalPath })
            #expect(reopened.currentStock?.id == "alternate" && reopened.controls == saved)
            #expect(reopened.rollLookChangeCount == 0)
            #expect(reopened.stock(for: arrived)?.id == "toy")
            #expect(reopened.controls(for: arrived).labBalance == .cool)
        }
    }

    @Test func aNewerSidecarForAReplacedRawCannotReplaceTheSavedLook() async throws {
        try await AutoDecisionStateTests.withRoll { fixture in
            try AutoDecisionStateTests.writeToyStock("alternate", in: fixture.stocks)
            let model = fixture.model(), gate = MeasurementGate()
            try await AutoDecisionStateTests.open(fixture, in: model, through: gate)
            let frame = try #require(model.selectedFrame)
            let stock = try #require(model.installedStocks.first { $0.id == "toy" })
            let original = RollControls(labBalance: .warm)
            try model.setRollLook(for: fixture.roll, stockID: "alternate", controls: original)
            let savedRevision = model.editRevision
            AutoDecisionStateTests.close(model, gate)

            var raw = try Data(contentsOf: frame.url)
            var recipe = Recipe(frame: frame, byteCount: raw.count, stock: stock, stockDigest: stock.digest,
                                roll: RollControls(labBalance: .cool), own: FrameControls(), editRevision: savedRevision + 1)
            recipe.raw.sha256 = try SourceDigests.shared.digest(of: frame.url).sha256
            let sidecar = RecipeStore.besideRaw(frame.url)
            try recipe.encoded().write(to: sidecar)
            raw[raw.index(before: raw.endIndex)] ^= 1
            try raw.write(to: frame.url, options: .atomic)
            try #require(SourceDigests.shared.known(frame.url) == nil)

            let reopened = fixture.model(), next = MeasurementGate()
            try await AutoDecisionStateTests.open(fixture, in: reopened, through: next)
            #expect(reopened.controls == original && reopened.currentStock?.id == "alternate")
            #expect(reopened.rollLookChangeCount == 0)
            AutoDecisionStateTests.close(reopened, next)

            try FileManager.default.removeItem(at: sidecar)
            let afterRemoval = fixture.model(), last = MeasurementGate()
            try await AutoDecisionStateTests.open(fixture, in: afterRemoval, through: last)
            defer { AutoDecisionStateTests.close(afterRemoval, last) }
            #expect(afterRemoval.controls == original && afterRemoval.currentStock?.id == "alternate")
        }
    }

    enum RestoreExit: CaseIterable {
        case interrupted, quit, anotherRoll
    }

    @Test(arguments: RestoreExit.allCases)
    func earlyLookSavesOnlyWhenRestoreFinishes(_ exit: RestoreExit) async throws {
        try await AutoDecisionStateTests.withRoll { fixture in
            let frame = try await seedOlderLookAndNewerRecipe(fixture)
            let file = SavedRollLook.file(for: fixture.roll, library: fixture.library)
            let sidecar = RecipeStore.besideRaw(frame.url)
            let oldLook = try Data(contentsOf: file), oldRecipe = try Data(contentsOf: sidecar)
            var model: RollModel? = fixture.model()
            let gate = MeasurementGate()
            await startLookRestore(fixture, in: try #require(model), through: gate)
            let restore = try #require(model?.manualRestoreTask)
            model?.controls.labBalance = .auto
            if exit == .interrupted { model?.setHalation(141, for: frame) }
            #expect(model?.isRestoringManual == true && model?.controls.labBalance == .auto)
            #expect(try Data(contentsOf: file) == oldLook)
            #expect(try Data(contentsOf: sidecar) == oldRecipe)

            switch exit {
            case .interrupted:
                if let model {
                    AutoDecisionStateTests.close(model, gate)
                    fixture.made.models.removeAll { $0 === model }
                }
                model = nil
                await restore.value
                #expect(try Data(contentsOf: file) == oldLook)
                #expect(try Data(contentsOf: sidecar) == oldRecipe)

                let reopened = fixture.model(), next = MeasurementGate()
                try await AutoDecisionStateTests.open(fixture, in: reopened, through: next)
                defer { AutoDecisionStateTests.close(reopened, next) }
                #expect(reopened.currentStock?.id == "toy" && reopened.controls.ratedAt == .oneStopOver)
                #expect(reopened.controls.labBalance == .cool && reopened.frameControls(frame).halation == 125)
                reopened.controls.labBalance = .warm
                try await reopened.flushManualSaves()
                let recipe = try Recipe.decodeStrict(Data(contentsOf: sidecar))
                #expect(recipe.stock.id == "toy" && recipe.roll.ratedAt == .oneStopOver)
                #expect(recipe.roll.labBalance == .warm && recipe.frame.halation == 125)
            case .quit:
                let live = try #require(model)
                defer { AutoDecisionStateTests.close(live, gate) }
                live.isQuitting = true
                #expect(await live.saveAdjustmentsForQuit())
            case .anotherRoll:
                let live = try #require(model)
                defer { AutoDecisionStateTests.close(live, gate) }
                let other = fixture.folder.appendingPathComponent("Other roll", isDirectory: true)
                try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
                try FileManager.default.copyItem(at: frame.url, to: other.appendingPathComponent(frame.url.lastPathComponent))
                await live.open(other)
                #expect(live.roll?.folder.canonicalPath == other.canonicalPath)
                await live.manualRestoreTask?.value
            }
            if exit != .interrupted {
                let saved = try #require(SavedRollLook.read(from: file)?.look)
                #expect(saved.stockID == "toy" && saved.controls.ratedAt == .oneStopOver && saved.controls.labBalance == .auto)
            }
        }
    }

    @Test(arguments: [false, true])
    func reselectingAVisibleRollFieldKeepsItThroughRestore(stock: Bool) async throws {
        try await AutoDecisionStateTests.withRoll { fixture in
            _ = try await seedOlderLookAndNewerRecipe(fixture)
            let model = fixture.model(), gate = MeasurementGate()
            await startLookRestore(fixture, in: model, through: gate)
            defer { AutoDecisionStateTests.close(model, gate) }
            let restore = try #require(model.manualRestoreTask)
            let undo = UndoManager()
            model.manualUndoManager = undo
            try #require(model.isRestoringManual && model.currentStock?.id == "alternate" && model.controls.labBalance == .warm)
            if stock { model.selectStock(model.stockIndex) } else { model.setRollLabBalance(.warm) }
            #expect(undo.undoCount == 1)
            await restore.value
            #expect(model.currentStock?.id == (stock ? "alternate" : "toy"))
            #expect(model.controls.ratedAt == .oneStopOver && model.controls.labBalance == (stock ? .cool : .warm))
            try #require(undo.canUndo)
            undo.undo()
            #expect(model.currentStock?.id == "toy" && model.controls.ratedAt == .oneStopOver && model.controls.labBalance == .cool)
            undo.redo()
            #expect(model.currentStock?.id == (stock ? "alternate" : "toy") && model.controls.labBalance == (stock ? .cool : .warm))
            if stock { model.selectStock(model.stockIndex) } else { model.setRollLabBalance(.warm) }
            #expect(undo.undoCount == 1)
            try await model.flushManualSaves()
        }
    }

    @Test(arguments: [false, true])
    func earlyFrameHalationMergesWithVerifiedJournalOverrides(undoBeforeRestore: Bool) async throws {
        try await AutoDecisionStateTests.withRoll { fixture in
            let verified = FrameControls(labBalance: .cool, halation: 125)
            let frames = try await seedFrameJournals(fixture, own: verified)
            let editedURL = try #require(frames.first?.url)
            let untouchedURL = try #require(frames.dropFirst().first?.url)
            let editedSidecar = RecipeStore.besideRaw(editedURL)
            try FileManager.default.removeItem(at: editedSidecar)
            let untouchedSidecar = RecipeStore.besideRaw(untouchedURL)
            var stale = try Recipe.decodeStrict(Data(contentsOf: untouchedSidecar))
            stale.frame = FrameControls(labBalance: .warm)
            stale.editRevision = try #require(stale.editRevision) - 1
            try stale.encoded().write(to: untouchedSidecar, options: .atomic)

            let model = fixture.model(), gate = MeasurementGate()
            await startLookRestore(fixture, in: model, through: gate)
            defer { AutoDecisionStateTests.close(model, gate) }
            let restore = try #require(model.manualRestoreTask)
            let frame = try #require(model.roll?.frames.first { $0.url == editedURL })
            let other = try #require(model.roll?.frames.first { $0.url == untouchedURL })
            try #require(model.isRestoringManual && model.frameControls(frame).isEmpty)
            try #require(model.frameControls(other).labBalance != .cool)
            model.setRollLabBalance(.warm)
            let undo = UndoManager()
            model.manualUndoManager = undo
            let newHalation = model.output.halation == 147 ? 148 : 147
            model.beginHalationAdjusting(for: frame)
            model.moveHalation(newHalation, for: frame)
            model.endHalationAdjusting()
            #expect(model.isRestoringManual && model.frameControls(frame).halation == newHalation && undo.undoCount == 1)
            if undoBeforeRestore { undo.undo() }

            await restore.value
            var edited = verified
            edited.halation = newHalation
            if !undoBeforeRestore {
                #expect(model.frameControls(frame) == edited)
                undo.undo()
            }
            #expect(model.frameControls(frame) == verified)
            #expect(model.frameControls(other) == verified)
            #expect(undo.canRedo)
            undo.redo()
            #expect(model.frameControls(frame) == edited)
            try await model.flushManualSaves()
            #expect(try await RecipeWriter.shared.load(for: frame, library: fixture.library)?.frame == edited)
            #expect(try await RecipeWriter.shared.load(for: other, library: fixture.library)?.frame == verified)
        }
    }

    @Test func switchingRollsSavesAFrameOnlyChangeMadeDuringRestore() async throws {
        try await AutoDecisionStateTests.withRoll { fixture in
            let verified = FrameControls(labBalance: .cool, halation: 125)
            let frames = try await seedFrameJournals(fixture, own: verified)
            let original = try #require(frames.first)
            let other = fixture.folder.appendingPathComponent("Other roll", isDirectory: true)
            try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
            try writeSequenceHeader(other.appendingPathComponent("OTHER.ARW"), captured: "2026:10:22 09:30:00",
                                    tail: Data(UUID().uuidString.utf8))

            let model = fixture.model(), gate = MeasurementGate()
            await startLookRestore(fixture, in: model, through: gate)
            defer { AutoDecisionStateTests.close(model, gate) }
            let frame = try #require(model.roll?.frames.first { $0.url == original.url })
            try #require(model.isRestoringManual)
            let newHalation = model.output.halation == 147 ? 148 : 147
            model.setHalation(newHalation, for: frame)
            #expect(model.isRestoringManual && model.frameControls(frame).halation == newHalation)
            await model.open(other)
            #expect(model.roll?.folder.canonicalPath == other.canonicalPath)
            await model.manualRestoreTask?.value
            var expected = verified
            expected.halation = newHalation
            #expect(try await RecipeWriter.shared.load(for: frame, library: fixture.library)?.frame == expected)

            let reopened = fixture.model(), next = MeasurementGate()
            try await AutoDecisionStateTests.open(fixture, in: reopened, through: next)
            defer { AutoDecisionStateTests.close(reopened, next) }
            let reopenedFrame = try #require(reopened.roll?.frames.first { $0.url == original.url })
            #expect(reopened.frameControls(reopenedFrame) == expected)
        }
    }

    private func seedFrameJournals(_ fixture: AutoDecisionStateTests.Fixture, own: FrameControls) async throws -> [Frame] {
        let model = fixture.model(), gate = MeasurementGate()
        try await AutoDecisionStateTests.open(fixture, in: model, through: gate)
        defer { AutoDecisionStateTests.close(model, gate) }
        let frames = try #require(model.roll?.frames)
        let stock = try #require(model.currentStock)
        for frame in frames.prefix(2) {
            var recipe = Recipe(frame: frame, byteCount: RecipeStore.byteCount(of: frame.url),
                                stock: stock, stockDigest: stock.digest, roll: RollControls(),
                                own: own, editRevision: model.editRevision + 10)
            recipe.raw.sha256 = try SourceDigests.read(frame.url).sha256
            _ = try await RecipeWriter.shared.commit(recipe: recipe, for: frame, library: fixture.library)
        }
        return frames
    }

    private func seedOlderLookAndNewerRecipe(_ fixture: AutoDecisionStateTests.Fixture) async throws -> Frame {
        try AutoDecisionStateTests.writeToyStock("alternate", in: fixture.stocks)
        let model = fixture.model(), gate = MeasurementGate()
        try await AutoDecisionStateTests.open(fixture, in: model, through: gate)
        defer { AutoDecisionStateTests.close(model, gate) }
        let frame = try #require(model.selectedFrame)
        let newerStock = try #require(model.installedStocks.first { $0.id == "toy" })
        try model.setRollLook(for: fixture.roll, stockID: "alternate", controls: RollControls(labBalance: .warm))
        var recipe = Recipe(frame: frame, byteCount: RecipeStore.byteCount(of: frame.url),
                            stock: newerStock, stockDigest: newerStock.digest,
                            roll: RollControls(ratedAt: .oneStopOver, labBalance: .cool), own: FrameControls(halation: 125),
                            editRevision: model.editRevision + 1)
        recipe.raw.sha256 = try SourceDigests.read(frame.url).sha256
        try recipe.encoded().write(to: RecipeStore.besideRaw(frame.url))
        return frame
    }

    private func startLookRestore(_ fixture: AutoDecisionStateTests.Fixture, in model: RollModel, through gate: MeasurementGate) async {
        for (index, name) in AutoDecisionStateTests.names.enumerated() {
            gate.analyses[name] = AutoDecisionStateTests.analysis(index)
        }
        model.measureFrame = { await gate.measure($0) }
        await model.open(fixture.roll)
    }

    enum EarlyLookEdit: String, CaseIterable {
        case stock = "Stock"
        case rating = "Rated at"
        case balance = "Lab balance"
        case halation = "Halation"
        case filter = "Lens filter"
        case grade = "Paper grade"
    }

    @Test(arguments: EarlyLookEdit.allCases)
    func anEarlyLookEditChangesOnlyItsFieldAfterRestore(_ edit: EarlyLookEdit) async throws {
        try await editLookDuringRestore(edit, undoWhileRestoring: false)
    }

    @Test func anEarlyUndoAndRedoKeepTheRestoredLookAsTheirStartingPoint() async throws {
        try await editLookDuringRestore(.balance, undoWhileRestoring: true)
    }

    private func editLookDuringRestore(_ edit: EarlyLookEdit, undoWhileRestoring: Bool) async throws {
        let stored = UserDefaults.standard.data(forKey: "outputSettings")
        defer { UserDefaults.standard.set(stored, forKey: "outputSettings") }
        try await AutoDecisionStateTests.withRoll { fixture in
            try AutoDecisionStateTests.writeToyStock("alternate", in: fixture.stocks)
            try AutoDecisionStateTests.writeToyStock("third", in: fixture.stocks)
            let model = fixture.model(), gate = MeasurementGate()
            try await AutoDecisionStateTests.open(fixture, in: model, through: gate)
            let frame = try #require(model.selectedFrame)
            let stock = try #require(model.installedStocks.first { $0.id == "toy" })
            let old = RollControls(labBalance: .warm)
            try #require(try model.setRollLook(for: fixture.roll, stockID: "alternate", controls: old) == .saved)
            let revision = model.editRevision + 1
            AutoDecisionStateTests.close(model, gate)

            let winner = RollControls(ratedAt: .oneStopOver, labBalance: .cool, monochromeFilter: .yellow, paperGrade: .soft)
            var recipe = Recipe(frame: frame, byteCount: RecipeStore.byteCount(of: frame.url),
                                stock: stock, stockDigest: stock.digest, roll: winner, own: FrameControls(),
                                editRevision: revision)
            recipe.raw.sha256 = try SourceDigests.read(frame.url).sha256
            try recipe.encoded().write(to: RecipeStore.besideRaw(frame.url))

            let reopened = fixture.model(), next = MeasurementGate()
            for (index, name) in AutoDecisionStateTests.names.enumerated() {
                next.analyses[name] = AutoDecisionStateTests.analysis(index)
            }
            reopened.measureFrame = { await next.measure($0) }
            await reopened.open(fixture.roll)
            defer { AutoDecisionStateTests.close(reopened, next) }
            let restore = try #require(reopened.manualRestoreTask)
            try #require(reopened.isRestoringManual && reopened.currentStock?.id == "alternate" && reopened.controls == old)
            let undo = UndoManager()
            reopened.manualUndoManager = undo
            let startHalation = reopened.output.halation
            var immediate = old
            var expected = winner, expectedStock = stock.id, expectedHalation = startHalation
            if undoWhileRestoring {
                expected.ratedAt = .oneStopUnder
                immediate.ratedAt = expected.ratedAt
                reopened.controls.ratedAt = expected.ratedAt
            }
            switch edit {
            case .stock:
                expectedStock = "third"
                let index = try #require(reopened.installedStocks.firstIndex { $0.id == expectedStock })
                reopened.selectStock(index)
            case .rating:
                expected.ratedAt = .oneStopUnder
                immediate.ratedAt = expected.ratedAt
                reopened.controls.ratedAt = expected.ratedAt
            case .balance:
                expected.labBalance = .auto
                immediate.labBalance = expected.labBalance
                reopened.controls.labBalance = expected.labBalance
            case .halation:
                expectedHalation = startHalation == 143 ? 144 : 143
                reopened.beginHalationAdjusting(for: nil)
                reopened.moveHalation(expectedHalation, for: nil)
                reopened.endHalationAdjusting()
            case .filter:
                expected.monochromeFilter = .red
                immediate.monochromeFilter = expected.monochromeFilter
                reopened.controls.monochromeFilter = expected.monochromeFilter
            case .grade:
                expected.paperGrade = .hard
                immediate.paperGrade = expected.paperGrade
                reopened.controls.paperGrade = expected.paperGrade
            }
            #expect(reopened.isRestoringManual && reopened.controls == immediate)
            #expect(reopened.currentStock?.id == (edit == .stock ? expectedStock : "alternate"))
            #expect(reopened.output.halation == expectedHalation)
            let stepCount = undoWhileRestoring ? 2 : 1
            #expect(undo.undoCount == stepCount && undo.undoActionName == edit.rawValue)
            if undoWhileRestoring {
                undo.undo()
                undo.undo()
                #expect(reopened.isRestoringManual && reopened.controls == old)
            }
            let secondDrag = edit == .halation ? expectedHalation + 1 : nil
            if let secondDrag {
                reopened.beginHalationAdjusting(for: nil)
                reopened.moveHalation(secondDrag, for: nil)
            }
            await restore.value
            if undoWhileRestoring {
                #expect(reopened.currentStock?.id == stock.id && reopened.controls == winner)
                #expect(!undo.canUndo && undo.redoActionName == "Rated at")
                undo.redo()
                #expect(reopened.controls.ratedAt == expected.ratedAt && reopened.controls.labBalance == winner.labBalance)
                undo.redo()
            }
            #expect(reopened.currentStock?.id == expectedStock)
            #expect(reopened.controls == expected && reopened.output.halation == expectedHalation)
            #expect(undo.undoCount == stepCount && undo.undoActionName == edit.rawValue)
            if let secondDrag {
                #expect(reopened.printedHalation?.value == secondDrag)
                reopened.endHalationAdjusting()
                #expect(reopened.output.halation == secondDrag && undo.undoCount == 2)
                undo.undo()
                #expect(reopened.output.halation == expectedHalation)
            }
            undo.undo()
            if undoWhileRestoring {
                #expect(reopened.controls.ratedAt == expected.ratedAt && reopened.controls.labBalance == winner.labBalance)
                undo.undo()
            }
            #expect(reopened.currentStock?.id == stock.id && reopened.controls == winner)
            #expect(reopened.output.halation == startHalation && !undo.canUndo)
            if undoWhileRestoring { undo.redo() }
            undo.redo()
            #expect(reopened.currentStock?.id == expectedStock)
            #expect(reopened.controls == expected && reopened.output.halation == expectedHalation)
            if let secondDrag {
                undo.redo()
                #expect(reopened.output.halation == secondDrag)
            }
            #expect(!undo.canRedo)
            try await reopened.flushManualSaves()
        }
    }

    @Test func aQueuedLightPasteKeepsTheFinishedHalationDragInItsOwnUndoStep() async throws {
        try await AutoDecisionStateTests.withRoll { fixture in
            let stock = fixture.stocks.appendingPathComponent("toy").appendingPathComponent(Stock.manifestName)
            var manifest = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: stock)) as? [String: Any])
            manifest["halation"] = ["strength": 0.015, "greenShare": 0.25, "radiusMicrometres": 180]
            try JSONSerialization.data(withJSONObject: manifest).write(to: stock)

            let model = fixture.model(), gate = MeasurementGate()
            try await AutoDecisionStateTests.open(fixture, in: model, through: gate)
            defer { AutoDecisionStateTests.close(model, gate) }
            let frames = try #require(model.roll?.frames)
            let source = try #require(frames.first)
            let target = try #require(frames.dropFirst().first)
            gate.openAll(frames)
            await model.prepareManualAdjustments(for: source)
            model.startFromOriginal(for: source)
            model.beginLightAdjusting(for: source)
            model.moveLight(.light(.exposure), to: 0.75, for: source)
            model.endLightAdjusting(for: source)
            try #require(model.manualAdjustments(for: source).exposureEV == 0.75)
            model.copyAdjustments(from: source)
            model.selection = target.id
            model.openFrame()

            let undo = UndoManager()
            model.manualUndoManager = undo
            let oldHalation = model.frameControls(target).halation
            let halation = model.output.halation == 143 ? 144 : 143
            let (waiting, release) = AsyncStream<Void>.makeStream()
            defer { release.finish() }
            model.pasteTask = Task {
                for await _ in waiting { break }
                return nil
            }
            model.pasteAdjustments(to: target, parts: .light)
            let paste = try #require(model.pasteTask)
            model.beginHalationAdjusting(for: target)
            model.moveHalation(halation, for: target)
            #expect(model.printedHalation?.value == halation && model.frameControls(target).halation == oldHalation)
            release.finish()
            let report = try #require(await paste.value)
            let deadline = ContinuousClock.now + .seconds(2)
            while undo.groupingLevel != 0, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(5))
            }
            try #require(undo.groupingLevel == 0)
            #expect(report.pasted == [target.url])
            #expect(model.manualAdjustments(for: target).exposureEV == 0.75)
            #expect(model.frameControls(target).halation == halation)
            #expect(undo.undoCount == 2 && undo.undoActionName == "Paste Adjustments")

            undo.undo()
            #expect(model.manualAdjustments(for: target).exposureEV == 0)
            #expect(model.frameControls(target).halation == halation)
            #expect(undo.undoActionName == "Halation")
            undo.undo()
            #expect(model.frameControls(target).halation == oldHalation && !undo.canUndo)
            undo.redo()
            #expect(model.frameControls(target).halation == halation)
            #expect(model.manualAdjustments(for: target).exposureEV == 0)
            undo.redo()
            #expect(model.manualAdjustments(for: target).exposureEV == 0.75 && !undo.canRedo)
            try await model.flushManualSaves()
        }
    }

    @Test(arguments: [false, true])
    func aRollLookChangeAndAReleasedHalationDragHaveSeparateHistory(frameDrag: Bool) async throws {
        try await AutoDecisionStateTests.withRoll { fixture in
            let model = fixture.model(), gate = MeasurementGate()
            try await AutoDecisionStateTests.open(fixture, in: model, through: gate)
            defer { AutoDecisionStateTests.close(model, gate) }
            let frame = try #require(model.roll?.frames.first)
            let target = frameDrag ? frame : nil
            let oldHalation = model.output.halation
            let halation = oldHalation == 143 ? 144 : 143
            let undo = UndoManager()
            model.manualUndoManager = undo

            model.beginHalationAdjusting(for: target)
            model.moveHalation(halation, for: target)
            model.controls.labBalance = .warm
            #expect(model.printedHalation?.value == halation && undo.undoActionName == "Lab balance")
            model.endHalationAdjusting()
            #expect(undo.undoCount == 2 && undo.undoActionName == "Halation")
            #expect(model.halation(for: frame) == halation)
            undo.undo()
            #expect(model.halation(for: frame) == oldHalation && model.controls.labBalance == .warm)
            #expect(undo.undoActionName == "Lab balance")
            undo.undo()
            #expect(model.controls.labBalance == .auto && !undo.canUndo)
            try await model.flushManualSaves()
        }
    }

    @Test func aNewerLocalRecipeLookStaysAfterItsFrameMovesOut() async throws {
        try await AutoDecisionStateTests.withRoll { fixture in
            try AutoDecisionStateTests.writeToyStock("alternate", in: fixture.stocks)
            let first = fixture.model(), firstGate = MeasurementGate()
            try await AutoDecisionStateTests.open(fixture, in: first, through: firstGate)
            let frame = try #require(first.roll?.frames.first)
            let original = RollControls(ratedAt: .oneStopOver, labBalance: .warm)
            try first.setRollLook(for: fixture.roll, stockID: "alternate", controls: original)
            let oldRevision = first.editRevision
            let stock = try #require(first.installedStocks.first { $0.id == "toy" })
            AutoDecisionStateTests.close(first, firstGate)

            let newer = RollControls(labBalance: .cool)
            var recipe = Recipe(frame: frame, byteCount: RecipeStore.byteCount(of: frame.url),
                                stock: stock, stockDigest: stock.digest, roll: newer, own: FrameControls(),
                                editRevision: oldRevision + 1)
            recipe.raw.sha256 = try SourceDigests.shared.digest(of: frame.url).sha256
            try recipe.encoded().write(to: RecipeStore.besideRaw(frame.url))
            let raw = try Data(contentsOf: frame.url)
            try raw.write(to: frame.url, options: .atomic)
            try #require(SourceDigests.shared.known(frame.url) == nil)

            let second = fixture.model(), secondGate = MeasurementGate()
            try await AutoDecisionStateTests.open(fixture, in: second, through: secondGate)
            try #require(second.controls == newer && second.currentStock?.id == stock.id)
            #expect(second.rollLookChangeCount == 1)
            AutoDecisionStateTests.close(second, secondGate)

            let other = fixture.folder.appendingPathComponent("Other roll", isDirectory: true)
            try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
            let destination = other.appendingPathComponent(frame.url.lastPathComponent)
            try #require(FrameFiles.move([frame.url], into: other) == [.moved(destination)])
            try #require(FileManager.default.fileExists(atPath: RecipeStore.besideRaw(destination).path))

            let third = fixture.model(), thirdGate = MeasurementGate()
            try await AutoDecisionStateTests.open(fixture, in: third, through: thirdGate)
            defer { AutoDecisionStateTests.close(third, thirdGate) }
            let remaining = try #require(third.roll?.frames)
            try #require(!remaining.isEmpty && remaining.allSatisfy { RecipeStore.read(for: $0, library: fixture.library) == nil })
            #expect(third.controls == newer && third.currentStock?.id == stock.id)
            #expect(third.rollLookChangeCount == 0)
        }
    }

    @Test func aNewFrameGrainEditReplacesTheRedoOfSameAsRoll() async throws {
        try await AutoDecisionStateTests.withRoll { fixture in
            let model = fixture.model(), gate = MeasurementGate()
            try await AutoDecisionStateTests.open(fixture, in: model, through: gate)
            defer { AutoDecisionStateTests.close(model, gate) }
            let frame = try #require(model.selectedFrame)
            let undo = UndoManager()
            model.manualUndoManager = undo

            model.setRatedAt(.oneStopUnder, for: frame)
            model.clearOverrides(for: frame)
            undo.undo()
            #expect(undo.canRedo)
            let grain: OutputSettings.Grain = model.output.grain == .off ? .natural : .off
            model.setGrain(grain, for: frame)
            #expect(!undo.canRedo && undo.undoActionName == "Grain")
            #expect(model.frameControls(frame).grain == grain && model.frameControls(frame).ratedAt == .oneStopUnder)
            try await model.flushManualSaves()
        }
    }
}

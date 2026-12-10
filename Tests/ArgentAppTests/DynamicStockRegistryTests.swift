import ArgentCore
import ArgentRoll
import Foundation
import Observation
import Testing
@testable import ArgentApp

@MainActor @Suite(.serialized) struct DynamicStockRegistryTests {
    private static func makeCustomStock(id: String, displayName: String, boxSpeed: Float = 400,
                                        characterLine: String? = nil) -> Stock {
        Stock(
            id: id,
            displayName: displayName,
            status: "custom",
            boxSpeed: boxSpeed,
            densityRange: 3.0,
            exposurePerUnit: SIMD3<Float>(repeating: 1),
            negative: LUT3D.identity(size: 5),
            print: LUT3D.identity(size: 5),
            origin: .userBuilt,
            characterLine: characterLine
        )
    }

    private static func makeModel(fixture: AutoDecisionStateTests.Fixture, userStocks: URL) -> RollModel {
        let model = RollModel(
            bookmarks: BookmarkStore(file: fixture.folder.appendingPathComponent("bookmarks.json"), securityScoped: false),
            stocksDirectory: fixture.stocks,
            userStocksDirectory: userStocks,
            decisions: AutoDecisionStore(library: fixture.library),
            flagStore: FlagStore(library: fixture.library),
            recipeLibrary: fixture.library,
            previewCache: fixture.folder.appendingPathComponent("Linear Previews"),
            digestsFile: nil,
            presetStore: PresetStore(folder: fixture.folder.appendingPathComponent("Presets", isDirectory: true))
        )
        fixture.made.models.append(model)
        return model
    }

    /// The Stock Builder is one session while it is open, whichever way it was asked for, and nothing of it is left once it
    /// closes: a stock that was changed asks before it is discarded.
    @Test func theBuilderIsOneSessionUntilItCloses() async throws {
        try await AutoDecisionStateTests.withRoll { fixture in
            let userStocks = fixture.folder.appendingPathComponent("UserStocks", isDirectory: true)
            let model = Self.makeModel(fixture: fixture, userStocks: userStocks)
            await model.open(fixture.roll)
            #expect(model.stockBuilderSession == nil && model.activeStockBuilder == nil)

            model.showStockBuilder()
            let session = try #require(model.stockBuilderSession)
            #expect(session.id == model.stockBuilder?.id && model.isSheetShown && model.menuState.isShowingStockBuilder)
            #expect(session.title == "New stock" && session.shownName == "New stock")
            #expect(!session.isChanged && !session.canSave && session.saveObstacle != nil)
            session.name = "  Harbour Dusk "
            #expect(session.canSave && session.isChanged && session.shownName == "Harbour Dusk")

            // Closing a stock that was changed asks first, and Discard leaves nothing.
            session.close()
            #expect(session.isAskingToDiscard && model.stockBuilderSession === session)
            session.discard()
            #expect(model.stockBuilderSession == nil && model.stockBuilder == nil && !model.isSheetShown)

            // A recipe the presets' sheet hands on opens the same builder, and closing it clears what was handed on.
            let handed = StockBuilderPresentation(name: "Baked", frame: nil)
            model.presetPresentation = .builder(handed)
            let second = try #require(model.stockBuilderSession)
            #expect(second.id == handed.id && second.name == "Baked" && model.activeStockBuilder?.id == handed.id)
            #expect(second.frame == nil && second.position == nil && !second.canStep(by: 1))
            second.close()
            #expect(model.stockBuilderSession == nil && model.presetPresentation == nil)
        }
    }

    /// What the builder's panel says of a recipe and does to it: a section's summary and reset, the base's own speed, grain
    /// and halation, and a monochrome base's channel mix.
    @Test func theBuildersSectionsSummariseAndReset() async throws {
        try await AutoDecisionStateTests.withRoll { fixture in
            let userStocks = fixture.folder.appendingPathComponent("UserStocks", isDirectory: true)
            let model = Self.makeModel(fixture: fixture, userStocks: userStocks)
            await model.open(fixture.roll)
            model.showStockBuilder()
            let session = try #require(model.stockBuilderSession)
            #expect(session.sections == [.tone, .color, .grain, .halation])
            #expect(session.summary(of: .tone) == "No changes" && session.summary(of: .grain) == "None"
                    && session.summary(of: .halation) == "Off")

            session.set(.contrast, to: 50)
            #expect(session.recipe.contrast == 2 && session.value(of: .contrast) == 50)
            #expect(session.summary(of: .tone) == "Contrast +50" && session.changeCount(in: .tone) == 1)
            session.set(.shadowToe, to: 20)
            #expect(session.summary(of: .tone) == "2 changes")
            session.reset(.tone)
            #expect(session.summary(of: .tone) == "No changes" && session.recipe.contrast == 1 && session.recipe.shadowToe == 0)

            session.set(.splitHue(.shadows), to: 240)
            // A hue with no strength colours nothing.
            #expect(session.changeCount(in: .color) == 0)
            session.set(.splitStrength(.shadows), to: 40)
            session.set(.mixerHue(.green), to: -25)
            #expect(session.changeCount(in: .color) == 3 && session.summary(of: .color) == "3 changes")
            session.set(.mixerHue(.green), to: 0)
            #expect(session.recipe.colorShift[.green] == nil)
            session.reset(.color)
            #expect(session.changeCount(in: .color) == 0 && session.recipe.splitTone == CustomStockSpec().splitTone)

            session.recipe.halation.enabled = true
            #expect(session.summary(of: .halation) == "On" && session.changeCount(in: .halation) == 1)
            session.recipe.grain.preset = .medium
            #expect(session.summary(of: .grain) == "Medium")
            session.set(.grainStrength, to: 150)
            #expect(session.recipe.grain.strength == 1.5 && session.summary(of: .grain) == "Strength 150")

            // Another base brings its own speed, grain and halation; a monochrome one a channel mix that never goes dark.
            let toy = try #require(session.baseChoices.first)
            session.changeBase(.derived(stockID: toy.id))
            #expect(session.baseTitle == toy.displayName && session.recipe.boxSpeed == toy.boxSpeed && !session.isBaseMissing)
            #expect(session.recipe.grain == CustomStockSpec(derivedFrom: toy).grain && !session.recipe.halation.enabled)
            session.changeBase(.monochrome)
            #expect(session.isMonochrome && session.sections.last == .monochrome)
            for channel in 0..<3 { session.set(.monochromeMix(channel), to: 0) }
            #expect((session.recipe.monochromeMixer?.sum() ?? 0) > 0)
            session.openSection = .monochrome
            session.changeBase(.neutral)
            #expect(!session.isMonochrome && session.recipe.monochromeMixer == nil && session.openSection == .tone)

            session.resetAll()
            #expect(!session.isChanged && session.recipe == session.presentation.spec)
        }
    }

    /// The Box speed menu holds every speed a box carries over the range a recipe may have, in thirds of a stop, and a recipe's
    /// own where it is none of them.
    @Test func theBoxSpeedMenuHoldsEverySpeedABoxCarries() async throws {
        try await AutoDecisionStateTests.withRoll { fixture in
            let userStocks = fixture.folder.appendingPathComponent("UserStocks", isDirectory: true)
            let model = Self.makeModel(fixture: fixture, userStocks: userStocks)
            await model.open(fixture.roll)
            model.showStockBuilder()
            let session = try #require(model.stockBuilderSession)
            let speeds = StockBuilderSession.boxSpeeds
            #expect(speeds.first == 50 && speeds.last == 3200 && speeds == speeds.sorted() && Set(speeds).count == speeds.count)
            // Each a third of a stop from the last, as a box's speeds are rounded.
            for (slower, faster) in zip(speeds, speeds.dropFirst()) {
                #expect(abs(log2(faster / slower) - 1.0 / 3) < 0.06)
            }
            for common: Float in [50, 100, 125, 160, 200, 250, 400, 500, 800, 1600, 3200] { #expect(speeds.contains(common)) }
            #expect(session.boxSpeeds == speeds)
            // A speed of the recipe's own, a base's or one typed before the menu, is kept and offered in its place.
            session.recipe.boxSpeed = 75
            #expect(session.boxSpeeds.count == speeds.count + 1 && session.boxSpeeds == session.boxSpeeds.sorted())
            #expect(session.boxSpeeds.contains(75))

            // Custom takes any whole speed a recipe may have, and a text that is none changes nothing.
            #expect(session.setBoxSpeed(typed: " 90 ") && session.recipe.boxSpeed == 90 && session.boxSpeeds.contains(90))
            #expect(session.setBoxSpeed(typed: "ISO 3000") && session.recipe.boxSpeed == 3000)
            for refused in ["", "ISO", "49", "3201", "9999999999999999999999", "64.5", "-100", "fast", "1 00"] {
                #expect(!session.setBoxSpeed(typed: refused) && session.recipe.boxSpeed == 3000, "\(refused)")
            }
            #expect(StockBuilderSession.boxSpeed(typed: "50") == 50 && StockBuilderSession.boxSpeed(typed: "iso3200") == 3200)
            // Digits of another script are the same speed.
            #expect(StockBuilderSession.boxSpeed(typed: "٦٤") == 64)
            // One of the menu's own speeds, typed, is that speed and no extra choice.
            #expect(session.setBoxSpeed(typed: "125") && session.boxSpeeds == speeds)
        }
    }

    /// A speed left in the Custom field is for the recipe it was typed for. Another base and Reset end it even where they leave
    /// the speed as it was, so a text the field refused does not go on holding Save; and Escape, wherever the keyboard is, puts
    /// the menu back before it closes the builder.
    @Test func aSpeedBeingTypedEndsWithItsRecipeAndAtEscape() async throws {
        try await AutoDecisionStateTests.withRoll { fixture in
            let userStocks = fixture.folder.appendingPathComponent("UserStocks", isDirectory: true)
            let model = Self.makeModel(fixture: fixture, userStocks: userStocks)
            await model.open(fixture.roll)
            model.showStockBuilder()
            let session = try #require(model.stockBuilderSession)
            session.name = "Draft"

            // Neutral and Monochrome are both ISO 400.
            session.isEnteringBoxSpeed = true
            session.changeBase(.monochrome)
            #expect(session.recipe.boxSpeed == 400 && !session.isEnteringBoxSpeed)
            // The base it already has changes nothing, and ends nothing.
            session.isEnteringBoxSpeed = true
            session.changeBase(.monochrome)
            #expect(session.isEnteringBoxSpeed)
            session.resetAll()
            #expect(session.recipe.boxSpeed == 400 && !session.isEnteringBoxSpeed)

            // Escape leaves the field first, and the builder at the next: at once, for a stock nothing was done to.
            session.isEnteringBoxSpeed = true
            session.escape()
            #expect(!session.isEnteringBoxSpeed && model.stockBuilderSession === session && !session.isAskingToDiscard)
            session.escape()
            #expect(model.stockBuilderSession == nil)
        }
    }

    /// Save reads what is still being typed in a row (`ValueEntryCommit`). A row that refused its text holds that save, and the
    /// next one asked for is made.
    @Test(.timeLimit(.minutes(1))) func aSaveARowRefusedWaitsToBeAskedForAgain() async throws {
        try await AutoDecisionStateTests.withRoll { fixture in
            let userStocks = fixture.folder.appendingPathComponent("UserStocks", isDirectory: true)
            let model = Self.makeModel(fixture: fixture, userStocks: userStocks)
            await model.open(fixture.roll)
            model.showStockBuilder()
            let session = try #require(model.stockBuilderSession)
            session.name = "Held"
            session.set(.contrast, to: 50)

            session.prepareToSave()
            session.holdSave()
            session.save()
            #expect(!session.isSaving && model.stockBuilderSession === session)

            session.prepareToSave()
            session.save()
            #expect(session.isSaving)
            for _ in 0..<1_000 where model.stockBuilderSession != nil { try await Task.sleep(for: .milliseconds(20)) }
            #expect(model.stockBuilderSession == nil && session.saveError == nil)
            let saved = try #require(model.films?.stocks.first { $0.displayName == "Held" })
            let recipe = try JSONDecoder().decode(CustomStockSpec.self, from: #require(UserStockStore(folder: userStocks).specData(for: saved.id)))
            #expect(recipe.contrast == 2)
        }
    }

    @Test func builderBakesFrameAndReopensSavedSpec() async throws {
        try await AutoDecisionStateTests.withRoll { fixture in
            try AutoDecisionStateTests.writeToyStock("argent-neutral", in: fixture.stocks)
            let userStocks = fixture.folder.appendingPathComponent("UserStocks", isDirectory: true)
            let model = Self.makeModel(fixture: fixture, userStocks: userStocks)
            await model.open(fixture.roll)
            // A frame's look can be baked once the roll's edits are restored (`canApplyLookPreset`).
            if let restoration = model.manualRestoreTask { await restoration.value }
            let frame = try #require(model.roll?.frames.first)
            model.manualLoaded.insert(frame.url)
            let base = try #require(model.stock(for: frame))

            model.showStockBuilder()
            #expect(model.stockBuilder?.spec.base == .neutral)
            #expect(!model.canBakeFrameAsStock(frame))
            model.stockBuilder = nil
            model.bakeFrameAsStock(frame)
            let request = try #require(model.stockBuilder)
            #expect(request.frame == frame)
            #expect(request.spec.base == .derived(stockID: base.id))
            #expect(request.spec.frameLook != nil)
            #expect(model.isSheetShown)
            model.stockBuilder = nil

            let stock = try CustomStockCompiler.compile(request.spec, id: "user-builder", name: "Builder", base: base, size: 17)
            try UserStockStore(folder: userStocks).install(stock, specData: JSONEncoder().encode(request.spec))
            model.reloadUserStocks()
            let saved = try #require(model.films?.stocks.first { $0.id == stock.id })
            model.editCustomStock(saved)
            #expect(model.stockBuilder?.stockID == saved.id)
            #expect(model.stockBuilder?.name == "Builder")
            #expect(model.stockBuilder?.spec == request.spec)
        }
    }

    @Test func bakedStockLeavesAutomaticPrintAimToTheFrame() async throws {
        try await AutoDecisionStateTests.withRoll { fixture in
            let model = Self.makeModel(fixture: fixture, userStocks: fixture.folder.appendingPathComponent("UserStocks"))
            await model.open(fixture.roll)
            if let restoration = model.manualRestoreTask { await restoration.value }
            let frame = try #require(model.roll?.frames.first)
            let stock = try #require(model.stock(for: frame))
            let index = model.stockIndex(for: frame)
            model.manualLoaded.insert(frame.url)
            let measured = PrintAim(level: 1, cast: SIMD3(-0.2, 0, 0.2))

            model.controls.labBalance = .neutral
            model.printAims[frame.url] = measured
            let neutral = model.controls(for: frame)
            let expected = neutral.settings(for: stock, level: measured.level).labBalance
            #expect(expected != neutral.settings(for: stock).labBalance)
            model.bakeFrameAsStock(frame)
            let spec = try #require(model.stockBuilder?.spec)
            #expect(spec.frameLook?.labBalance == .zero)
            let baked = try CustomStockCompiler.compile(spec, id: "user-test", name: "Baked", base: stock, size: 17)
            let live = neutral.settings(for: baked, level: measured.level)
            #expect(live.labBalance == expected)
            let dye = SIMD3<Float>(repeating: stock.negative.encoding.encode(0.36))
            let offset = live.printOffset(for: baked)
            let actual = baked.print.sample(encoded: dye + offset)
            let original = stock.print.sample(encoded: dye + offset)
            #expect(abs(actual.x - original.x) < 0.0001)
            model.stockBuilder = nil

            model.controls.labBalance = .auto
            model.printAims[frame.url] = measured
            #expect(model.settings(for: frame, stock: index).labBalance != expected)
            model.bakeFrameAsStock(frame)
            #expect(model.stockBuilder?.spec.frameLook?.labBalance == .zero)
            model.stockBuilder = nil

            model.controls.labBalance = .warm
            model.controls.ratedAt = .oneStopOver
            let warm = model.controls(for: frame)
            let pinned = PrintAim(level: -0.5, cast: measured.cast)
            let baseline = AutomaticBaseline(sourceSHA256: "test", stockID: stock.id, stockDigest: model.stockDigests[index],
                                             controls: warm, aim: pinned, analysisVersion: ExposureAnalysis.currentVersion,
                                             baseRender: Recipe.Render(settings: warm.settings(for: stock, aim: pinned), grain: .off))
            model.manualEdits[frame.url] = ManualEdit(adjustments: try ManualAdjustments(exposureEV: 0.25), baseline: baseline)
            model.bakeFrameAsStock(frame)
            #expect(model.stockBuilder?.spec.frameLook?.labBalance == warm.settings(for: stock).labBalance)
            #expect(model.stockBuilder?.spec.frameLook?.manual.adjustments.exposureEV == 0.25)
            model.stockBuilder = nil

            let frameBalance = PrintBalance(warmth: 60, magenta: -15)
            model.manualEdits[frame.url] = ManualEdit(adjustments: try ManualAdjustments(exposureEV: 0.25, balance: frameBalance),
                                                      baseline: baseline)
            model.bakeFrameAsStock(frame)
            let bakedWithBalance = try #require(model.stockBuilder?.spec.frameLook?.labBalance)
            let expectedWithBalance = warm.settings(for: stock).labBalance + frameBalance.paperStops
            #expect(abs(bakedWithBalance.x - expectedWithBalance.x) < 1e-5
                    && abs(bakedWithBalance.y - expectedWithBalance.y) < 1e-5
                    && abs(bakedWithBalance.z - expectedWithBalance.z) < 1e-5)
        }
    }

    @Test func derivedTungstenPreviewMatchesNeutralDevelopmentCalibration() async throws {
        try await AutoDecisionStateTests.withRoll { fixture in
            let tungsten = Stock(id: "kodak-vision3-500t", displayName: "Tungsten 500", status: "synthetic",
                                 boxSpeed: 500, densityRange: 2.0, exposurePerUnit: SIMD3(repeating: 0.85),
                                 negative: LUT3D.identity(size: 5), print: LUT3D.identity(size: 5),
                                 captureIlluminantKelvin: 3200)
            try tungsten.write(to: fixture.stocks.appendingPathComponent(tungsten.id))
            let userStocks = fixture.folder.appendingPathComponent("UserStocks", isDirectory: true)
            let model = Self.makeModel(fixture: fixture, userStocks: userStocks)
            await model.open(fixture.roll)
            if let restoration = model.manualRestoreTask { await restoration.value }
            let frame = try #require(model.roll?.frames.first)
            model.printAims[frame.url] = PrintAim(level: 0.8, cast: SIMD3(0.5, 0, -0.5), indoorBalance: 0.8)
            model.controls.labBalance = .warm
            model.controls.ratedAt = .oneStopOver

            let recipe = CustomStockSpec(derivedFrom: tungsten)
            let compiled = try CustomStockCompiler.compile(recipe, id: "user-500t-custom", name: "500T Custom",
                                                           base: tungsten, size: 17)
            let presentation = StockBuilderPresentation(name: "500T Custom", spec: recipe, frame: frame)
            let session = StockBuilderSession(model: model, store: UserStockStore(folder: userStocks),
                                              presentation: presentation)
            let preview = try session.previewSettings(for: frame, stock: compiled, recipe: recipe)
            let neutral = RollControls(labBalance: .neutral).settings(for: compiled)
            #expect(preview.labBalance == neutral.labBalance)
            #expect(preview.labBalance != .zero)
            #expect(preview.ratedAt == nil)

            let daylightBase = try #require(model.installedStocks.first { $0.id == "toy" })
            let daylightRecipe = CustomStockSpec(derivedFrom: daylightBase)
            let daylightCompiled = try CustomStockCompiler.compile(daylightRecipe, id: "user-daylight", name: "Daylight",
                                                                   base: daylightBase, size: 17)
            let daylightPreview = try session.previewSettings(for: frame, stock: daylightCompiled, recipe: daylightRecipe)
            #expect(daylightPreview.labBalance == .zero)
        }
    }

    @Test func bakedStockPreviewMatchesAppliedBrightnessForFreshAndSavedEdits() async throws {
        try await AutoDecisionStateTests.withRoll { fixture in
            var negative = LUT3D.identity(size: 5)
            negative.values = negative.values.map { $0 * $0 }
            let nonlinear = Stock(id: "toy", displayName: "Toy", status: "synthetic", boxSpeed: 400,
                                  densityRange: 2.5, exposurePerUnit: SIMD3(repeating: 0.8),
                                  negative: negative, print: .identity(size: 2))
            try nonlinear.write(to: fixture.stocks.appendingPathComponent("toy"))
            let model = Self.makeModel(fixture: fixture, userStocks: fixture.folder.appendingPathComponent("UserStocks"))
            // The frame's aim is the one given it below. A measurement arriving, which the fixture's raw fails, makes the
            // aims again from the roll's measurements and drops it (`refreshAims`), so none arrives here.
            model.measureFrame = { _ in .stopped }
            await model.open(fixture.roll)
            if let restoration = model.manualRestoreTask { await restoration.value }
            model.selection = 0
            let frame = try #require(model.selectedFrame)
            let base = try #require(model.stock(for: frame))
            let store = try #require(model.userStockStore)
            let aim = PrintAim(level: 1)
            model.controls.labBalance = .neutral
            model.controls.ratedAt = .oneStopOver
            model.printAims[frame.url] = aim
            model.manualLoaded.insert(frame.url)
            let controls = model.controls(for: frame)
            let baseline = AutomaticBaseline(sourceSHA256: "test", stockID: base.id,
                                             stockDigest: model.stockDigests[model.stockIndex(for: frame)],
                                             controls: controls, aim: aim, analysisVersion: ExposureAnalysis.currentVersion,
                                             baseRender: Recipe.Render(settings: controls.settings(for: base, aim: aim), grain: .off))
            model.manualEdits[frame.url] = ManualEdit(adjustments: try ManualAdjustments(exposureEV: 2), baseline: baseline)
            let source = model.settings(for: frame, stock: model.stockIndex(for: frame))
            model.bakeFrameAsStock(frame)
            let fresh = try #require(model.stockBuilder)
            #expect(fresh.spec.frameLook?.manual.adjustments.exposureEV == 2)
            #expect(fresh.spec.frameLook?.ratedAt == source.ratedAt)
            model.stockBuilder = nil

            let id = "user-preview-brightness"
            @MainActor func checkPreview(_ previewStock: Stock, recipe: CustomStockSpec, replacing: Bool) throws -> Stock {
                let preview = model.draftSettings(for: frame, stock: previewStock)
                let compiled = try CustomStockCompiler.compile(recipe, id: id, name: "Baked", base: base)
                let data = try JSONEncoder().encode(recipe)
                if replacing { try store.save(compiled, specData: data) }
                else { try store.install(compiled, specData: data) }
                model.reloadUserStocks()
                let index = try #require(model.installedStocks.firstIndex { $0.id == id })
                model.setStock(index, for: frame)
                let appliedStock = try #require(model.stock(for: frame))
                #expect(appliedStock.id == id)
                let applied = model.settings(for: frame, stock: model.stockIndex(for: frame))
                #expect(preview == applied)
                #expect(applied.labBalance == controls.settings(for: appliedStock, aim: aim).labBalance)
                #expect(abs((applied.labBalance - controls.settings(for: base, aim: aim).labBalance).x) > 0.01)
                return appliedStock
            }

            let freshDraft = try StockBuilderSession.compilePreview(fresh.spec, draftID: fresh.id, base: base)
            let freshSettings = model.draftSettings(for: frame, stock: freshDraft)
            let sourceGain = source.manual.adjustments.exposureEV + source.exposureStops(boxSpeed: base.boxSpeed)
            let draftGain = freshSettings.manual.adjustments.exposureEV + freshSettings.exposureStops(boxSpeed: freshDraft.boxSpeed)
            #expect(sourceGain == 3)
            #expect(draftGain == sourceGain)
            let scene: Float = 0.045
            let once = base.negative.sample(encoded: SIMD3(repeating: base.negative.encoding.encode(scene * exp2(sourceGain))))
            let bakedOnly = freshDraft.negative.sample(encoded: SIMD3(repeating: freshDraft.negative.encoding.encode(scene)))
            let asApplied = freshDraft.negative.sample(encoded: SIMD3(repeating: freshDraft.negative.encoding.encode(scene * exp2(draftGain))))
            #expect(abs((bakedOnly - once).x) < 0.002)
            #expect(abs((asApplied - once).x) > 0.1)
            let saved = try checkPreview(freshDraft, recipe: fresh.spec, replacing: false)
            model.manualEdits[frame.url] = nil
            let reopened = try model.stockRecipe(for: saved)
            #expect(reopened.frame == frame)
            var edited = reopened.spec
            edited.warmth = 0.2
            edited.halation.enabled = true
            #expect(edited.frameLook?.manual.adjustments.exposureEV == 2)
            let editedDraft = try StockBuilderSession.compilePreview(edited, draftID: reopened.id, base: base)
            #expect(editedDraft.id != saved.id)
            let savedSettings = model.settings(for: frame, stock: model.stockIndex(for: frame))
            let savedPin = AutomaticBaseline(sourceSHA256: "test", stockID: saved.id, stockDigest: saved.digest,
                                             controls: controls, aim: aim, analysisVersion: ExposureAnalysis.currentVersion,
                                             baseRender: Recipe.Render(settings: savedSettings, grain: .off))
            let pinnedEdit = ManualEdit(adjustments: try ManualAdjustments(exposureEV: 0.25), baseline: savedPin)
            model.manualEdits[frame.url] = pinnedEdit
            model.manualRecipes[frame.url] = try Recipe.make(frame: frame, byteCount: 1, stock: saved, stockDigest: saved.digest,
                                                            roll: model.controls, own: model.frameControls(frame), manual: pinnedEdit)
            #expect(model.manualRecipes[frame.url]?.render.settings.halation == false)
            let editedSettings = model.draftSettings(for: frame, stock: editedDraft)
            #expect(editedSettings.halation)
            #expect(editedSettings.halationAmount > 0)
            #expect(editedSettings.manual.adjustments.exposureEV == 0.25)

            model.manualEdits[frame.url] = nil
            let replaced = try checkPreview(editedDraft, recipe: edited, replacing: true)
            #expect(replaced.digest != saved.digest)
            model.manualEdits[frame.url] = pinnedEdit
            #expect(!model.settings(for: frame, stock: model.stockIndex(for: frame)).halation)
            #expect(model.draftSettings(for: frame, stock: editedDraft).halation)
        }
    }

    @Test func warmthOnlyStockEditChangesFilmRequestWithoutChangingSettings() async throws {
        try await AutoDecisionStateTests.withRoll { fixture in
            try AutoDecisionStateTests.writeToyStock("argent-neutral", in: fixture.stocks)
            let userStocks = fixture.folder.appendingPathComponent("UserStocks", isDirectory: true)
            let store = UserStockStore(folder: userStocks)
            let model = Self.makeModel(fixture: fixture, userStocks: userStocks)
            await model.open(fixture.roll)
            let frame = try #require(model.roll?.frames.first)
            let id = "user-warmth"
            var spec = CustomStockSpec()
            let original = try CustomStockCompiler.compile(spec, id: id, name: "Warmth", size: 17)
            try store.install(original, specData: JSONEncoder().encode(spec))
            model.reloadUserStocks()
            let index = try #require(model.films?.stocks.firstIndex { $0.id == id })
            let unaffected = try #require(model.films?.stocks.firstIndex { $0.id == "argent-neutral" })
            @MainActor func request(_ index: Int) -> FilmRequest {
                FilmRequest(frame: frame.url, stock: index, stockKey: model.filmStockKey(at: index),
                            settings: model.settings(for: frame, stock: index), space: model.output.space, pixelSize: 240)
            }
            let before = request(index)
            let neutral = request(unaffected)

            spec.warmth = 0.5
            let updated = try CustomStockCompiler.compile(spec, id: id, name: "Warmth", size: 17)
            try store.save(updated, specData: JSONEncoder().encode(spec))
            model.reloadUserStocks()
            let after = request(index)
            #expect(before.stockKey?.id == id && after.stockKey?.id == id)
            #expect(before.settings == after.settings)
            #expect(before != after)
            #expect(request(unaffected) == neutral)
        }
    }

    @Test func reloadUserStocksPicksUpAddedUpdatedAndDeletedStocks() async throws {
        try await AutoDecisionStateTests.withRoll { fixture in
            try AutoDecisionStateTests.writeToyStock("argent-neutral", in: fixture.stocks)
            let userStocks = fixture.folder.appendingPathComponent("UserStocks", isDirectory: true)
            let store = UserStockStore(folder: userStocks)
            let model = Self.makeModel(fixture: fixture, userStocks: userStocks)
            await model.open(fixture.roll)
            let initialCount = model.stockNames.count
            let initialVersion = model.stockVersion

            // Save a new user stock and reload.
            let v1 = Self.makeCustomStock(id: "user-amber", displayName: "Amber 400", boxSpeed: 400,
                                          characterLine: "warm amber tones")
            try store.save(v1, specData: Data("{}".utf8))
            model.developPhase = .done
            model.reloadUserStocks()

            #expect(model.developPhase == .done)
            #expect(model.stockNames.count == initialCount + 1)
            #expect(model.stockVersion == initialVersion + 1)
            let amberIndex = try #require(model.films?.stocks.firstIndex(where: { $0.id == "user-amber" }))
            let amberItem = try #require(model.installedStocks.first { $0.id == "user-amber" })
            #expect(model.installedStockIndex(for: amberItem.id) == amberIndex)
            model.selectStock(amberIndex)
            #expect(model.currentStock?.id == "user-amber")
            #expect(StockCharacter.line(for: model.currentStock) == "warm amber tones")
            let digestV1 = model.stockDigests[amberIndex]

            // An unrelated stock sorting before the active stock changes its index, not the develop.
            let unrelated = Self.makeCustomStock(id: "user-agate", displayName: "Agate 400")
            try store.save(unrelated)
            model.developPhase = .done
            model.reloadUserStocks()
            #expect(model.stockIndex == amberIndex + 1)
            #expect(model.installedStockIndex(for: amberItem.id) == amberIndex + 1)
            #expect(model.currentStock?.id == "user-amber")
            #expect(model.developPhase == .done)

            // Edit the user stock in place: digest changes, selection stays on user-amber.
            let v2 = Self.makeCustomStock(id: "user-amber", displayName: "Amber 800", boxSpeed: 800)
            try store.save(v2, specData: Data("{}".utf8))
            model.reloadUserStocks()

            let updatedIndex = try #require(model.films?.stocks.firstIndex(where: { $0.id == "user-amber" }))
            #expect(model.developPhase == .idle)
            #expect(model.stockIndex == updatedIndex)
            #expect(model.currentStock?.displayName == "Amber 800")
            #expect(model.stockDigests[updatedIndex] != digestV1)
            #expect(model.missingRollStockID == nil)

            // Delete the selected user stock: falls back cleanly to argent-neutral and records missingRollStockID.
            try store.delete(id: "user-amber")
            model.reloadUserStocks()

            #expect(model.currentStock?.id == "argent-neutral")
            #expect(model.missingRollStockID == "user-amber")
            #expect(model.missingRollStockName == "Amber 800")
            #expect(model.missingRollStockReason != nil)
            #expect(model.missingStockNotice != nil)
            #expect(model.installedStockIndex(for: amberItem.id) == nil)
            #expect(amberItem.displayName == "Amber 400")

            // Reinstalling the deleted stock restores it automatically and clears the warning.
            try store.save(v2, specData: Data("{}".utf8))
            model.reloadUserStocks()

            #expect(model.currentStock?.id == "user-amber")
            #expect(model.installedStockIndex(for: amberItem.id) == model.stockIndex)
            #expect(model.missingRollStockID == nil)
            #expect(model.missingStockNotice == nil)
        }
    }

    @Test func customImportsDoNotTakeAnUnusedBuiltInDigit() async throws {
        try await AutoDecisionStateTests.withRoll { fixture in
            let userStocks = fixture.folder.appendingPathComponent("UserStocks", isDirectory: true)
            let model = Self.makeModel(fixture: fixture, userStocks: userStocks)
            await model.open(fixture.roll)
            let builtIn = try #require(model.films?.stocks.first)
            let unusedDigit = model.builtInStockIndices.count + 1
            try #require(unusedDigit <= 9)
            let custom = Self.makeCustomStock(id: "user-amber", displayName: "Amber")
            try #require(model.userStockStore).install(custom)
            model.reloadUserStocks()
            let customIndex = try #require(model.films?.stocks.firstIndex { $0.id == custom.id })
            #expect(model.stockDigit(for: customIndex) == nil)
            model.digitPressed(unusedDigit)
            #expect(model.currentStock?.id == builtIn.id)
            model.selectStock(customIndex)
            model.digitPressed(1)
            #expect(model.currentStock?.id == builtIn.id)
        }
    }

    @Test func openingPresetImportsItAndBakingDoesNotSaveAnotherPreset() async throws {
        try await AutoDecisionStateTests.withRoll { fixture in
            let model = Self.makeModel(fixture: fixture, userStocks: fixture.folder.appendingPathComponent("UserStocks"))
            let sourceStore = PresetStore(folder: fixture.folder.appendingPathComponent("Shared Presets"))
            let source = UserPreset(name: "Soft", canisterColor: [0.2, 0.3, 0.4], includedParts: .light)
            let url = try sourceStore.save(source)
            #expect(model.open([url]))
            #expect(model.lookPresets.map(\.id) == [source.id])
            #expect(model.lookPresets.first?.tagTint?.components == source.canisterColor)
            guard case .library(_, let selection, false) = model.presetPresentation else {
                Issue.record("Opening a preset should show it in the library.")
                return
            }
            #expect(selection == source.id)
            #expect(model.isSheetShown && model.menuState.isSheetShown)
            model.presetPresentation = nil

            await model.open(fixture.roll)
            if let restoration = model.manualRestoreTask { await restoration.value }
            let frame = try #require(model.roll?.frames.first)
            model.manualLoaded.insert(frame.url)
            model.controls.labBalance = .neutral
            model.printAims[frame.url] = PrintAim(level: 1)
            let stock = try #require(model.stock(for: frame))
            let controls = model.controls(for: frame)
            let expected = controls.settings(for: stock, level: 1).labBalance
            #expect(expected != controls.settings(for: stock).labBalance)
            model.showSavePreset(from: frame)
            #expect(!model.canBakeFrameAsStock(frame) && model.canMakeBakedStock(from: frame))
            try model.bakePresetAsStock(from: frame, name: "Soft Stock", canisterColor: source.canisterColor)
            guard case .builder(let builder) = model.presetPresentation else {
                Issue.record("Baking from the save sheet should open the builder.")
                return
            }
            #expect(builder.name == "Soft Stock")
            #expect(builder.spec.canisterColor == source.canisterColor)
            #expect(builder.spec.frameLook != nil)
            #expect(builder.spec.frameLook?.labBalance == .zero)
            #expect(try model.presetStore.loadAll().presets.map(\.id) == [source.id])
        }
    }

    @Test func openingMultiplePresetsImportsEveryFileEvenIfOneAlreadyExists() async throws {
        try await AutoDecisionStateTests.withRoll { fixture in
            let model = Self.makeModel(fixture: fixture, userStocks: fixture.folder.appendingPathComponent("UserStocks"))
            let sourceStore = PresetStore(folder: fixture.folder.appendingPathComponent("Shared Presets"))
            let first = UserPreset(name: "First")
            let duplicate = UserPreset(name: "Duplicate")
            let last = UserPreset(name: "Last")
            try model.presetStore.save(duplicate)
            let urls = try [first, duplicate, last].map { try sourceStore.save($0) }
            #expect(model.open(urls))
            #expect(Set(model.lookPresets.map(\.id)) == Set([first.id, duplicate.id, last.id]))
            guard case .library(_, let selection, _) = model.presetPresentation else {
                Issue.record("A partially successful batch should show the library.")
                return
            }
            #expect(selection == first.id)
            #expect(model.presetDocumentImportError?.contains("Duplicate") == true)
        }
    }

    @Test func openingASecondPresetWhileTheLibraryIsOpenUpdatesIt() async throws {
        try await AutoDecisionStateTests.withRoll { fixture in
            let model = Self.makeModel(fixture: fixture, userStocks: fixture.folder.appendingPathComponent("UserStocks"))
            let sourceStore = PresetStore(folder: fixture.folder.appendingPathComponent("Shared Presets"))
            let first = UserPreset(name: "First")
            let second = UserPreset(name: "Second")
            let firstURL = try sourceStore.save(first)
            let secondURL = try sourceStore.save(second)
            #expect(model.open([firstURL]))
            #expect(model.isSheetShown && !model.canShowPresetLibrary)
            #expect(model.open([firstURL, secondURL]))
            #expect(model.lookPresets.map(\.id) == [first.id, second.id])
            #expect(model.presetDocumentImportError?.contains("First") == true)
            guard case .library(_, let selection, _) = model.presetPresentation else {
                Issue.record("The library should remain open while importing.")
                return
            }
            #expect(selection == first.id)
        }
    }

    @Test func openingPresetTargetsOnlyTheVisibleRollSelection() async throws {
        try await AutoDecisionStateTests.withRoll { fixture in
            let model = Self.makeModel(fixture: fixture, userStocks: fixture.folder.appendingPathComponent("UserStocks"))
            let sourceStore = PresetStore(folder: fixture.folder.appendingPathComponent("Shared Presets"))
            await model.open(fixture.roll)
            let frame = try #require(model.roll?.frames.first)
            model.select(frame)
            for page in [WorkspacePage.roll, .settings, .rolls] {
                model.showWorkspacePage(page)
                try #require(model.workspacePage == page)
                try #require(model.selectedFrames == [frame])
                let source = UserPreset(name: "New Preset")
                let url = try sourceStore.save(source)
                #expect(model.open([url]))
                guard case .library(let targets, _, _) = model.presetPresentation else {
                    Issue.record("Opening a preset should show the library.")
                    return
                }
                #expect(targets == (page == .roll ? [frame] : []))
                model.presetPresentation = nil
            }
        }
    }

    @Test(.timeLimit(.minutes(1)), arguments: [(false, false), (true, false), (false, true)])
    func openingRollWithStockOrPresetHandlesBoth(isPreset: Bool, isEmptyRoll: Bool) async throws {
        try await AutoDecisionStateTests.withRoll { fixture in
            let model = Self.makeModel(fixture: fixture, userStocks: fixture.folder.appendingPathComponent("UserStocks"))
            let preset = UserPreset(name: "Soft")
            let document: URL
            if isPreset {
                let source = PresetStore(folder: fixture.folder.appendingPathComponent("Shared Presets"))
                document = try source.save(preset)
            } else {
                document = fixture.folder.appendingPathComponent("Look.cube")
            }

            let folder = isEmptyRoll ? fixture.folder.appendingPathComponent("Empty", isDirectory: true) : fixture.roll
            if isEmptyRoll { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false) }
            #expect(model.open([document, folder]))
            let (presented, signal) = AsyncStream<Void>.makeStream()
            let isPresented = withObservationTracking {
                isPreset ? model.presetPresentation != nil : model.stockImportSource != nil
            } onChange: {
                signal.finish()
            }
            if !isPresented {
                for await _ in presented {}
            }

            if isEmptyRoll {
                #expect(model.roll == nil)
                #expect(model.message == "No ARW files in Empty")
                #expect(model.stockImportSource?.url == document)
                return
            }
            let roll = try #require(model.roll)
            #expect(roll.folder == folder)
            #expect(roll.frames.count == AutoDecisionStateTests.names.count)
            if isPreset {
                guard case .library(let targets, let selection, _) = model.presetPresentation else {
                    Issue.record("Opening the roll should show the imported preset.")
                    return
                }
                #expect(targets == Array(roll.frames.prefix(1)))
                #expect(selection == preset.id)
            } else {
                #expect(model.stockImportSource?.url == document)
            }
        }
    }

    private final class BatchOpenLifetime: Sendable {
        @TaskLocal static var current: BatchOpenLifetime?
        private let completion: AsyncStream<Void>.Continuation

        init(_ completion: AsyncStream<Void>.Continuation) { self.completion = completion }

        deinit { completion.finish() }
    }

    @Test(.timeLimit(.minutes(1)))
    func supersededRollOpenDoesNotImportItsPreset() async throws {
        try await AutoDecisionStateTests.withRoll { fixture in
            let model = Self.makeModel(fixture: fixture, userStocks: fixture.folder.appendingPathComponent("UserStocks"))
            let source = PresetStore(folder: fixture.folder.appendingPathComponent("Shared Presets"))
            let preset = UserPreset(name: "Superseded Preset")
            let presetURL = try source.save(preset)
            let newer = fixture.folder.appendingPathComponent("Newer Roll", isDirectory: true)
            try FileManager.default.copyItem(at: fixture.roll, to: newer)

            let release = AsyncStream<Void>.makeStream()
            let cancelled = AsyncStream<Void>.makeStream()
            defer { release.continuation.finish() }
            let developWork = Task {
                for await _ in release.stream { }
            }
            model.developTask = Task {
                await withTaskCancellationHandler {
                    await developWork.value
                } onCancel: {
                    cancelled.continuation.finish()
                }
            }
            let olderOpen = AsyncStream<Void>.makeStream()
            // The batch task inherits this value and releases it when it finishes.
            try BatchOpenLifetime.$current.withValue(BatchOpenLifetime(olderOpen.continuation)) {
                try #require(model.open([presetURL, fixture.roll]))
            }
            for await _ in cancelled.stream { }
            model.developTask = nil
            await model.open(newer)
            #expect(model.roll?.folder == newer)
            #expect(model.presetTargetFrames.first?.url.deletingLastPathComponent().canonicalPath == newer.canonicalPath)

            release.continuation.finish()
            for await _ in olderOpen.stream { }
            #expect(model.roll?.folder == newer)
            #expect(model.presetPresentation == nil)
            #expect(!model.lookPresets.contains { $0.id == preset.id })
        }
    }

    @Test func mixedStockDropKeepsRejectedPresetErrorOnTheStockSheet() async throws {
        try await AutoDecisionStateTests.withRoll { fixture in
            let model = Self.makeModel(fixture: fixture, userStocks: fixture.folder.appendingPathComponent("UserStocks"))
            let preset = UserPreset(name: "Already Installed")
            let presetURL = try model.presetStore.save(preset)
            let newPreset = UserPreset(name: "New Preset")
            let sourceStore = PresetStore(folder: fixture.folder.appendingPathComponent("Shared Presets"))
            let newURL = try sourceStore.save(newPreset)
            let stockURL = fixture.folder.appendingPathComponent("Look.cube")
            model.showWorkspacePage(.settings)
            #expect(model.open([stockURL, presetURL, newURL]))
            #expect(model.stockImportSource?.url == stockURL)
            #expect(model.presetPresentation == nil)
            #expect(model.presetDocumentImportError?.contains(preset.name) == true)

            model.stockImportSource = nil
            model.showPresetsAfterStockImport()
            guard case .library(let targets, let selection, _) = model.presetPresentation else {
                Issue.record("A mixed drop should show the imported preset after the stock sheet closes.")
                return
            }
            #expect(targets.isEmpty && selection == newPreset.id)
            #expect(model.presetDocumentImportError?.contains(preset.name) == true)

            model.presetPresentation = nil
            #expect(model.open([stockURL]))
            #expect(model.presetDocumentImportError == nil)
        }
    }

    @Test func missingRollStockFallsBackNonDestructivelyAndClearsOnManualSelection() async throws {
        try await AutoDecisionStateTests.withRoll { fixture in
            try AutoDecisionStateTests.writeToyStock("argent-neutral", in: fixture.stocks)
            let userStocks = fixture.folder.appendingPathComponent("UserStocks", isDirectory: true)
            let store = UserStockStore(folder: userStocks)
            let custom = Self.makeCustomStock(id: "user-velvet", displayName: "Velvet 200")
            try store.save(custom)

            // Open roll, select custom stock, and save a recipe referencing user-velvet.
            let model = Self.makeModel(fixture: fixture, userStocks: userStocks)
            let gate = MeasurementGate()
            try await AutoDecisionStateTests.open(fixture, in: model, through: gate)
            let velvetIndex = try #require(model.films?.stocks.firstIndex(where: { $0.id == "user-velvet" }))
            model.selectStock(velvetIndex)
            let firstFrame = try #require(model.roll?.frames.first)
            model.setRatedAt(.oneStopOver, for: firstFrame)
            try await model.flushManualSaves()
            AutoDecisionStateTests.close(model, gate)

            // Remove the custom stock before reopening the roll.
            try store.delete(id: "user-velvet")
            let reopened = Self.makeModel(fixture: fixture, userStocks: userStocks)
            let again = MeasurementGate()
            try await AutoDecisionStateTests.open(fixture, in: reopened, through: again)
            defer { AutoDecisionStateTests.close(reopened, again) }

            #expect(reopened.missingRollStockID == "user-velvet")
            #expect(reopened.missingRollStockName == "Velvet 200")
            #expect(reopened.currentStock?.id == "argent-neutral")
            #expect(reopened.missingStockReasons.count == 1)
            #expect(reopened.missingStockNotice?.contains("Velvet 200") == true)

            // Frames following the missing roll stock cannot develop through the preview fallback.
            let reopenedFirst = try #require(reopened.roll?.frames.first)
            #expect(reopened.unavailableStockReason(for: reopenedFirst) != nil)

            // Unrelated edits while previewing through fallback preserve the missing stock id in recipes.
            reopened.setRatedAt(.oneStopUnder, for: reopenedFirst)
            try await reopened.flushManualSaves()
            let savedRecipe = RecipeStore.read(for: reopenedFirst, library: fixture.library)
            #expect(savedRecipe?.stock.id == "user-velvet")

            // Choosing a stock explicitly clears the missing-stock state.
            let neutralIndex = try #require(reopened.films?.stocks.firstIndex(where: { $0.id == "argent-neutral" }))
            reopened.selectStock(neutralIndex)
            #expect(reopened.missingRollStockID == nil)
            #expect(reopened.missingStockNotice == nil)
            #expect(reopened.unavailableStockReason(for: reopenedFirst) == nil)
        }
    }
}

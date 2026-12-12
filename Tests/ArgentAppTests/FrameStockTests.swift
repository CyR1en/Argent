import ArgentCore
import ArgentRoll
import Foundation
import Testing
@testable import ArgentApp

/// In the frame view the dock's stock picker, the stock panel, the Stock menu and the film settings set the open frame's own
/// stock and grain; on the sheet they set the whole roll's.
@MainActor @Suite(.serialized) struct FrameStockTests {
    @Test func aRollPreviewPreservesFrameOverridesAndEndsWhenOpeningAFrame() async throws {
        try await AutoDecisionStateTests.withRoll { fixture in
            try AutoDecisionStateTests.writeToyStock("alternate", in: fixture.stocks)
            try AutoDecisionStateTests.writeToyStock("third", in: fixture.stocks)
            let model = fixture.model()
            await model.open(fixture.roll)
            let frames = try #require(model.roll?.frames)
            let roll = model.stockIndex
            let others = model.installedStocks.indices.filter { $0 != roll }
            try #require(others.count == 2)
            model.setStock(others[0], for: frames[0])
            model.select(frames[1])
            let revision = model.editRevision
            model.toggleStockPanel()
            model.stockPreview = StockPreview(index: others[1], source: .pointer)
            #expect(model.workspaceStockIndex(for: frames[0]) == others[0])
            #expect(model.workspaceStockIndex(for: frames[1]) == others[1])
            #expect(model.stockIndex(for: frames[1]) == roll && model.stockIndex == roll)
            model.showFrame()
            #expect(model.stockPreview == nil && model.isStockShelfVisible)
            #expect(model.workspaceStockIndex(for: frames[1]) == roll)
            #expect(model.editRevision == revision)
        }
    }

    @Test func theFrameViewsStockAndGrainAreTheOpenFramesAlone() async throws {
        try await AutoDecisionStateTests.withRoll { fixture in
            try AutoDecisionStateTests.writeToyStock("alternate", in: fixture.stocks)
            let model = fixture.model()
            await model.open(fixture.roll)
            let frames = try #require(model.roll?.frames)
            try #require(model.stockNames.count == 2)
            let roll = model.stockIndex, other = 1 - roll

            // Open frame 2: the stock chosen is its own, and the roll and the other frames keep theirs.
            model.selection = frames[1].id
            model.openFrame()
            let open = try #require(model.shownFrame)
            model.selectStock(other)
            #expect(model.stockIndex == roll)
            #expect(model.stockIndex(for: open) == other && model.shownStockIndex == other)
            #expect(model.hasOwnStock(open) && model.isOverridden(open))
            #expect(model.stockIndex(for: frames[0]) == roll && model.stockIndex(for: frames[2]) == roll)
            #expect(model.stockName(for: open) == model.stockNames[other])

            // Choosing the roll's stock again makes the frame follow the roll.
            model.selectStock(roll)
            #expect(!model.hasOwnStock(open) && !model.isOverridden(open))

            // Grain, from the film settings, is the frame's alone too.
            model.output.grain = .natural
            model.setGrain(.off, for: open)
            #expect(model.grain(for: open) == .off && model.grain(for: frames[0]) == .natural)
            #expect(model.settings(for: open, stock: model.stockIndex(for: open)).grain == 0)
            #expect(model.settings(for: frames[0], stock: model.stockIndex(for: frames[0])).grain == 1)
            model.setGrain(.natural, for: open)
            #expect(model.frameControls(open).grain == nil)

            // Same as roll clears the frame's stock with the rest.
            model.selectStock(other)
            model.setRatedAt(.oneStopUnder, for: open)
            model.clearOverrides(for: open)
            #expect(model.stockIndex(for: open) == roll && model.frameControls(open).isEmpty)

            // On the sheet the picker sets the whole roll's stock, and a frame with its own keeps it.
            model.selectStock(other)
            model.showRoll()
            #expect(model.shownFrame == nil && model.shownStockIndex == roll)
            model.selectStock(other)
            #expect(model.stockIndex == other)
            #expect(model.stockIndex(for: frames[0]) == other)
            #expect(model.frameControls(open).stock == model.films?.stocks[other].id)
        }
    }

    /// A frame given only its own stock or grain, with no recipe or edit yet, has them saved, and reopens with them; one given its
    /// own stock and made to follow the roll again before that save lands reopens following it.
    @Test func aFreshFramesOwnStockAndGrainAreSavedAndReopen() async throws {
        try await AutoDecisionStateTests.withRoll { fixture in
            try AutoDecisionStateTests.writeToyStock("alternate", in: fixture.stocks)
            let model = fixture.model(), gate = MeasurementGate()
            try await AutoDecisionStateTests.open(fixture, in: model, through: gate)
            let frames = try #require(model.roll?.frames)
            try #require(model.stockNames.count == 2)
            let roll = model.stockIndex, other = 1 - roll, otherID = try #require(model.films?.stocks[other].id)
            let grain: OutputSettings.Grain = model.output.grain == .natural ? .off : .natural
            #expect(frames.allSatisfy { model.manualRecipes[$0.url] == nil && model.manualEdits[$0.url] == nil })
            model.setStock(other, for: frames[1])
            model.setGrain(grain, for: frames[2])
            model.setStock(other, for: frames[3])
            model.setStock(nil, for: frames[3])
            try await model.flushManualSaves()
            AutoDecisionStateTests.close(model, gate)

            let reopened = fixture.model(), again = MeasurementGate()
            try await AutoDecisionStateTests.open(fixture, in: reopened, through: again)
            defer { AutoDecisionStateTests.close(reopened, again) }
            #expect(reopened.stockIndex == roll)
            #expect(reopened.frameControls(frames[1]) == FrameControls(stock: otherID))
            #expect(reopened.frameControls(frames[2]) == FrameControls(grain: grain))
            #expect(reopened.frameControls(frames[3]).isEmpty && reopened.frameControls(frames[0]).isEmpty)
        }
    }

    /// Gives the fixture's stock `id` halation, which `writeToyStock` leaves out.
    private static func giveHalation(_ id: String, in stocks: URL) throws {
        let url = stocks.appendingPathComponent(id).appendingPathComponent(Stock.manifestName)
        var manifest = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        manifest["halation"] = ["strength": 0.015, "greenShare": 0.25, "radiusMicrometres": 180]
        try JSONSerialization.data(withJSONObject: manifest).write(to: url)
    }

    /// Halation, from the film settings, is the roll's or a frame's own, and the render takes it as a multiple of the stock's;
    /// a stock without halation takes none of it. Its row's gesture goes to the frame view's print alone until it ends, when
    /// the frame or the roll takes the value in one write.
    @Test func halationIsTheRollsOrAFramesOwnAndItsGestureIsWrittenOnce() async throws {
        // The roll's is kept for every roll, in the process's defaults: put back as it was stored.
        let stored = UserDefaults.standard.data(forKey: "outputSettings")
        defer { UserDefaults.standard.set(stored, forKey: "outputSettings") }
        try await AutoDecisionStateTests.withRoll { fixture in
            try Self.giveHalation("toy", in: fixture.stocks)
            try AutoDecisionStateTests.writeToyStock("alternate", in: fixture.stocks)
            let model = fixture.model()
            await model.open(fixture.roll)
            let frames = try #require(model.roll?.frames)
            let stock = try #require(model.films?.stocks.firstIndex { $0.halation != nil }), without = 1 - stock
            model.selectStock(stock)
            try #require(model.stockIndex == stock)
            model.output.halation = 100

            // A frame's own is its alone.
            model.setHalation(150, for: frames[1])
            #expect(model.halation(for: frames[1]) == 150 && model.halation(for: frames[0]) == 100)
            #expect(model.frameControls(frames[1]) == FrameControls(halation: 150) && model.isOverridden(frames[1]))
            #expect(model.settings(for: frames[1], stock: stock).halationAmount == 1.5)
            #expect(model.settings(for: frames[0], stock: stock).halationAmount == 1)
            // The roll's reaches the frames that follow it, and given to a frame makes it follow the roll again.
            model.output.halation = 60
            #expect(model.settings(for: frames[0], stock: stock).halationAmount == 0.6)
            #expect(model.settings(for: frames[1], stock: stock).halationAmount == 1.5)
            model.setHalation(60, for: frames[1])
            #expect(model.frameControls(frames[1]).isEmpty)
            // A stock without halation takes none of the control.
            let plain = model.settings(for: frames[0], stock: without)
            #expect(!plain.halation && plain.halationAmount == 1)

            // A frame's gesture: its steps to the frame view's print, and the last to the frame as it ends.
            model.beginHalationAdjusting(for: frames[2])
            model.moveHalation(120, for: frames[2])
            model.moveHalation(180, for: frames[2])
            #expect(model.printSettings(for: frames[2], stock: stock).halationAmount == 1.8)
            #expect(model.printSettings(for: frames[0], stock: stock).halationAmount == 0.6)
            #expect(model.settings(for: frames[2], stock: stock).halationAmount == 0.6 && model.frameControls(frames[2]).isEmpty)
            model.endHalationAdjusting()
            #expect(model.printedHalation == nil && model.halationAdjusting == nil)
            #expect(model.frameControls(frames[2]) == FrameControls(halation: 180))
            // The roll's gesture: nothing takes it until it ends, and a frame with its own keeps it.
            model.beginHalationAdjusting(for: nil)
            model.moveHalation(90, for: nil)
            #expect(model.output.halation == 60 && model.printSettings(for: frames[0], stock: stock).halationAmount == 0.6)
            model.endHalationAdjusting()
            #expect(model.output.halation == 90 && model.halation(for: frames[0]) == 90 && model.halation(for: frames[2]) == 180)
            // Past the range, the range's end; and a gesture back to the roll's value follows the roll.
            model.beginHalationAdjusting(for: frames[2])
            model.moveHalation(900, for: frames[2])
            #expect(model.printedHalation?.value == 200)
            model.moveHalation(90, for: frames[2])
            model.endHalationAdjusting()
            #expect(model.frameControls(frames[2]).isEmpty)

            // A step outside a gesture is written at once and nothing is held: a drag's last write can come after its gesture
            // has ended, and held then it would stay, on the print and for the next gesture to write.
            model.beginHalationAdjusting(for: frames[2])
            model.moveHalation(130, for: frames[2])
            model.endHalationAdjusting()
            model.moveHalation(140, for: frames[2])
            #expect(model.printedHalation == nil && model.frameControls(frames[2]) == FrameControls(halation: 140))
            // So a gesture on another frame that moves nothing writes nothing, to it or to the first.
            model.beginHalationAdjusting(for: frames[3])
            model.endHalationAdjusting()
            #expect(model.frameControls(frames[3]).isEmpty && model.frameControls(frames[2]) == FrameControls(halation: 140))
            // A step for another target than the open gesture's is written at once too.
            model.beginHalationAdjusting(for: frames[3])
            model.moveHalation(70, for: frames[2])
            #expect(model.printedHalation == nil && model.frameControls(frames[2]) == FrameControls(halation: 70))
            model.endHalationAdjusting()

            // A frame's own at the roll's value, which it keeps when the roll comes to it, is cleared by a gesture that ends
            // there, by the row's Same as roll, and by Same as roll for the whole frame under a gesture still open.
            model.setHalation(150, for: frames[2])
            model.output.halation = 150
            #expect(model.frameControls(frames[2]) == FrameControls(halation: 150))
            model.beginHalationAdjusting(for: frames[2])
            model.moveHalation(120, for: frames[2])
            model.moveHalation(150, for: frames[2])
            model.endHalationAdjusting()
            #expect(model.frameControls(frames[2]).isEmpty)
            model.setRestoredFrameControls(FrameControls(halation: 150), url: frames[2].url)
            let entry = HalationControl.sameAsRoll(frames[2], roll: 150, isOwn: true, model: model)
            #expect(entry.title == "Same as roll, 150" && entry.isEnabled)
            #expect(!HalationControl.sameAsRoll(frames[3], roll: 150, isOwn: false, model: model).isEnabled)
            // On a stock without halation the row is disabled, and its menu leaves the frame's own alone.
            #expect(!HalationControl.sameAsRoll(frames[2], roll: 150, isOwn: true, isAvailable: false, model: model).isEnabled)
            let frameMenu = HalationControl.menuEntries(frame: frames[2], roll: 150, value: 180, isOwn: true,
                                                        isAvailable: true, isDragging: false, model: model) {}
            #expect(frameMenu.titles == ["Same as roll, 150", "—", "Reset Halation"])
            #expect(frameMenu.entry("film.halationSameAsRoll")?.isEnabled == true)
            #expect(frameMenu.entry("slider.reset")?.isEnabled == true)
            let draggingMenu = HalationControl.menuEntries(frame: frames[2], roll: 150, value: 180, isOwn: true,
                                                           isAvailable: true, isDragging: true, model: model) {}
            #expect(draggingMenu.entry("film.halationSameAsRoll")?.isEnabled == false)
            #expect(draggingMenu.entry("slider.reset")?.isEnabled == false)
            let rollMenu = HalationControl.menuEntries(frame: nil, roll: 100, value: 100, isOwn: false,
                                                       isAvailable: true, isDragging: false, model: model) {}
            #expect(rollMenu.titles == ["Reset Halation"] && rollMenu.entry("slider.reset")?.isEnabled == false)
            if case .action(let run) = entry.kind { run() }
            #expect(model.frameControls(frames[2]).isEmpty)
            model.setHalation(40, for: frames[2])
            model.beginHalationAdjusting(for: frames[2])
            model.moveHalation(80, for: frames[2])
            model.clearOverrides(for: frames[2])
            model.endHalationAdjusting()
            #expect(model.frameControls(frames[2]).isEmpty && model.printedHalation == nil)
            // A value past the range, as a recipe written by hand could hold, is held to it.
            model.setHalation(900, for: frames[2])
            #expect(model.frameControls(frames[2]) == FrameControls(halation: 200))
        }
    }

    /// A frame given only its own Halation, with no recipe or edit yet, has it saved at the version an amount requires, and
    /// reopens with it.
    @Test func aFreshFramesOwnHalationIsSavedAndReopens() async throws {
        let stored = UserDefaults.standard.data(forKey: "outputSettings")
        defer { UserDefaults.standard.set(stored, forKey: "outputSettings") }
        try await AutoDecisionStateTests.withRoll { fixture in
            try Self.giveHalation("toy", in: fixture.stocks)
            let model = fixture.model(), gate = MeasurementGate()
            try await AutoDecisionStateTests.open(fixture, in: model, through: gate)
            let frames = try #require(model.roll?.frames)
            model.output.halation = 100
            #expect(frames.allSatisfy { model.manualRecipes[$0.url] == nil && model.manualEdits[$0.url] == nil })
            // The gesture's steps save nothing; its end saves the frame, once.
            let revision = model.editRevision
            model.beginHalationAdjusting(for: frames[1])
            model.moveHalation(120, for: frames[1])
            model.moveHalation(150, for: frames[1])
            #expect(model.editRevision == revision && model.manualSaveTasks.isEmpty && model.overrides.isEmpty)
            model.endHalationAdjusting()
            #expect(model.editRevision == revision &+ 1 && model.manualSaveTasks[frames[1].url] != nil)
            try await model.flushManualSaves()
            AutoDecisionStateTests.close(model, gate)

            let reopened = fixture.model(), again = MeasurementGate()
            try await AutoDecisionStateTests.open(fixture, in: reopened, through: again)
            defer { AutoDecisionStateTests.close(reopened, again) }
            #expect(reopened.frameControls(frames[1]) == FrameControls(halation: 150) && reopened.frameControls(frames[0]).isEmpty)
            let recipe = try #require(reopened.manualRecipes[frames[1].url])
            // A frame new to the app records the output gamut mapping (v27); its own halation alone requires v14.
            #expect(recipe.version == 27 && recipe.versionWithoutTheMapping == 14 && recipe.render.halationAmount == 1.5)
            #expect(reopened.settings(for: frames[1], stock: reopened.stockIndex).halationAmount == 1.5)
        }
    }

    /// A frame whose own stock the library does not have shows through the roll's, but a develop fails it with that reason and
    /// never develops it through the roll's; the other frames develop.
    @Test func aFrameWhoseOwnStockIsNotInstalledFailsItsDevelop() async throws {
        try await DevelopFrameStateTests.withModel { model, frames, fixture in
            let jobs = FlagStateTests.capture(model)
            model.developFolder.usesSubfolder = false
            model.chooseDestination(fixture.folder.appendingPathComponent("Export"))
            model.setRestoredFrameControls(FrameControls(stock: "kodak-ektar-100"), url: frames[2].url)
            #expect(model.stockIndex(for: frames[2]) == model.stockIndex && model.unavailableStockReason(for: frames[3]) == nil)
            await FlagStateTests.develop(model) { model.developFrames([frames[2], frames[3]]) }
            #expect(jobs.last == [frames[3].url] && jobs.totals.last == 2)
            let report = try #require(model.lastDevelop)
            #expect(report.raws == [frames[2].url, frames[3].url] && report.failures.map(\.frame.url) == [frames[2].url])
            #expect(report.failures.first?.reason
                    == "its own stock, kodak-ektar-100, is not installed; choose another stock for it, or make it follow the roll")
            #expect(model.developMarks[frames[2].url] == .failed)
        }
    }

    /// With no stock installed, Reset to Original has nothing to pin a frame from Auto through: it is off, and does nothing.
    @Test func resetToOriginalNeedsAStock() async throws {
        try await AutoDecisionStateTests.withRoll { fixture in
            try FileManager.default.removeItem(at: fixture.stocks)
            let model = fixture.model()
            await model.open(fixture.roll)
            if let restoration = model.manualRestoreTask { await restoration.value }
            #expect(model.films == nil && model.stockDigests.isEmpty)
            let frame = try #require(model.roll?.frames.first)
            // Its recipe read, its raw verified and a measurement from a recipe: ready for a first edit.
            let source = try #require(SourceStamp.of(frame.url))
            model.recordRestored(FrameMeasurement(analysis: AutoDecisionStateTests.analysis(0), source: source), for: frame)
            model.manualReadySources[frame.url] = try SourceDigests.shared.digest(of: frame.url)
            try #require(model.manualLoaded.contains(frame.url) && model.canChangeStartingPoint(frame))
            #expect(!model.canStartFromOriginal(frame))
            model.startFromOriginal(for: frame, actionName: "Reset to Original")
            #expect(model.manualEdits[frame.url] == nil)
        }
    }

    /// The quick develop dialog shows one frame's stock and controls, and its own grain in place of the roll's, which its Grain
    /// row sets; several frames, the roll's, and how many keep their own grain.
    @Test func quickDevelopShowsTheStockAndGrainAFrameDevelopsWith() async throws {
        try await AutoDecisionStateTests.withRoll { fixture in
            try AutoDecisionStateTests.writeToyStock("alternate", in: fixture.stocks)
            let model = fixture.model()
            await model.open(fixture.roll)
            let frames = try #require(model.roll?.frames)
            try #require(model.stockNames.count == 2)
            let roll = model.stockIndex, other = 1 - roll
            let grain: OutputSettings.Grain = model.output.grain == .natural ? .off : .natural
            model.setStock(other, for: frames[2])
            model.setGrain(grain, for: frames[2])
            model.setRatedAt(.oneStopUnder, for: frames[2])

            let one = DevelopStatusText.summary(model, frames: [frames[2]])
            #expect(one == "1 of 8 frames · \(model.stockNames[other]) · rated at 800 · 1 frame with its own settings")
            #expect(model.quickDevelopGrain(for: [frames[2]]) == QuickDevelopGrain(own: grain, note: "This frame's own grain, from its film settings."))
            #expect(DevelopStatusText.summary(model, frames: [frames[1], frames[2]])
                    == "2 of 8 frames · \(model.stockNames[roll]) · 1 frame with its own settings")
            #expect(model.quickDevelopGrain(for: [frames[1], frames[2]])
                    == QuickDevelopGrain(own: nil, note: "Sets the roll's grain; 1 of these frames keeps its own."))
            #expect(model.quickDevelopGrain(for: [frames[1]]) == nil)
            #expect(DevelopStatusText.summary(model, frames: [frames[1]]) == "1 of 8 frames · \(model.stockNames[roll])")
        }
    }

    /// A frame's own grain is what its develop's check on the Develop page is made from: the roll's grain moving to it keeps the
    /// frame's check, and takes that of a frame following the roll.
    @Test func theRollsGrainLeavesTheCheckOfAFrameWithItsOwn() async throws {
        try await QuickDevelopStateTests.withModel { model, frames, _ in
            let folder = try #require(model.developDestination)
            let grain: OutputSettings.Grain = model.output.grain == .natural ? .off : .natural
            model.setGrain(grain, for: frames[0])
            let developed = [frames[0], frames[1]]
            model.noteDeveloped(developed, developed.map { .developed(folder.appendingPathComponent($0.name + ".jpg")) },
                                destination: folder, inputs: DevelopInputs(model, frames: developed.map(\.url)))
            #expect(model.developMarks[frames[0].url] == .developed && model.developMarks[frames[1].url] == .developed)
            model.output.grain = grain
            #expect(model.developMarks[frames[0].url] == .developed && model.developMarks[frames[1].url] == nil)
        }
    }

    /// So too a frame's own Halation: the roll's moving to it keeps the frame's check, and takes that of a frame following the
    /// roll. A frame on a stock without halation keeps its check whatever the roll's does, since its file is the same.
    @Test func theRollsHalationLeavesTheCheckOfAFrameWithItsOwnOrWithoutHalation() async throws {
        let stored = UserDefaults.standard.data(forKey: "outputSettings")
        defer { UserDefaults.standard.set(stored, forKey: "outputSettings") }
        try await AutoDecisionStateTests.withRoll { fixture in
            try Self.giveHalation("toy", in: fixture.stocks)
            try AutoDecisionStateTests.writeToyStock("alternate", in: fixture.stocks)
            let model = fixture.model()
            await model.open(fixture.roll)
            let frames = try #require(model.roll?.frames)
            let stock = try #require(model.films?.stocks.firstIndex { $0.halation != nil }), without = 1 - stock
            model.selectStock(stock)
            try #require(model.stockIndex == stock)
            model.developFolder.usesSubfolder = false
            model.chooseDestination(fixture.folder.appendingPathComponent("Export"))
            let folder = try #require(model.developDestination)
            model.output.halation = 100
            model.setHalation(150, for: frames[0])
            model.setStock(without, for: frames[2])
            #expect(model.hasHalation(stockIndex: stock, own: model.overrides[frames[1].url]))
            #expect(!model.hasHalation(stockIndex: stock, own: model.overrides[frames[2].url]))
            let developed = [frames[0], frames[1], frames[2]]
            model.noteDeveloped(developed, developed.map { .developed(folder.appendingPathComponent($0.name + ".jpg")) },
                                destination: folder, inputs: DevelopInputs(model, frames: developed.map(\.url)))
            #expect(developed.allSatisfy { model.developMarks[$0.url] == .developed })
            model.output.halation = 150
            #expect(model.developMarks[frames[0].url] == .developed && model.developMarks[frames[1].url] == nil)
            #expect(model.developMarks[frames[2].url] == .developed)
        }
    }

    /// A saved manual edit pinned to an archived revision of the installed stock previews, saves, and reopens
    /// against that archived revision's digest rather than overwriting the sidecar with the newer installed digest.
    @Test func archivedManualEditPreviewsSavesAndReopensWithArchivedDigest() async throws {
        try await AutoDecisionStateTests.withRoll { fixture in
            let installedFolder = fixture.stocks.appendingPathComponent("toy")
            let archivedRoot = fixture.stocks.appendingPathComponent("Archive")
            let legacy = try Stock.load(from: installedFolder)
            let legacyDigest = legacy.digest
            _ = try StockArchive.archive(stockAt: installedFolder, into: archivedRoot)
            // Replace the installed stock with a newer revision of the same stock id.
            try Self.giveHalation("toy", in: fixture.stocks)
            let upgraded = try Stock.load(from: installedFolder)
            try #require(upgraded.digest != legacyDigest)

            let model = fixture.model()
            model.stockArchive = StockArchive(roots: [archivedRoot])
            await model.open(fixture.roll)
            if let restoration = model.manualRestoreTask { await restoration.value }
            let frame = try #require(model.roll?.frames.first)
            let stockIndex = model.stockIndex(for: frame)
            let verified = try SourceDigests.shared.digest(of: frame.url)
            let baseRender = try DevelopmentResolver.resolve(
                stock: legacy, stockDigest: legacyDigest, controls: model.controls, aim: PrintAim(),
                manual: nil, grain: model.output.grain.amount, grainSeed: frame.grainSeed, sharpen: true)
            let baseline = AutomaticBaseline(
                sourceSHA256: verified.sha256, stockID: legacy.id, stockDigest: legacyDigest,
                controls: model.controls, aim: PrintAim(), analysisVersion: ExposureAnalysis.currentVersion,
                resolverVersion: DevelopmentResolver.currentVersion,
                baseRender: Recipe.Render(settings: baseRender, grain: model.output.grain))
            let edit = ManualEdit(adjustments: try ManualAdjustments(contrast: 25), baseline: baseline)
            model.manualEdits[frame.url] = edit
            model.manualReadySources[frame.url] = verified

            // Preview resolution and stock key match the archived revision, not the newer installed digest.
            #expect(model.adjustmentIssue(for: frame) == nil)
            #expect(model.previewStock(for: frame, stock: stockIndex)?.digest == legacyDigest)
            #expect(model.filmStockKey(for: frame, at: stockIndex)?.digest == legacyDigest)
            for starting in [true, false] {
                let look = try AgentFrameLook.film(for: frame, stock: stockIndex, startingPoint: starting, exposure: nil, in: model)
                guard case .film(_, let settings, let pin) = look else {
                    Issue.record("Expected the archived film")
                    return
                }
                #expect(pin?.digest == legacyDigest && pin?.stock.digest == legacyDigest)
                #expect(settings.manual.adjustments.contrast == (starting ? 0 : 25))
            }

            // Saving an edit keeps the archived digest on both top-level stock and manual baseline, and reopens cleanly.
            model.saveManualFrame(frame)
            if let task = model.manualSaveTasks[frame.url] { await task.value }
            let saved = try Recipe.decodeStrict(Data(contentsOf: RecipeStore.besideRaw(frame.url)))
            #expect(saved.stock.id == legacy.id && saved.stock.digest == legacyDigest)
            #expect(saved.manual?.baseline.stockDigest == legacyDigest)
            #expect(saved.manual?.adjustments.contrast == 25)

            // Merge preview drops the archived stock pin when removal stripping empties an Auto edit,
            // and retains the archived stock pin when non-removal adjustments remain.
            let patchID = try #require(PatchID(hex: String(repeating: "a", count: 64)))
            let removal = Removal(patch: try PatchRef(id: patchID, width: 16, height: 16))
            let removalOnly = ManualEdit(adjustments: try ManualAdjustments.identity.settingRemovals([removal]), baseline: baseline)
            model.manualEdits[frame.url] = removalOnly
            let strippedLook = try #require(model.mergeLook(base: frame.url))
            #expect(strippedLook.stock.digest == upgraded.digest)
            #expect(strippedLook.key.contains(upgraded.digest))

            let mixed = ManualEdit(adjustments: try ManualAdjustments(contrast: 25).settingRemovals([removal]), baseline: baseline)
            model.manualEdits[frame.url] = mixed
            let keptLook = try #require(model.mergeLook(base: frame.url))
            #expect(keptLook.stock.digest == legacyDigest)
            #expect(keptLook.key.contains(legacyDigest))
            #expect(keptLook.settings.manual.adjustments.contrast == 25)
            #expect(keptLook.settings.manual.adjustments.lens.removals.isEmpty)

            // Even when the pinned revision is unavailable and settings falls back to the saved render,
            // a merge that discards removals strips them from the fallback render too.
            let missingBaseline = AutomaticBaseline(
                sourceSHA256: verified.sha256, stockID: legacy.id, stockDigest: String(repeating: "f", count: 64),
                controls: model.controls, aim: PrintAim(), analysisVersion: ExposureAnalysis.currentVersion,
                resolverVersion: DevelopmentResolver.currentVersion,
                baseRender: Recipe.Render(settings: baseRender, grain: model.output.grain))
            let missingMixed = ManualEdit(adjustments: try ManualAdjustments(contrast: 25).settingRemovals([removal]),
                                          baseline: missingBaseline)
            var recordedSettings = baseRender
            recordedSettings.manual = try ManualRenderSettings(adjustments: missingMixed.adjustments,
                                                               referenceStops: 0, version: missingMixed.curveVersion)
            let recordedRecipe = Recipe(
                frame: frame, byteCount: RecipeStore.byteCount(of: frame.url), stock: legacy,
                stockDigest: missingBaseline.stockDigest, roll: model.controls, own: FrameControls(),
                rollStock: legacy.id, analysis: nil, aim: PrintAim(), grain: model.output.grain,
                halation: model.output.halation, sharpen: true, manual: missingMixed, resolved: recordedSettings)
            model.manualEdits[frame.url] = missingMixed
            model.manualRecipes[frame.url] = recordedRecipe
            let fallbackLook = try #require(model.mergeLook(base: frame.url))
            #expect(fallbackLook.settings.manual.adjustments.contrast == 25)
            #expect(fallbackLook.settings.manual.adjustments.lens.removals.isEmpty)
        }
    }
}

import ArgentCore
@testable import ArgentRoll
import Foundation
import SwiftUI
import Testing
@testable import ArgentApp

@MainActor @Suite(.serialized) struct QuickDevelopStateTests {
    typealias Fixture = AutoDecisionStateTests.Fixture

    static func withModel(_ body: (RollModel, [Frame], Fixture) async throws -> Void) async throws {
        let stored = UserDefaults.standard.data(forKey: "outputSettings")
        defer { UserDefaults.standard.set(stored, forKey: "outputSettings") }
        try await DevelopFrameStateTests.withModel { model, frames, fixture in
            model.developFolder.usesSubfolder = false
            model.chooseDestination(fixture.folder.appendingPathComponent("Export"))
            try await body(model, frames, fixture)
        }
    }

    @Test func toolbarReviewsOnlyTheNamedFramesAndNeverStartsADevelop() async throws {
        try await Self.withModel { model, frames, _ in
            let jobs = FlagStateTests.capture(model)
            model.select(frames[1])
            let roll = DevelopTarget(model)
            #expect(roll == .roll(.all))
            roll.open(model)
            #expect(model.workspacePage == .develop && model.quickDevelop == nil)
            model.closeDevelopPage()

            model.select(frames[3], .toggle)
            let selected = DevelopTarget(model)
            #expect(selected == .selected(2))
            selected.open(model)
            #expect(model.quickDevelopFrames == [frames[1], frames[3]])
            #expect(!selected.isEnabled(model))
            model.cancelQuickDevelop()

            model.select(frames[1])
            selected.open(model)
            #expect(model.quickDevelop == nil && model.workspacePage == .roll)
            model.openFrame()
            let frame = DevelopTarget(model)
            #expect(frame == .frame)
            frame.open(model)
            #expect(model.quickDevelopFrames == [frames[1]])
            model.cancelQuickDevelop()
            model.closeFrame()

            model.setFlag(true, for: frames[3])
            model.showFrames(.flagged)
            let filtered = DevelopTarget(model)
            #expect(filtered == .roll(.flagged))
            filtered.open(model)
            #expect(model.workspacePage == .develop && model.framesToDevelop() == [frames[3]])
            #expect(jobs.runs.isEmpty && model.developTask == nil)
        }
    }

    @Test(arguments: FlagFilter.allCases)
    func openingAFrameLeavesTheButtonsBesideDevelopWhereTheyWere(filter: FlagFilter) async throws {
        try await Self.withModel { model, frames, _ in
            @MainActor func width() -> CGFloat {
                let host = NSHostingView(rootView: DevelopTitleButton().environment(model))
                host.layoutSubtreeIfNeeded()
                return host.fittingSize.width
            }
            model.setFlag(true, for: frames[1])
            model.showFrames(filter)
            model.select(filter == .unflagged ? frames[2] : frames[1])
            #expect(DevelopTarget(model) == .roll(filter))
            let onRoll = width()
            model.openFrame()
            #expect(DevelopTarget(model) == .frame)
            #expect(onRoll > 0 && width() == onRoll)
            model.closeFrame()
        }
    }

    @Test func aMenusDevelopAsksOnTheRollAndDevelopsAtOnceOnTheDevelopPage() async throws {
        try await Self.withModel { model, frames, fixture in
            let jobs = FlagStateTests.capture(model), destination = try #require(model.developDestination)

            let row = try #require(FrameMenu.entries(for: frames[4], on: .sheet, model: model).entry("frame.develop"))
            #expect(row.title == "Develop This Frame…" && model.developAsksSettings)
            row.choose()
            #expect(model.quickDevelop == QuickDevelop(frames: [frames[4].url], output: model.output, folder: model.developFolder))
            #expect(model.quickDevelopFrames == [frames[4]] && model.canConfirmQuickDevelop)
            #expect(QuickDevelopSheet.title(model.quickDevelopFrames) == "Develop \(frames[4].name)")
            #expect(model.developTask == nil && jobs.runs.isEmpty && model.workspacePage == .roll)
            await FlagStateTests.develop(model) { model.confirmQuickDevelop() }
            #expect(jobs.last == [frames[4].url] && jobs.totals == [1] && model.quickDevelop == nil)
            #expect(model.workspacePage == .roll && model.lastDevelop?.destination == destination)

            model.select(frames[5])
            model.select(frames[1], .toggle)
            model.select(frames[3], .toggle)
            let several = try #require(FrameMenu.entries(for: model.framesActedOn(from: frames[3]), on: .sheet, model: model).entry("frames.develop"))
            #expect(several.title == "Develop 3 Frames…")
            several.choose()
            #expect(model.quickDevelop?.frames == [frames[1].url, frames[3].url, frames[5].url])
            #expect(QuickDevelopSheet.title(model.quickDevelopFrames) == "Develop 3 frames")
            model.cancelQuickDevelop()
            #expect(model.quickDevelop == nil && jobs.runs.count == 1)
            model.developSelection()
            #expect(model.quickDevelop?.frames == [frames[1].url, frames[3].url, frames[5].url])
            await FlagStateTests.develop(model) { model.confirmQuickDevelop() }
            #expect(jobs.last == [frames[1].url, frames[3].url, frames[5].url] && jobs.totals.last == 3)
            #expect(model.developPhase == .idle)

            model.selection = frames[2].id
            model.openFrame()
            #expect(model.isFrameOpen && model.workspacePage == .roll)
            let strip = try #require(FrameMenu.entries(for: frames[2], on: .filmstrip, model: model).entry("frame.develop"))
            #expect(strip.title == "Develop This Frame…")
            strip.choose()
            #expect(model.quickDevelop?.frames == [frames[2].url])
            model.cancelQuickDevelop()
            model.closeFrame()

            model.showDevelopPage()
            let onPage = try #require(FrameMenu.entries(for: frames[6], on: .sheet, model: model).entry("frame.develop"))
            #expect(onPage.title == "Develop This Frame" && !model.developAsksSettings)
            await FlagStateTests.develop(model) { onPage.choose() }
            #expect(model.quickDevelop == nil && jobs.last == [frames[6].url] && model.workspacePage == .develop)
            model.select(frames[0])
            model.select(frames[1], .range)
            #expect(FrameMenu.entries(for: model.selectedFrames, on: .sheet, model: model).entry("frames.develop")?.title == "Develop 2 Frames")
            await FlagStateTests.develop(model) { model.developSelection() }
            #expect(model.quickDevelop == nil && jobs.last == [frames[0].url, frames[1].url])
        }
    }

    @Test func theDialogOpensWithoutHoldingTheMainThread() async throws {
        try await Self.withModel { model, frames, _ in
            let (window, host) = ContextMenuTests.window(QuickDevelopLayer().environment(model), size: NSSize(width: 1280, height: 860))
            defer { window.close() }
            let opened = DispatchSemaphore(value: 0)
            // A layout that never ends gives a time limit no turn to act in, so another thread ends the run.
            Thread.detachNewThread {
                if opened.wait(timeout: .now() + 30) == .timedOut { fatalError("The develop dialog held the main thread for 30 seconds") }
            }
            model.askToDevelop([frames[1]])
            ContextMenuTests.settle(host)
            opened.signal()
            #expect(model.quickDevelop?.frames == [frames[1].url])
        }
    }

    @Test(arguments: [(500, 300), (200, 200)]) func aFittingScrollViewIsAsTallAsItsContentUntilTheRoomRunsOut(room: CGFloat, height: CGFloat) {
        var measured: CGFloat = 0
        let view = VStack(spacing: 0) {
            FittingScrollView { Color.clear.frame(height: 300) }
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { measured = $0 }
            Spacer(minLength: 0)
        }
        let (window, _) = ContextMenuTests.window(view, size: NSSize(width: 300, height: room))
        defer { window.close() }
        #expect(measured == height)
    }

    @Test func theDialogsChoicesBecomeTheRollsOnlyWhenItDevelops() async throws {
        try await Self.withModel { model, frames, fixture in
            let jobs = FlagStateTests.capture(model), destination = try #require(model.developDestination)
            let before = model.output, elsewhere = fixture.folder.appendingPathComponent("Elsewhere")
            var chosen = before
            chosen.format = before.format == .tiff16 ? .jpeg : .tiff16
            chosen.quality = before.quality == 60 ? 61 : 60
            chosen.grain = before.grain == .off ? .natural : .off

            model.askToDevelop([frames[1], frames[2]])
            model.quickDevelop?.output = chosen
            model.quickDevelop?.folder.base = elsewhere
            #expect(model.output == before && model.developDestination == destination)
            model.cancelQuickDevelop()
            #expect(model.quickDevelop == nil && model.output == before && model.developDestination == destination)
            #expect(model.developTask == nil && jobs.runs.isEmpty)

            model.askToDevelop([frames[1], frames[2]])
            #expect(model.quickDevelop == QuickDevelop(frames: [frames[1].url, frames[2].url], output: before, folder: model.developFolder))
            model.quickDevelop?.output = chosen
            model.quickDevelop?.folder.base = elsewhere
            // Read in the turn that saves it. Other suites put the same default back as their tests end.
            var saved: OutputSettings?
            await FlagStateTests.develop(model) {
                model.confirmQuickDevelop()
                saved = RollModel.savedOutput()
            }
            #expect(model.output == chosen && saved == chosen)
            #expect(model.developDestination == elsewhere)
            #expect(jobs.last == [frames[1].url, frames[2].url] && model.lastDevelop?.destination == elsewhere)
            #expect(jobs.runs.last?.allSatisfy { $0.recipe.render.settings.grain == chosen.grain.amount } == true)

            model.askToDevelop([frames[0]])
            #expect(model.quickDevelop == QuickDevelop(frames: [frames[0].url], output: chosen, folder: model.developFolder))
        }
    }

    @Test func theDialogShowsTheDefaultFolderUntilOneIsChosen() async throws {
        try await Self.withModel { model, frames, fixture in
            model.chosenDevelopFolder = nil
            let unchosen = RollModel.argentDeveloped.appendingPathComponent(fixture.roll.lastPathComponent, isDirectory: true)
            model.askToDevelop([frames[0]])
            #expect(model.quickDevelop?.folder.destination == unchosen && model.chosenDevelopFolder == nil)
            let jobs = FlagStateTests.capture(model), chosen = fixture.folder.appendingPathComponent("Chosen")
            model.quickDevelop?.folder.base = chosen
            model.quickDevelop?.folder.usesSubfolder = false
            await FlagStateTests.develop(model) { model.confirmQuickDevelop() }
            #expect(model.developDestination == chosen && jobs.last == [frames[0].url])
        }
    }

    @Test func subfolderEditsStayInTheDialogUntilConfirmed() async throws {
        try await Self.withModel { model, frames, fixture in
            let base = model.developFolder.base
            model.askToDevelop([frames[0]])
            model.quickDevelop?.folder.usesSubfolder = true
            #expect(model.quickDevelop?.folder.subfolderName == fixture.roll.lastPathComponent)
            for invalid in ["", "  ", ".", "..", "../elsewhere", "nested/path", "/\u{301}", "a\0b"] {
                model.quickDevelop?.folder.subfolderName = invalid
                #expect(!model.canConfirmQuickDevelop)
                model.confirmQuickDevelop()
                #expect(model.quickDevelop != nil && model.developTask == nil)
            }
            model.quickDevelop?.folder.subfolderName = "Family 👨‍👩‍👧"
            #expect(model.canConfirmQuickDevelop)
            model.cancelQuickDevelop()
            #expect(model.developDestination == base && !model.developFolder.usesSubfolder)

            model.showDevelopPage()
            model.developFolder.usesSubfolder = true
            model.developFolder.subfolderName = ".."
            #expect(!model.canPerformDevelopPrimary && !model.canDevelopFrame(frames[0]))
            model.developFolder.usesSubfolder = false
            #expect(model.canPerformDevelopPrimary && model.developDestination == base)
        }
    }

    @Test func aDevelopAsksOnlyWhereTheDialogShows() async throws {
        try await Self.withModel { model, frames, fixture in
            let jobs = FlagStateTests.capture(model)
            model.select(frames[2])
            for page in [WorkspacePage.settings, .rolls] {
                model.showWorkspacePage(page)
                #expect(model.workspacePage == page && !model.developAsksSettings)
                model.developSelection()
                model.askToDevelop([frames[3]])
                #expect(model.quickDevelop == nil && model.developTask == nil)
            }
            let card = Card(volume: URL(fileURLWithPath: "/Volumes/Untitled"), name: "Untitled", rawCount: 0)
            model.showWorkspacePage(.roll)
            model.importSession = .reviewing(ImportReview(card: card, frames: [], settings: CullSettings()))
            defer { model.importSession = .idle }
            #expect(model.workspacePage == .importReview && !model.developAsksSettings)
            model.developSelection()
            #expect(model.quickDevelop == nil && model.developTask == nil)
            model.importSession = .idle
            #expect(model.workspacePage == .roll && model.quickDevelop == nil && jobs.runs.isEmpty)

            model.askToDevelop([frames[0], frames[1]])
            model.quickDevelop?.output.quality = model.output.quality == 60 ? 61 : 60
            let asked = model.quickDevelop
            model.askToDevelop([frames[2]])
            model.developSelection()
            #expect(model.quickDevelop == asked && asked != nil)
            #expect(model.developTask == nil && jobs.runs.isEmpty)
        }
    }

    @Test func theDialogStaysThroughACopyBehindTheRollAndGoesWithAReview() async throws {
        try await Self.withModel { model, frames, fixture in
            let card = Card(volume: URL(fileURLWithPath: "/Volumes/Untitled"), name: "Untitled", rawCount: 2)
            let review = ImportReview(card: card, frames: [], settings: CullSettings())
            let folder = fixture.folder.appendingPathComponent("Imported")
            defer { model.importSession = .idle }
            model.askToDevelop([frames[0]])
            let asked = try #require(model.quickDevelop)
            model.importSession = .copying(review, folder: folder, done: 0, of: 2)
            #expect(model.workspacePage == .roll && model.quickDevelop == asked)
            model.importSession = .copying(review, folder: folder, done: 1, of: 2)
            model.importSession = .copying(review, folder: folder, done: 2, of: 2)
            #expect(model.workspacePage == .roll && model.quickDevelop == asked)
            model.importSession = .idle
            #expect(model.quickDevelop == asked)

            model.importSession = .reviewing(review)
            #expect(model.workspacePage == .importReview && model.quickDevelop == nil)
        }
    }

    @Test func theDialogGoesWhenTheViewUnderItChanges() async throws {
        try await Self.withModel { model, frames, fixture in
            model.select(frames[3])
            model.askToDevelop([frames[3]])
            model.openFrame()
            #expect(model.isFrameOpen && model.quickDevelop == nil)
            model.askToDevelop([frames[3]])
            model.showRoll()
            #expect(!model.isFrameOpen && model.quickDevelop == nil)
            model.askToDevelop([frames[3]])
            model.showFrame()
            #expect(model.isFrameOpen && model.quickDevelop == nil)
            model.askToDevelop([frames[3]])
            model.closeFrame()
            #expect(!model.isFrameOpen && model.quickDevelop == nil && model.developTask == nil)
        }
    }

    @Test func theMenuBarLeavesTheRollAloneUnderTheDialog() async throws {
        try await Self.withModel { model, frames, fixture in
            model.select(frames[2])
            let before = model.menuState
            #expect(!before.isAskingToDevelop && before.actsOnRoll && before.actsOnFrames)
            #expect(before.canFlag && before.canOpenFrame && before.canDevelopFrame)
            let changes = ClipboardMenuStateTests.Changes()
            changes.observe { _ = model.menuState }
            model.askToDevelop([frames[2]])
            #expect(changes.count == 1 && model.isAskingToDevelop)
            let up = model.menuState
            #expect(up.isAskingToDevelop && !up.actsOnRoll && !up.actsOnFrames && up.page == .roll)

            changes.observe { _ = model.menuState }
            model.quickDevelop?.output.quality = model.output.quality == 60 ? 61 : 60
            model.quickDevelop?.output.grain = model.output.grain == .off ? .natural : .off
            model.quickDevelop?.folder.base = fixture.folder.appendingPathComponent("Elsewhere")
            #expect(changes.count == 1 && model.menuState == up)

            model.cancelQuickDevelop()
            #expect(changes.count == 2 && !model.isAskingToDevelop && model.menuState == before)
        }
    }

    @Test func theDialogGoesWhenAnotherRollOpens() async throws {
        try await Self.withModel { model, frames, fixture in
            let other = fixture.folder.appendingPathComponent("Roll B")
            try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
            for index in AutoDecisionStateTests.names.indices {
                try writeSequenceHeader(other.appendingPathComponent(AutoDecisionStateTests.names[index]),
                                        captured: AutoDecisionStateTests.captured(index), tail: Data(UUID().uuidString.utf8))
            }
            model.askToDevelop([frames[0], frames[1]])
            #expect(model.quickDevelop != nil)
            await model.open(other)
            if let restoration = model.manualRestoreTask { await restoration.value }
            #expect(model.roll?.folder.lastPathComponent == "Roll B" && model.quickDevelop == nil && !model.isAskingToDevelop)
        }
    }

    #if DEBUG
    @Test func theDialogGoesWithTheRollAndFollowsDevelopsOwnRule() async throws {
        try await Self.withModel { model, frames, fixture in
            let jobs = FlagStateTests.capture(model)
            model.askToDevelop([frames[0], frames[1]])
            #expect(model.quickDevelop != nil)
            model.showDevelopPage()
            #expect(model.quickDevelop == nil && model.workspacePage == .develop)
            model.closeDevelopPage()
            model.askToDevelop([frames[0], frames[1]])
            model.showWorkspacePage(.settings)
            #expect(model.quickDevelop == nil)
            model.showWorkspacePage(.roll)

            model.developPhase = .developing(DevelopProgress(total: 1))
            model.askToDevelop([frames[0]])
            #expect(model.quickDevelop == nil)
            model.developPhase = .idle
            let stranger = Frame(id: 99, url: fixture.folder.appendingPathComponent("Elsewhere/DSC9.ARW"), info: ARWFrameInfo())
            model.askToDevelop([stranger])
            model.askToDevelop([])
            #expect(model.quickDevelop == nil)

            model.askToDevelop([frames[0], frames[1]])
            model.developPhase = .developing(DevelopProgress(total: 1))
            #expect(!model.canConfirmQuickDevelop)
            model.confirmQuickDevelop()
            #expect(model.quickDevelop != nil && model.developTask == nil && jobs.runs.isEmpty)
            model.developPhase = .idle
            #expect(model.canConfirmQuickDevelop)

            model.dropFrames([frames[7].url])
            #expect(model.quickDevelop == nil && model.roll?.frames.count == frames.count - 1)
        }
    }
    #endif
}

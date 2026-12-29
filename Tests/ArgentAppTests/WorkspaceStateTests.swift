import AppKit
@testable import ArgentRoll
import Foundation
import SwiftUI
import Testing
@testable import ArgentApp

@MainActor @Suite(.serialized) struct WorkspaceStateTests {
    private static func withRoll(raws: Int = 3, _ body: @MainActor (RollModel) async throws -> Void) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("argent-workspace-\(UUID().uuidString)")
        let roll = folder.appendingPathComponent("Workspace roll"), library = folder.appendingPathComponent("Library")
        for directory in [roll, library] { try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true) }
        defer { try? FileManager.default.removeItem(at: folder) }
        for index in 0..<raws { try writeHeader(roll.appendingPathComponent("DSC\(index + 1).ARW")) }
        let model = RollModel(bookmarks: BookmarkStore(file: folder.appendingPathComponent("bookmarks.json"), securityScoped: false),
                              stocksDirectory: library, decisions: AutoDecisionStore(library: library), flagStore: FlagStore(library: library),
                              recipeLibrary: library, previewCache: folder.appendingPathComponent("Linear Previews"), digestsFile: nil,
                              presetStore: PresetStore(folder: folder.appendingPathComponent("Presets", isDirectory: true)))
        await model.open(roll)
        try await body(model)
        await model.flagSave?.value
    }

    private static func writeHeader(_ url: URL) throws {
        func u16(_ value: Int) -> [UInt8] { [UInt8(value & 255), UInt8(value >> 8 & 255)] }
        func u32(_ value: Int) -> [UInt8] { (0..<4).map { UInt8(value >> (8 * $0) & 255) } }
        let exif = 8 + 2 + 12 + 4
        var bytes = [UInt8]([0x49, 0x49]) + u16(42) + u32(8)
        bytes += u16(1) + u16(0x8769) + u16(4) + u32(1) + u32(exif) + u32(0)
        bytes += u16(1) + u16(0x8827) + u16(3) + u32(1) + u16(100) + u16(0) + u32(0)
        try (Data(bytes) + Data(UUID().uuidString.utf8)).write(to: url, options: .atomic)
    }

    @Test func withAdjustOpenTheTitleStripKeepsItsClicks() async throws {
        try await Self.withRoll { model in
            let wasShown = model.isAdjustmentsShown
            defer { model.isAdjustmentsShown = wasShown }
            model.selection = try #require(model.roll?.frames.first?.id)
            model.openFrame()
            model.isAdjustmentsShown = true

            _ = NSApplication.shared
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1280, height: 860), styleMask: [.titled, .fullSizeContentView],
                                  backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            window.contentView = NSHostingView(rootView: ContentView().environment(model))

            @MainActor func scrollViews(in view: NSView) -> [NSScrollView] {
                (view as? NSScrollView).map { [$0] } ?? view.subviews.flatMap(scrollViews)
            }
            @MainActor func isInTheInspectorsColumn(_ view: NSScrollView) -> Bool {
                view.convert(view.bounds, to: nil).minX > 800
            }
            let root = try #require(window.contentView?.superview)
            var panel: NSScrollView?
            for _ in 0..<200 where panel == nil {
                root.layoutSubtreeIfNeeded()
                panel = scrollViews(in: root).first(where: isInTheInspectorsColumn)
                try await Task.sleep(for: .milliseconds(10))
            }
            let scroller = try #require(panel, "no scroll view in the inspector's column")
            let column = scroller.convert(scroller.bounds, to: nil)
            #expect(column.maxY <= window.frame.height - Graphite.Metric.titleStripHeight, "the panel's scroll view runs under the title strip")

            for x in stride(from: column.minX + 8, through: column.maxX - 8, by: 40) {
                let point = NSPoint(x: x, y: window.frame.height - Graphite.Metric.titleStripHeight / 2)
                var view = root.hitTest(point)
                while let found = view {
                    #expect(!(found is NSScrollView), "a click at \(point) goes to the scroll view")
                    view = found.superview
                }
            }
        }
    }

    @Test func openingAFrameKeepsTheTitleStripsButtonsWhateverThereIsRoomFor() async throws {
        try await Self.withRoll { model in
            model.selection = try #require(model.roll?.frames.first?.id)
            _ = NSApplication.shared
            @MainActor func pickers(in view: NSView) -> [NSSegmentedControl] {
                (view as? NSSegmentedControl).map { [$0] } ?? view.subviews.flatMap(pickers)
            }
            var besideThePicker: [CGFloat] = []
            for width in [CGFloat(1440), 1000] {
                let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: Graphite.Metric.titleStripHeight),
                                      styleMask: [.titled], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                defer { window.close() }
                let host = NSHostingView(rootView: WorkspaceTopBar().environment(model).environment(\._accessibilityReduceMotion, true))
                window.contentView = host
                @MainActor func picker() throws -> NSSegmentedControl {
                    host.layoutSubtreeIfNeeded()
                    let found = pickers(in: host)
                    #expect(found.count == 1, "the forms tried on are only measured")
                    return try #require(found.first)
                }
                let onRoll = try picker()
                model.openFrame()
                #expect(try picker() === onRoll)
                besideThePicker.append(width - onRoll.convert(onRoll.bounds, to: nil).maxX)
                model.closeFrame()
                #expect(try picker() === onRoll)
            }
            #expect(besideThePicker[1] < besideThePicker[0] - 40, "symbols alone where the titles don't fit: \(besideThePicker)")
        }
    }

    @Test func withoutARollTheWorkspaceIsRollsUntilSettingsIsAskedFor() {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("argent-workspace-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let model = RollModel(bookmarks: BookmarkStore(file: folder.appendingPathComponent("bookmarks.json"), securityScoped: false),
                              stocksDirectory: folder, decisions: AutoDecisionStore(library: folder), flagStore: FlagStore(library: folder),
                              recipeLibrary: folder, previewCache: folder.appendingPathComponent("Linear Previews"), digestsFile: nil,
                              presetStore: PresetStore(folder: folder.appendingPathComponent("Presets", isDirectory: true)))
        #expect(model.workspacePage == .rolls)
        model.showWorkspacePage(.settings)
        #expect(model.workspacePage == .settings)
        model.showRoll()
        #expect(model.workspacePage == .rolls)
        model.showDevelopPage()
        #expect(model.workspacePage == .rolls)
    }

    @Test func theDevelopPageOpensFromTheRollAndGoesBackToWhereItWasLeft() async throws {
        try await Self.withRoll { model in
            let frames = try #require(model.roll?.frames)
            model.toggleDevelopPage()
            #expect(model.workspacePage == .develop && !model.isFrameOpen)
            model.toggleDevelopPage()
            #expect(model.workspacePage == .roll && !model.isFrameOpen)

            model.selection = frames[0].id
            model.showFrame()
            model.showDevelopPage()
            #expect(model.workspacePage == .develop && !model.isFrameOpen && model.selection == frames[0].id)
            let title = WorkspaceTopBar.context(model)
            #expect(title.title == "Workspace roll" && title.subtitle == "3 frames")
            model.selection = frames[2].id
            model.showWorkspacePage(.settings)
            model.toggleDevelopPage()
            #expect(model.workspacePage == .develop)
            model.closeDevelopPage()
            #expect(model.workspacePage == .roll && model.isFrameOpen && model.shownFrame?.id == frames[2].id)

            model.showRoll()
            model.showDevelopPage()
            model.selection = frames[1].id
            model.openFrame()
            #expect(model.workspacePage == .roll && model.isFrameOpen && model.shownFrame?.id == frames[1].id)
            model.showDevelopPage()
            model.showRoll()
            #expect(model.workspacePage == .roll && !model.isFrameOpen)

            model.showDevelopPage()
            model.isIssueDetailsShown = true
            model.closeDevelopPage()
            #expect(!model.isIssueDetailsShown)
        }
    }

    @Test func theRailMovesBetweenTheSheetTheFrameAndItsTools() async throws {
        try await Self.withRoll { model in
            #expect(model.workspacePage == .roll)
            #expect(!model.isFrameOpen)

            model.showFrame()
            #expect(model.isFrameOpen)
            model.showRoll()
            #expect(!model.isFrameOpen)

            model.isAdjustmentsShown = false
            model.toggleAdjust()
            #expect(model.isFrameOpen && model.isAdjustmentsShown)
            model.toggleAdjust()
            #expect(model.isFrameOpen && !model.isAdjustmentsShown)

            model.showWorkspacePage(.settings)
            model.toggleAdjust()
            #expect(model.workspacePage == .roll && model.isAdjustmentsShown)

            model.isStockPanelShown = false
            model.showWorkspacePage(.rolls)
            model.toggleStockPanel()
            #expect(model.workspacePage == .roll && model.isStockPanelShown)
            model.toggleStockPanel()
            #expect(!model.isStockPanelShown)

            model.isSplitComparing = true
            model.showRoll()
            #expect(!model.isSplitComparing)
        }
    }

    @Test func leavingRollsForTheRollLetsGoOfAFailedOpensLine() async throws {
        try await Self.withRoll { model in
            model.showWorkspacePage(.rolls)
            model.message = "Gone roll is not available"
            model.showRoll()
            #expect(model.message == nil)

            model.message = "Drop a folder or a card, not single files"
            model.showWorkspacePage(.settings)
            model.showWorkspacePage(.roll)
            #expect(model.message == "Drop a folder or a card, not single files")
        }
    }

    @Test func aRollThatCannotBeReachedIsMarkedUntilItOpensAgain() async throws {
        try await Self.withRoll { model in
            let first = try #require(model.roll?.folder)
            let gone = first.deletingLastPathComponent().appendingPathComponent("Gone roll")
            try FileManager.default.createDirectory(at: gone, withIntermediateDirectories: true)
            try Self.writeHeader(gone.appendingPathComponent("DSC1.ARW"))
            await model.open(gone)
            await model.open(first)
            let recent = try #require(model.recents.first { $0.name == "Gone roll" })
            try FileManager.default.removeItem(at: gone)

            model.openRecent(path: recent.path)
            #expect(model.message == "Gone roll is not available")

            let entry = try #require(model.library.first { $0.name == "Gone roll" })
            model.message = nil
            model.openLibraryRoll(id: entry.id)
            #expect(model.message == "Gone roll is not available")
            #expect(model.unavailableRolls == [entry.id])
            try FileManager.default.createDirectory(at: gone, withIntermediateDirectories: true)
            try Self.writeHeader(gone.appendingPathComponent("DSC1.ARW"))
            await model.open(gone)
            #expect(model.unavailableRolls.isEmpty)
        }
    }

    @Test func aRollOpeningShowsItsSheetWhateverPageWasUp() async throws {
        try await Self.withRoll { model in
            model.showWorkspacePage(.rolls)
            await model.open(model.roll!.folder)
            #expect(model.workspacePage == .roll)
        }
    }

    @Test func theTitleNamesTheRollAndWhatTheSheetShows() async throws {
        try await Self.withRoll { model in
            let sheet = WorkspaceTopBar.context(model)
            #expect(sheet.title == "Workspace roll")
            #expect(sheet.subtitle == "3 frames")
            #expect(sheet.badge == nil)
            #expect(sheet.detail == RollHeading.subtitle(model))
        }
    }

    @Test func autoReadyBrieflyJoinsTheRollOrFrameSubtitle() async throws {
        try await FlagStateTests.withRoll { fixture in
            let model = FlagStateTests.model(fixture), gate = MeasurementGate()
            _ = try await FlagStateTests.open(fixture, in: model, through: gate)
            defer { AutoDecisionStateTests.close(model, gate) }
            _ = try #require(await model.settledDecision())
            for inFrame in [false, true] {
                if inFrame { model.openFrame() }
                let idle = WorkspaceTopBar.context(model)
                let ready = WorkspaceTopBar.context(model, showsReady: true)
                #expect(ready.subtitle == idle.subtitle + " · Auto ready")
                #expect(ready.detail == idle.detail + " · Auto ready")
                #expect(!idle.subtitle.contains("Auto"))
            }
            model.isBalanced = false
            #expect(WorkspaceTopBar.context(model, showsReady: true).subtitle.hasSuffix(" · Balancing roll…"))
        }
    }

    @Test func inTheFrameViewTheTitleSaysWhereTheFrameIsAndWhatSetsItApart() async throws {
        try await Self.withRoll { model in
            model.selection = 1
            model.openFrame()
            let frame = try #require(model.shownFrame)
            #expect(WorkspaceTopBar.context(model).subtitle == "2 of 3 · \(frame.name)")

            model.setRatedAt(.oneStopUnder, for: frame)
            #expect(WorkspaceTopBar.context(model).subtitle == "2 of 3 · \(frame.name) · Own settings")
            #expect(WorkspaceTopBar.context(model).detail.hasPrefix("\(frame.name), "))

            model.clearOverrides(for: frame)
            #expect(WorkspaceTopBar.context(model).subtitle == "2 of 3 · \(frame.name)")

            model.setFlag(true, for: frame)
            #expect(model.isFlagged(frame))
            #expect(WorkspaceTopBar.context(model).subtitle == "2 of 3 · \(frame.name) · Flagged")
            #expect(WorkspaceTopBar.context(model).shortSubtitle == "\(frame.name) · Flagged")
            #expect(WorkspaceTopBar.context(model).badge == nil)
        }
    }

    @Test func returningToRollViaTheRailPreservesOpenFrameAndAdjustAndPopsOnSecondClick() async throws {
        try await Self.withRoll { model in
            let frames = try #require(model.roll?.frames)
            model.selection = frames[1].id
            model.toggleAdjust()
            #expect(model.workspacePage == .roll && model.isFrameOpen && model.isAdjustmentsShown)

            model.showDevelopPage()
            #expect(model.workspacePage == .develop && !model.isFrameOpen)
            model.selectRailRoll()
            #expect(model.workspacePage == .roll && model.isFrameOpen && model.isAdjustmentsShown)
            #expect(model.shownFrame?.id == frames[1].id)

            model.showDevelopPage()
            model.showWorkspacePage(.settings)
            model.selectRailRoll()
            #expect(model.workspacePage == .roll && model.isFrameOpen && model.shownFrame?.id == frames[1].id)

            model.showWorkspacePage(.settings)
            model.showDevelopPage()
            #expect(model.workspacePage == .develop && !model.isFrameOpen)
            model.selectRailRoll()
            #expect(model.workspacePage == .roll && model.isFrameOpen && model.isAdjustmentsShown)
            #expect(model.shownFrame?.id == frames[1].id)

            model.showWorkspacePage(.rolls)
            model.showDevelopPage()
            #expect(model.workspacePage == .develop && !model.isFrameOpen)
            model.selectRailRoll()
            #expect(model.workspacePage == .roll && model.isFrameOpen && model.isAdjustmentsShown)
            #expect(model.shownFrame?.id == frames[1].id)

            model.showDevelopPage()
            model.showWorkspacePage(.settings)
            model.showDevelopPage()
            model.selectRailRoll()
            #expect(model.workspacePage == .roll && model.isFrameOpen && model.shownFrame?.id == frames[1].id)

            model.showWorkspacePage(.settings)
            model.showDevelopPage()
            model.toggleStockPanel()
            #expect(model.workspacePage == .roll && !model.isFrameOpen && model.isStockPanelShown)
            model.showWorkspacePage(.settings)
            model.selectRailRoll()
            #expect(model.workspacePage == .roll && !model.isFrameOpen)

            model.showFrame()
            #expect(model.workspacePage == .roll && model.isFrameOpen && model.shownFrame?.id == frames[1].id)

            model.showWorkspacePage(.rolls)
            model.selectRailRoll()
            #expect(model.workspacePage == .roll && model.isFrameOpen && model.shownFrame?.id == frames[1].id)

            model.showWorkspacePage(.settings)
            model.selectRailRoll()
            #expect(model.workspacePage == .roll && model.isFrameOpen && model.shownFrame?.id == frames[1].id)

            model.selectRailRoll()
            #expect(model.workspacePage == .roll && !model.isFrameOpen)

            model.showWorkspacePage(.settings)
            model.showDevelopPage()
            model.selectRailRoll()
            #expect(model.workspacePage == .roll && !model.isFrameOpen)

            model.selectRailRoll()
            #expect(model.workspacePage == .roll && !model.isFrameOpen)
        }
    }

    @Test func settingsRemembersAndReturnsToThePageItWasOpenedOver() async throws {
        try await Self.withRoll { model in
            let frames = try #require(model.roll?.frames)
            model.selection = frames[2].id
            model.showFrame()

            model.toggleSettingsPage()
            #expect(model.workspacePage == .settings)
            model.toggleSettingsPage()
            #expect(model.workspacePage == .roll && model.isFrameOpen && model.shownFrame?.id == frames[2].id)

            model.showDevelopPage()
            model.showWorkspacePage(.settings)
            #expect(model.workspacePage == .settings)
            model.closeSettingsPage()
            #expect(model.workspacePage == .develop)
            model.selectRailRoll()
            #expect(model.workspacePage == .roll && model.isFrameOpen && model.shownFrame?.id == frames[2].id)

            model.showWorkspacePage(.rolls)
            model.toggleSettingsPage()
            #expect(model.workspacePage == .settings)
            model.closeSettingsPage()
            #expect(model.workspacePage == .rolls)
        }
    }

    @Test func railHoverTooltipIsSingleLineAtRestAndAddsSecondLineOnlyForLiveStatus() async throws {
        try await Self.withRoll { model in
            #expect(RailTooltip.content(for: .back, model: model) == RailTooltip(title: "Contact Sheet", shortcut: "⌘↑", status: nil))
            #expect(RailTooltip.content(for: .rolls, model: model) == RailTooltip(title: "Rolls", shortcut: nil, status: nil))
            #expect(RailTooltip.content(for: .roll, model: model) == RailTooltip(title: "Roll", shortcut: nil, status: nil))
            #expect(RailTooltip.content(for: .develop, model: model) == RailTooltip(title: "Develop", shortcut: "⌘D", status: nil))
            #expect(RailTooltip.content(for: .settings, model: model) == RailTooltip(title: "Settings", shortcut: "⌘,", status: nil))

            var progress = DevelopProgress(total: 12)
            let frames = try #require(model.roll?.frames)
            progress.record(.developed(frames[0].url))
            progress.record(.developed(frames[1].url))
            model.developPhase = .developing(progress)
            #expect(RailTooltip.content(for: .develop, model: model).status == "Developing 2 of 12")
            model.showDevelopPage()
            #expect(RailTooltip.content(for: .develop, model: model).status == nil)

            model.developPhase = .idle
            model.lastDevelop = DevelopReport(frames: frames, outcomes: [.developed(frames[0].url), .stopped, .stopped],
                                              destination: FileManager.default.temporaryDirectory)
            model.selectRailRoll()
            #expect(RailTooltip.content(for: .develop, model: model).status == "Stopped · 2 left")
        }
    }

    @Test func settingsRailTooltipFollowsActiveModelPackPhaseAndDownloadPercentage() async throws {
        try await Self.withRoll { model in
            let (stream, continuation) = AsyncStream<MaskModelPack.Step>.makeStream()
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("argent-rail-pack-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: folder) }
            model.maskModels.folder = { folder }
            model.maskModels.installer = { _, _, report in
                for await step in stream {
                    report(step)
                }
            }

            @MainActor func waitFor(_ predicate: @MainActor () -> Bool) async throws {
                let deadline = Date().addingTimeInterval(5)
                while !predicate() {
                    guard Date() < deadline else { Issue.record("timed out waiting for model pack phase"); return }
                    try await Task.sleep(for: .milliseconds(5))
                }
            }

            model.maskModels.start()
            continuation.yield(.downloading(0.5))
            try await waitFor { RailTooltip.content(for: .settings, model: model).status == "Downloading · 50%" }
            continuation.yield(.downloading(1.0))
            try await waitFor { RailTooltip.content(for: .settings, model: model).status == "Downloading · 100%" }
            continuation.yield(.checking)
            try await waitFor { RailTooltip.content(for: .settings, model: model).status == "Checking the download…" }
            continuation.yield(.unpacking)
            try await waitFor { RailTooltip.content(for: .settings, model: model).status == "Installing…" }
            continuation.yield(.done)
            try await waitFor { model.maskModels.phase == .running(.done) }
            #expect(RailTooltip.content(for: .settings, model: model).status == "Installing…")

            model.showWorkspacePage(.settings)
            #expect(RailTooltip.content(for: .settings, model: model).status == nil)

            continuation.finish()
            try await waitFor { !model.maskModels.isRunning }
        }
    }

    @Test func rollsWorkspaceAlwaysSitsBesideAppRailOverTransparentChrome() async throws {
        try await Self.withRoll { model in
            model.showWorkspacePage(.rolls)

            _ = NSApplication.shared
            let size = NSSize(width: 1280, height: 860)
            let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled, .fullSizeContentView],
                                  backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            window.contentView = NSHostingView(rootView: ContentView().environment(model))

            @MainActor func scrollViews(in view: NSView) -> [NSScrollView] {
                (view as? NSScrollView).map { [$0] } ?? view.subviews.flatMap(scrollViews)
            }
            let root = try #require(window.contentView?.superview)
            let inset = Graphite.Metric.workspaceInset

            @MainActor func waitForScroll(minX expectedMinX: CGFloat) async throws -> NSRect {
                for _ in 0..<200 {
                    root.layoutSubtreeIfNeeded()
                    if let scroller = scrollViews(in: root).first {
                        let rect = scroller.convert(scroller.bounds, to: nil).intersection(window.contentLayoutRect)
                        if abs(rect.minX - expectedMinX) < 1 { return rect }
                    }
                    try await Task.sleep(for: .milliseconds(10))
                }
                root.layoutSubtreeIfNeeded()
                let scroller = try #require(scrollViews(in: root).first, "no scroll view on Rolls")
                return scroller.convert(scroller.bounds, to: nil).intersection(window.contentLayoutRect)
            }

            let rect = try await waitForScroll(minX: Graphite.Metric.railWidth)
            #expect(abs(rect.minX - Graphite.Metric.railWidth) < 1)
            #expect(abs(rect.maxX - (size.width - inset)) < 1)
            #expect(abs(rect.minY - inset) < 1)
            #expect(rect.maxY <= size.height - Graphite.Metric.titleStripHeight)
        }
    }
}

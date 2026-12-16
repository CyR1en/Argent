import AppKit
@testable import ArgentRoll
import Foundation
import SwiftUI
import Testing
@testable import ArgentApp

/// The Graphite shell read from the model: the rail's pages, views and tools, and what the title
/// strip says about the roll and the open frame.
@MainActor @Suite(.serialized) struct WorkspaceStateTests {
    /// A model without stocks over a roll of `raws` header-only raws, its bookmarks, recipes and
    /// flags in a folder of the run's own.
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

    /// A raw's header alone, of a unique size so no two runs share a digest: enough for the scan.
    private static func writeHeader(_ url: URL) throws {
        func u16(_ value: Int) -> [UInt8] { [UInt8(value & 255), UInt8(value >> 8 & 255)] }
        func u32(_ value: Int) -> [UInt8] { (0..<4).map { UInt8(value >> (8 * $0) & 255) } }
        let exif = 8 + 2 + 12 + 4
        var bytes = [UInt8]([0x49, 0x49]) + u16(42) + u32(8)
        bytes += u16(1) + u16(0x8769) + u16(4) + u32(1) + u32(exif) + u32(0)
        bytes += u16(1) + u16(0x8827) + u16(3) + u32(1) + u16(100) + u16(0) + u32(0)
        try (Data(bytes) + Data(UUID().uuidString.utf8)).write(to: url, options: .atomic)
    }

    /// The inspector's scroll view ran up under the window's title bar, where its clip hid it but
    /// did not stop it taking clicks: with Adjust open, Compare and Develop did nothing (2026-11-05),
    /// as with the zoomed photograph before it (2026-11-04). The title strip comes first. Since 2026-11-17 the panel's
    /// head, its heading, histogram and tabs, stands over the scroll view, which begins under them and no longer reaches
    /// the strip; the strip's clicks are asked for all the same, across the inspector's column.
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
            // What makes this a test of anything: the panel is up, and its scroll view is in its column.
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
        // Roll in the rail without a roll still shows Rolls.
        model.showRoll()
        #expect(model.workspacePage == .rolls)
        // And so does its Develop page.
        model.showDevelopPage()
        #expect(model.workspacePage == .rolls)
    }

    /// Develop in the rail: the roll's Develop page, from the sheet or the frame view, which closing it goes back
    /// to; a frame opened from its grid opens on the roll.
    @Test func theDevelopPageOpensFromTheRollAndGoesBackToWhereItWasLeft() async throws {
        try await Self.withRoll { model in
            let frames = try #require(model.roll?.frames)
            model.toggleDevelopPage()
            #expect(model.workspacePage == .develop && !model.isFrameOpen)
            model.toggleDevelopPage()
            #expect(model.workspacePage == .roll && !model.isFrameOpen)

            // From the frame view the frame closes under the page's grid, and the page's close goes back to the
            // frame view, on the frame selected in the grid by then.
            model.selection = frames[0].id
            model.showFrame()
            model.showDevelopPage()
            #expect(model.workspacePage == .develop && !model.isFrameOpen && model.selection == frames[0].id)
            // The title names the roll and the frames the page shows, never the frame that was open.
            let title = WorkspaceTopBar.context(model)
            #expect(title.title == "Workspace roll" && title.subtitle == "3 frames")
            model.selection = frames[2].id
            // Settings over the page, then the rail's Develop: the page again, with the same way back.
            model.showWorkspacePage(.settings)
            model.toggleDevelopPage()
            #expect(model.workspacePage == .develop)
            model.closeDevelopPage()
            #expect(model.workspacePage == .roll && model.isFrameOpen && model.shownFrame?.id == frames[2].id)

            // A frame opened from the grid opens on the roll.
            model.showRoll()
            model.showDevelopPage()
            model.selection = frames[1].id
            model.openFrame()
            #expect(model.workspacePage == .roll && model.isFrameOpen && model.shownFrame?.id == frames[1].id)
            // The rail's Roll from the page is the sheet, whatever the page was opened from.
            model.showDevelopPage()
            model.showRoll()
            #expect(model.workspacePage == .roll && !model.isFrameOpen)

            // The Details popover goes with its page.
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

            // Adjust from the sheet opens the selected frame with its inspector.
            model.isAdjustmentsShown = false
            model.toggleAdjust()
            #expect(model.isFrameOpen && model.isAdjustmentsShown)
            model.toggleAdjust()
            #expect(model.isFrameOpen && !model.isAdjustmentsShown)

            // Settings, then Adjust: back to the roll with the inspector rather than closing it.
            model.showWorkspacePage(.settings)
            model.toggleAdjust()
            #expect(model.workspacePage == .roll && model.isAdjustmentsShown)

            // Stock from another page opens the panel on the roll; again closes it.
            model.isStockPanelShown = false
            model.showWorkspacePage(.rolls)
            model.toggleStockPanel()
            #expect(model.workspacePage == .roll && model.isStockPanelShown)
            model.toggleStockPanel()
            #expect(!model.isStockPanelShown)

            // The split comparison is the frame view's and ends with it.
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

            // A line over the roll itself stays until closed, whatever page the rail shows next.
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

            // On the Rolls page the roll is marked, and a click tries again.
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
            // Its detail is the whole line the heading gave.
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

            // A flagged frame says so on its own line; no badge sits by the roll's name.
            model.setFlag(true, for: frame)
            #expect(model.isFlagged(frame))
            #expect(WorkspaceTopBar.context(model).subtitle == "2 of 3 · \(frame.name) · Flagged")
            // A narrow title keeps the name and the flag before the place in the roll.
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

            // Develop -> Roll restores the open frame and keeps Adjust open.
            model.showDevelopPage()
            #expect(model.workspacePage == .develop && !model.isFrameOpen)
            model.selectRailRoll()
            #expect(model.workspacePage == .roll && model.isFrameOpen && model.isAdjustmentsShown)
            #expect(model.shownFrame?.id == frames[1].id)

            // Develop -> Settings -> Roll also restores the open frame.
            model.showDevelopPage()
            model.showWorkspacePage(.settings)
            model.selectRailRoll()
            #expect(model.workspacePage == .roll && model.isFrameOpen && model.shownFrame?.id == frames[1].id)

            // Frame -> Settings -> Develop -> Roll saves the open frame before Develop closes it.
            model.showWorkspacePage(.settings)
            model.showDevelopPage()
            #expect(model.workspacePage == .develop && !model.isFrameOpen)
            model.selectRailRoll()
            #expect(model.workspacePage == .roll && model.isFrameOpen && model.isAdjustmentsShown)
            #expect(model.shownFrame?.id == frames[1].id)

            // Frame -> Rolls -> Develop -> Roll also saves the open frame before Develop closes it.
            model.showWorkspacePage(.rolls)
            model.showDevelopPage()
            #expect(model.workspacePage == .develop && !model.isFrameOpen)
            model.selectRailRoll()
            #expect(model.workspacePage == .roll && model.isFrameOpen && model.isAdjustmentsShown)
            #expect(model.shownFrame?.id == frames[1].id)

            // Frame -> Develop -> Settings -> Develop -> Roll preserves the saved return flag.
            model.showDevelopPage()
            model.showWorkspacePage(.settings)
            model.showDevelopPage()
            model.selectRailRoll()
            #expect(model.workspacePage == .roll && model.isFrameOpen && model.shownFrame?.id == frames[1].id)

            // Frame -> Settings -> Develop -> Stock Panel clears the Develop return flag when returning to the sheet,
            // so a subsequent Settings -> Roll stays on the contact sheet instead of reopening a frame.
            model.showWorkspacePage(.settings)
            model.showDevelopPage()
            model.toggleStockPanel()
            #expect(model.workspacePage == .roll && !model.isFrameOpen && model.isStockPanelShown)
            model.showWorkspacePage(.settings)
            model.selectRailRoll()
            #expect(model.workspacePage == .roll && !model.isFrameOpen)

            // Reopen the frame for the remaining room-memory assertions.
            model.showFrame()
            #expect(model.workspacePage == .roll && model.isFrameOpen && model.shownFrame?.id == frames[1].id)

            // Rolls -> Roll preserves the open frame.
            model.showWorkspacePage(.rolls)
            model.selectRailRoll()
            #expect(model.workspacePage == .roll && model.isFrameOpen && model.shownFrame?.id == frames[1].id)

            // Settings -> Roll preserves the open frame.
            model.showWorkspacePage(.settings)
            model.selectRailRoll()
            #expect(model.workspacePage == .roll && model.isFrameOpen && model.shownFrame?.id == frames[1].id)

            // Clicking active Roll while inside a frame pops back to the contact sheet.
            model.selectRailRoll()
            #expect(model.workspacePage == .roll && !model.isFrameOpen)

            // Sheet -> Settings -> Develop -> Roll stays on the contact sheet.
            model.showWorkspacePage(.settings)
            model.showDevelopPage()
            model.selectRailRoll()
            #expect(model.workspacePage == .roll && !model.isFrameOpen)

            // Clicking active Roll again on the contact sheet stays on the contact sheet.
            model.selectRailRoll()
            #expect(model.workspacePage == .roll && !model.isFrameOpen)
        }
    }

    @Test func settingsRemembersAndReturnsToThePageItWasOpenedOver() async throws {
        try await Self.withRoll { model in
            let frames = try #require(model.roll?.frames)
            model.selection = frames[2].id
            model.showFrame()

            // Opened over a single frame: toggling or closing Settings returns to that frame.
            model.toggleSettingsPage()
            #expect(model.workspacePage == .settings)
            model.toggleSettingsPage()
            #expect(model.workspacePage == .roll && model.isFrameOpen && model.shownFrame?.id == frames[2].id)

            // Opened over Develop: closing Settings returns to Develop, and Roll still restores the frame.
            model.showDevelopPage()
            model.showWorkspacePage(.settings)
            #expect(model.workspacePage == .settings)
            model.closeSettingsPage()
            #expect(model.workspacePage == .develop)
            model.selectRailRoll()
            #expect(model.workspacePage == .roll && model.isFrameOpen && model.shownFrame?.id == frames[2].id)

            // Opened over Rolls: closing Settings returns to Rolls.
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

            // While Develop runs away from its page, Develop's tooltip adds the live frame count.
            var progress = DevelopProgress(total: 12)
            let frames = try #require(model.roll?.frames)
            progress.record(.developed(frames[0].url))
            progress.record(.developed(frames[1].url))
            model.developPhase = .developing(progress)
            #expect(RailTooltip.content(for: .develop, model: model).status == "Developing 2 of 12")
            // On Develop itself, the rail stays quiet.
            model.showDevelopPage()
            #expect(RailTooltip.content(for: .develop, model: model).status == nil)

            // Stopped develop away from Develop reports remaining count.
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
            // Uses actual download fraction (50%, 100%), not the scaled 0.92 ring fraction.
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

            // On Settings itself, the rail tooltip stays single-line.
            model.showWorkspacePage(.settings)
            #expect(RailTooltip.content(for: .settings, model: model).status == nil)

            continuation.finish()
            try await waitFor { !model.maskModels.isRunning }
        }
    }

    @Test func rollsWorkspaceFloatsOverTransparentChromeWithUniformInsets() async throws {
        try await Self.withRoll { model in
            let wasSideRail = AppearanceSettings.shared.rollsUseSideRail
            defer { AppearanceSettings.shared.rollsUseSideRail = wasSideRail }
            AppearanceSettings.shared.rollsUseSideRail = false
            model.showWorkspacePage(.rolls)
            #expect(RollsStyle.ground == Graphite.workspace)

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
                        let rect = scroller.convert(scroller.bounds, to: nil)
                        if abs(rect.minX - expectedMinX) < 1 { return rect }
                    }
                    try await Task.sleep(for: .milliseconds(10))
                }
                let scroller = try #require(scrollViews(in: root).first, "no scroll view on Rolls")
                return scroller.convert(scroller.bounds, to: nil)
            }

            let topNavRect = try await waitForScroll(minX: inset)
            #expect(abs(topNavRect.minX - inset) < 1)
            #expect(abs(topNavRect.maxX - (size.width - inset)) < 1)
            #expect(abs(topNavRect.minY - inset) < 1)
            #expect(topNavRect.maxY <= size.height - Graphite.Metric.titleStripHeight)

            AppearanceSettings.shared.rollsUseSideRail = true
            let sideRailRect = try await waitForScroll(minX: Graphite.Metric.railWidth)
            #expect(abs(sideRailRect.minX - Graphite.Metric.railWidth) < 1)
            #expect(abs(sideRailRect.maxX - (size.width - inset)) < 1)
            #expect(abs(sideRailRect.minY - inset) < 1)
        }
    }
}

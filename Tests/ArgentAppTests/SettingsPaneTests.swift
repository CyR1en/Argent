import AppKit
import ArgentCore
import ArgentRoll
import Foundation
import SwiftUI
import Testing
@testable import ArgentApp

@MainActor @Suite(.serialized) struct SettingsPaneTests {
    private static func withModel(_ body: @MainActor (RollModel) async throws -> Void) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("argent-settings-panes-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let library = folder.appendingPathComponent("Recipes", isDirectory: true)
        let model = RollModel(
            bookmarks: BookmarkStore(file: folder.appendingPathComponent("bookmarks.json"), securityScoped: false),
            stocksDirectory: folder,
            decisions: AutoDecisionStore(library: library),
            flagStore: FlagStore(library: library),
            recipeLibrary: library,
            previewCache: folder.appendingPathComponent("Linear Previews"),
            digestsFile: nil,
            presetStore: PresetStore(folder: folder.appendingPathComponent("Presets", isDirectory: true)),
            onboarding: OnboardingController(defaults: ScratchDefaults())
        )
        try await body(model)
    }

    @Test func everySectionIsOnAPane() {
        #expect(SettingsSection.appearance.pane == .appearance)
        #expect(SettingsSection.maskModels.pane == .models && SettingsSection.removeModel.pane == .models)
        #expect(SettingsSection.agents.pane == .agents)
        #expect(SettingsSection.appearance.isWholePane && SettingsSection.agents.isWholePane)
        #expect(!SettingsSection.maskModels.isWholePane && !SettingsSection.removeModel.isWholePane)
    }

    @Test func theIndexListsSevenPanesInThreeGroups() {
        #expect(SettingsPane.allCases == [.appearance, .workspace, .models, .develop, .agents, .updates, .about])
        #expect(SettingsPane.allCases.filter(\.startsGroup) == [.models, .updates])
        #expect(Set(SettingsPane.allCases.map(\.title)).count == 7 && Set(SettingsPane.allCases.map(\.symbol)).count == 7)
        for pane in SettingsPane.allCases {
            #expect(NSImage(systemSymbolName: pane.symbol, accessibilityDescription: nil) != nil, "\(pane.title) symbol")
            #expect(pane.note.isEmpty == (pane == .about), "\(pane.title) note")
        }
    }

    @Test func aSectionOpensItsPaneAndAPaneOpensAtItsTop() async throws {
        try await Self.withModel { model in
            #expect(model.settingsPane == .appearance)
            model.showSettings(section: .removeModel)
            #expect(model.workspacePage == .settings && model.settingsPane == .models)
            #expect(model.pendingSettingsSection == .removeModel)
            let asked = model.settingsTopRequests
            model.showSettings(pane: .about)
            #expect(model.workspacePage == .settings && model.settingsPane == .about)
            #expect(model.pendingSettingsSection == nil)
            model.showSettings(pane: .about)
            #expect(model.settingsPane == .about && model.settingsTopRequests == asked + 2)
        }
    }

    /// A pane's scroll view runs up under the title strip and keeps its distance from it as an inset, set as it is laid out. One
    /// moved while it came in kept the distance it had on the way, and its pane rested up to 7 points too high.
    @Test func aPaneComesInWithoutMovingTheScrollViewItIsIn() async throws {
        try await Self.withModel { model in
            model.onboarding.complete()
            _ = NSApplication.shared
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1280, height: 860),
                                  styleMask: [.titled, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            window.toolbar = NSToolbar(identifier: "settings-panes")
            window.toolbarStyle = .unified
            window.titlebarAppearsTransparent = true
            let host = NSHostingView(rootView: ContentView().environment(model))
            window.contentView = host
            window.makeKeyAndOrderFront(nil)
            func pane() throws -> (scroll: NSScrollView, place: CGRect) {
                func scrollers(_ view: NSView) -> [NSScrollView] {
                    (view as? NSScrollView).map { [$0] } ?? view.subviews.flatMap(scrollers)
                }
                let scroll = try #require(scrollers(host).first { $0.frame.width > 400 })
                return (scroll, scroll.convert(scroll.bounds, to: nil))
            }
            // One turn at a time: the suites beside this one wait for the main actor too, and some have a time limit.
            @MainActor func turn() async {
                ContextMenuTests.settle(host, turns: 1)
                await Task.yield()
            }
            model.showSettings(pane: .appearance)
            for _ in 0..<20 { await turn() }
            let still = try pane()
            let inset = still.scroll.contentInsets.top
            #expect(inset > 0)
            for next in [SettingsPane.workspace, .about, .workspace, .agents, .workspace] {
                model.settingsPane = next
                for _ in 0..<12 {
                    await turn()
                    let now = try pane()
                    #expect(now.place == still.place && now.scroll.contentInsets.top == inset, "\(next)")
                }
                let origin = try pane().scroll.contentView.bounds.minY
                #expect(origin == -inset, "\(next)")
            }
        }
    }

    @Test func aboutArgentLeavesASheetAndOnboardingAlone() async throws {
        try await Self.withModel { model in
            model.showOnboarding()
            #expect(model.onboarding.isPresented && model.isSheetShown && !model.onboarding.hasCompleted)
            let page = model.workspacePage, asked = model.settingsTopRequests
            #expect(!model.showSettings(pane: .about))
            #expect(model.onboarding.isPresented && !model.onboarding.hasCompleted)
            #expect(model.workspacePage == page && model.settingsPane == .appearance && model.settingsTopRequests == asked)

            model.showSettings(section: .maskModels)
            #expect(!model.onboarding.isPresented && model.onboarding.hasCompleted)
            #expect(model.workspacePage == .settings && model.settingsPane == .models)
            #expect(model.showSettings(pane: .about))
            #expect(model.workspacePage == .settings && model.settingsPane == .about)
        }
    }

    @Test func settingsReopensOnThePaneItWasLeftOn() async throws {
        try await Self.withModel { model in
            model.showSettings(pane: .updates)
            model.closeSettingsPage()
            #expect(model.workspacePage != .settings && model.settingsPane == .updates)
            model.toggleSettingsPage()
            #expect(model.workspacePage == .settings && model.settingsPane == .updates)
        }
    }

    @Test func appearanceNamesTheThemeAndTheVersionThatShows() {
        let settings = AppearanceSettings(defaults: ScratchDefaults(), systemIsDark: false)
        #expect(SettingsSummary.appearance(settings) == "Graphite, Dark")
        settings.setMode(.light)
        #expect(SettingsSummary.appearance(settings) == "Graphite, Light")
        settings.setMode(.system)
        #expect(SettingsSummary.appearance(settings) == "Graphite, Light")
        settings.setSystemIsDark(true)
        #expect(SettingsSummary.appearance(settings) == "Graphite, Dark")

        settings.selectDarkVersion("storm", of: "tokyo-night")
        #expect(SettingsSummary.appearance(settings) == "Tokyo Night, Storm")
        settings.setMode(.light)
        #expect(SettingsSummary.appearance(settings) == "Tokyo Night, Day")

        settings.selectTheme("nord")
        #expect(SettingsSummary.appearance(settings) == "Nord, Dark")
        settings.selectTheme("dracula")
        #expect(SettingsSummary.appearance(settings) == "Dracula, Alucard")
        settings.setMode(.dark)
        #expect(SettingsSummary.appearance(settings) == "Dracula")
    }

    @Test func noAppearanceLineSaysAThemesNameTwice() {
        let settings = AppearanceSettings(defaults: ScratchDefaults(), systemIsDark: false)
        for theme in ThemeCatalog.themes {
            for version in theme.dark {
                settings.selectDarkVersion(version.id, of: theme.id)
                for mode in [ThemeMode.light, .dark] {
                    settings.setMode(mode)
                    let line = SettingsSummary.appearance(settings)
                    #expect(line.hasPrefix(theme.name), "\(line)")
                    #expect(line != "\(theme.name), \(theme.name)", "\(line)")
                }
            }
        }
    }

    @Test func workspaceNamesTheSurround() {
        #expect(SettingsSummary.workspace(showsAmbientSurround: true) == "Ambient surround")
        #expect(SettingsSummary.workspace(showsAmbientSurround: false) == "Neutral surround")
    }

    @Test func modelsSayADownloadThenAFailureThenWhatIsInstalled() {
        // A percentage as this locale writes it: "42%" here, "42 %" in others.
        func percent(_ fraction: Double) -> String { fraction.formatted(.percent.precision(.fractionLength(0))) }
        #expect(SettingsSummary.models([(.idle, false), (.idle, false)]) == "None installed")
        #expect(SettingsSummary.models([(.done, true), (.idle, false)]) == "1 of 2 installed")
        #expect(SettingsSummary.models([(.idle, true), (.done, true)]) == "Both installed")
        #expect(SettingsSummary.models([(.idle, true), (.failed("The download stopped"), false)]) == "Download failed")
        #expect(SettingsSummary.models([(.failed("The download stopped"), false), (.running(.downloading(0.42)), false)])
            == "Downloading, \(percent(0.42))")
        #expect(SettingsSummary.models([(.running(.downloading(0)), false), (.idle, true)]) == "Downloading, \(percent(0))")
        #expect(SettingsSummary.models([(.idle, true), (.running(.checking), false)]) == "Installing…")
        #expect(SettingsSummary.models([(.running(.unpacking), false), (.idle, false)]) == "Installing…")
    }

    @Test func developSaysTheMostMemoryADevelopMayUse() {
        let sixteen = DevelopMemorySettings(defaults: ScratchDefaults(), physicalMemory: 16 << 30, environment: [:])
        #expect(SettingsSummary.develop(sixteen) == "Up to 2 GB")
        sixteen.setChoice(.gb4)
        #expect(SettingsSummary.develop(sixteen) == "Up to 4 GB")
        let twelve = DevelopMemorySettings(defaults: ScratchDefaults(), physicalMemory: 12 << 30, environment: [:])
        // One and a half as this locale writes it: "1.5" here, "1,5" in others.
        #expect(SettingsSummary.develop(twelve) == "Up to \(1.5.formatted(.number.precision(.fractionLength(0...1)))) GB")
        let eight = DevelopMemorySettings(defaults: ScratchDefaults(), physicalMemory: 8 << 30, environment: [:])
        #expect(SettingsSummary.develop(eight) == "Up to 1 GB")
    }

    @Test func agentsSayOffOnAndHowManyAreConnected() {
        #expect(SettingsSummary.agents(isEnabled: false, connected: 0) == "Off")
        #expect(SettingsSummary.agents(isEnabled: false, connected: 2) == "Off")
        #expect(SettingsSummary.agents(isEnabled: true, connected: 0) == "On")
        #expect(SettingsSummary.agents(isEnabled: true, connected: 1) == "On, 1 connected")
        #expect(SettingsSummary.agents(isEnabled: true, connected: 3) == "On, 3 connected")
    }

    @Test func updatesNameTheChannel() {
        #expect(SettingsSummary.updates(.stable) == "Stable channel")
        #expect(SettingsSummary.updates(.nightly) == "Nightly channel")
    }

    @Test func theVersionNamesItsChannelAndTheIndexLeavesTheBuildOut() {
        let release: [String: Any] = ["ArgentVersion": "0.2.0", "CFBundleShortVersionString": "0.2.0", "CFBundleVersion": "412",
                                      "ArgentChannel": "release", "ArgentCommit": "a1b2c3d"]
        #expect(About.versionText(info: release) == "Version 0.2.0 (412)")
        #expect(About.shortVersionText(info: release) == "Version 0.2.0")

        let nightly: [String: Any] = ["ArgentVersion": "0.1.0", "CFBundleVersion": "412", "ArgentChannel": "nightly",
                                      "ArgentCommit": "a1b2c3d"]
        #expect(About.versionText(info: nightly) == "Version 0.1.0 nightly (412 · a1b2c3d)")
        #expect(About.shortVersionText(info: nightly) == "Version 0.1.0 nightly")

        #expect(About.versionText(info: ["CFBundleShortVersionString": "0.3.0", "CFBundleVersion": "7"]) == "Version 0.3.0 (7)")
        #expect(About.versionText(info: nil) == "Version development")
        #expect(About.shortVersionText(info: nil) == "Version development")
    }

    @Test func aboutLinksToTheProjectAndCarriesItsPhotograph() throws {
        #expect(About.links.map(\.title) == ["Source code", "Release notes", "Report a problem", "Acknowledgements"])
        for link in About.links {
            #expect(link.url.scheme == "https" && link.url.host() == "github.com", "\(link.title)")
            #expect(link.url.path().hasPrefix("/CyR1en/Argent"), "\(link.title)")
        }
        if let donation = About.donation { #expect(donation.scheme == "https") }
        let photograph = try #require(SettingsAbout.photograph)
        #expect(photograph.width == 1240 && photograph.height == 402)
    }
}

import AppKit
import ArgentCore
import ArgentRoll
import Foundation
import SwiftUI
import Testing
@testable import ArgentApp

/// Settings by pane: where a request for a section or a pane lands, what the index says of each pane, and what About says of
/// the build.
@MainActor @Suite(.serialized) struct SettingsPaneTests {
    /// A model with no roll open, its files in a folder of the run's own.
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

    // MARK: Panes

    @Test func everySectionIsOnAPane() {
        #expect(SettingsSection.appearance.pane == .appearance)
        #expect(SettingsSection.maskModels.pane == .models && SettingsSection.removeModel.pane == .models)
        #expect(SettingsSection.agents.pane == .agents)
    }

    /// The index's order, which the arrow keys and the drive hook's `settings PANE` go by, and a name and a symbol for each.
    @Test func theIndexListsSevenPanesInThreeGroups() {
        #expect(SettingsPane.allCases == [.appearance, .workspace, .models, .develop, .agents, .updates, .about])
        #expect(SettingsPane.allCases.filter(\.startsGroup) == [.models, .updates])
        #expect(Set(SettingsPane.allCases.map(\.title)).count == 7 && Set(SettingsPane.allCases.map(\.symbol)).count == 7)
        for pane in SettingsPane.allCases {
            #expect(NSImage(systemSymbolName: pane.symbol, accessibilityDescription: nil) != nil, "\(pane.title) symbol")
            // About opens on the app's name; every other pane says what it is for under its title.
            #expect(pane.note.isEmpty == (pane == .about), "\(pane.title) note")
        }
    }

    @Test func aSectionOpensItsPaneAndAPaneOpensAtItsTop() async throws {
        try await Self.withModel { model in
            #expect(model.settingsPane == .appearance)
            model.showSettings(section: .removeModel)
            #expect(model.workspacePage == .settings && model.settingsPane == .models)
            #expect(model.pendingSettingsSection == .removeModel)
            // Argent > About Argent: the pane, with nothing left over to scroll to.
            model.showSettings(pane: .about)
            #expect(model.workspacePage == .settings && model.settingsPane == .about)
            #expect(model.pendingSettingsSection == nil)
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

    /// Every pane in a window, at the widest and at the least the window allows, where the panes are compact.
    @Test func everyPaneLaysOutWideAndCompact() async throws {
        try await Self.withModel { model in
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1280, height: 860), styleMask: [.titled, .fullSizeContentView],
                                  backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            window.contentView = NSHostingView(rootView: ContentView().environment(model))
            for size in [NSSize(width: 1280, height: 860), NSSize(width: 800, height: 612)] {
                window.setContentSize(size)
                for pane in SettingsPane.allCases {
                    model.showSettings(pane: pane)
                    window.contentView?.layoutSubtreeIfNeeded()
                    try await Task.sleep(for: .milliseconds(20))
                    #expect(model.workspacePage == .settings && model.settingsPane == pane)
                }
            }
        }
    }

    // MARK: The index's lines

    @Test func appearanceNamesTheThemeAndTheVersionThatShows() {
        let settings = AppearanceSettings(defaults: ScratchDefaults(), systemIsDark: false)
        #expect(SettingsSummary.appearance(settings) == "Graphite, Dark")
        settings.setMode(.light)
        #expect(SettingsSummary.appearance(settings) == "Graphite, Light")
        // System follows the Mac.
        settings.setMode(.system)
        #expect(SettingsSummary.appearance(settings) == "Graphite, Light")
        settings.setSystemIsDark(true)
        #expect(SettingsSummary.appearance(settings) == "Graphite, Dark")

        settings.selectDarkVersion("storm", of: "tokyo-night")
        #expect(SettingsSummary.appearance(settings) == "Tokyo Night, Storm")
        settings.setMode(.light)
        #expect(SettingsSummary.appearance(settings) == "Tokyo Night, Day")

        // A theme with no light version stays dark, and its one version is "Dark" beside its name.
        settings.selectTheme("nord")
        #expect(SettingsSummary.appearance(settings) == "Nord, Dark")
        // A version named as its theme is said once.
        settings.selectTheme("dracula")
        #expect(SettingsSummary.appearance(settings) == "Dracula, Alucard")
        settings.setMode(.dark)
        #expect(SettingsSummary.appearance(settings) == "Dracula")
    }

    /// No palette's line repeats its theme's name, whichever version shows.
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

    /// A download under way first, then one that failed, then how many of the two packs are here.
    @Test func modelsSayADownloadThenAFailureThenWhatIsInstalled() {
        #expect(SettingsSummary.models([(.idle, false), (.idle, false)]) == "None installed")
        #expect(SettingsSummary.models([(.done, true), (.idle, false)]) == "1 of 2 installed")
        #expect(SettingsSummary.models([(.idle, true), (.done, true)]) == "Both installed")
        #expect(SettingsSummary.models([(.idle, true), (.failed("The download stopped"), false)]) == "Download failed")
        #expect(SettingsSummary.models([(.failed("The download stopped"), false), (.running(.downloading(0.42)), false)])
            == "Downloading, 42%")
        #expect(SettingsSummary.models([(.running(.downloading(0)), false), (.idle, true)]) == "Downloading, 0%")
        #expect(SettingsSummary.models([(.idle, true), (.running(.checking), false)]) == "Installing…")
        #expect(SettingsSummary.models([(.running(.unpacking), false), (.idle, false)]) == "Installing…")
    }

    @Test func developSaysTheMostMemoryADevelopMayUse() {
        let sixteen = DevelopMemorySettings(defaults: ScratchDefaults(), physicalMemory: 16 << 30, environment: [:])
        #expect(SettingsSummary.develop(sixteen) == "Up to 2 GB")
        sixteen.setChoice(.gb4)
        #expect(SettingsSummary.develop(sixteen) == "Up to 4 GB")
        // The default is the Mac's: less where there is less memory.
        let twelve = DevelopMemorySettings(defaults: ScratchDefaults(), physicalMemory: 12 << 30, environment: [:])
        #expect(SettingsSummary.develop(twelve) == "Up to 1.5 GB")
        let eight = DevelopMemorySettings(defaults: ScratchDefaults(), physicalMemory: 8 << 30, environment: [:])
        #expect(SettingsSummary.develop(eight) == "Up to 1 GB")
    }

    @Test func agentsSayOffOnAndHowManyAreConnected() {
        #expect(SettingsSummary.agents(isEnabled: false, connected: 0) == "Off")
        // A connection kept from before agents were turned off is not counted as one now.
        #expect(SettingsSummary.agents(isEnabled: false, connected: 2) == "Off")
        #expect(SettingsSummary.agents(isEnabled: true, connected: 0) == "On")
        #expect(SettingsSummary.agents(isEnabled: true, connected: 1) == "On, 1 connected")
        #expect(SettingsSummary.agents(isEnabled: true, connected: 3) == "On, 3 connected")
    }

    @Test func updatesNameTheChannel() {
        #expect(SettingsSummary.updates(.stable) == "Stable channel")
        #expect(SettingsSummary.updates(.nightly) == "Nightly channel")
    }

    // MARK: About

    /// The version as scripts/build-app.sh writes it: a release by its number and build; a nightly with its channel and commit.
    /// The index's line leaves the build out.
    @Test func theVersionNamesItsChannelAndTheIndexLeavesTheBuildOut() {
        let release: [String: Any] = ["ArgentVersion": "0.2.0", "CFBundleShortVersionString": "0.2.0", "CFBundleVersion": "412",
                                      "ArgentChannel": "release", "ArgentCommit": "a1b2c3d"]
        #expect(About.versionText(info: release) == "Version 0.2.0 (412)")
        #expect(About.shortVersionText(info: release) == "Version 0.2.0")

        let nightly: [String: Any] = ["ArgentVersion": "0.1.0", "CFBundleVersion": "412", "ArgentChannel": "nightly",
                                      "ArgentCommit": "a1b2c3d"]
        #expect(About.versionText(info: nightly) == "Version 0.1.0 nightly (412 · a1b2c3d)")
        #expect(About.shortVersionText(info: nightly) == "Version 0.1.0 nightly")

        // A bundle with only the system's keys, and none at all (`swift run`).
        #expect(About.versionText(info: ["CFBundleShortVersionString": "0.3.0", "CFBundleVersion": "7"]) == "Version 0.3.0 (7)")
        #expect(About.versionText(info: nil) == "Version development")
        #expect(About.shortVersionText(info: nil) == "Version development")
    }

    /// The pane's pages are the project's own, over HTTPS, and the photograph it shows is in the app.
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

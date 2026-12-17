import AppKit
import Foundation
import Observation
import os
import Sparkle

/// Sparkle always includes the default (stable) channel, so Nightly also receives newer stable releases.
enum UpdateChannel: String, CaseIterable, Equatable, Sendable {
    case stable
    case nightly

    var title: String {
        switch self {
        case .stable: "Stable"
        case .nightly: "Nightly"
        }
    }

    var note: String {
        switch self {
        case .stable: "Versioned releases only"
        case .nightly: "Every build of main, plus releases and pre-releases"
        }
    }

    var sparkleChannels: Set<String> {
        switch self {
        case .stable: []
        case .nightly: ["nightly"]
        }
    }

    static func defaultChannel(bundleChannel: String?) -> UpdateChannel {
        bundleChannel == "nightly" ? .nightly : .stable
    }
}

@MainActor @Observable
final class UpdateController: NSObject, SPUUpdaterDelegate {
    nonisolated static let channelDefaultsKey = "updateChannel"
    nonisolated static let expectedBundleIdentifier = "camera.argent.Argent"
    private static let logger = Logger(subsystem: expectedBundleIdentifier, category: "updates")

    struct PendingQuitUpdate: Equatable, Sendable {
        var buildVersion: String
        var version: String
        var isNightly: Bool
    }

    private(set) var isAvailable = false
    private(set) var canCheckForUpdates = false
    private(set) var automaticallyChecksForUpdates = true
    private(set) var automaticallyDownloadsUpdates = false
    private(set) var allowsAutomaticUpdates = false
    private(set) var lastUpdateCheckDate: Date?
    private(set) var channel: UpdateChannel
    private(set) var pendingQuitUpdate: PendingQuitUpdate?

    @ObservationIgnored var confirmChannelSwitchWithPendingNightly: @MainActor (PendingQuitUpdate) -> Bool = UpdateController.askAboutPendingNightlySwitch
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var controller: SPUStandardUpdaterController?
    @ObservationIgnored private var observations: [NSKeyValueObservation] = []
    @ObservationIgnored private weak var model: RollModel?
    @ObservationIgnored private var pendingInstallHandler: (() -> Void)?
    @ObservationIgnored private var activeWorkWatchTask: Task<Void, Never>?

    init(defaults: UserDefaults = .standard, bundleChannel: String? = Bundle.main.infoDictionary?["ArgentChannel"] as? String) {
        self.defaults = defaults
        let saved = (defaults.string(forKey: Self.channelDefaultsKey)).flatMap(UpdateChannel.init(rawValue:))
        self.channel = saved ?? UpdateChannel.defaultChannel(bundleChannel: bundleChannel)
        super.init()
    }

    nonisolated static func shouldStartUpdater(
        bundleURL: URL,
        bundleIdentifier: String?,
        infoDictionary: [String: Any]?,
        environment: [String: String],
        isDebugBuild: Bool,
        isRunningTests: Bool
    ) -> Bool {
        guard !isRunningTests else { return false }
        guard environment["XCTestConfigurationFilePath"] == nil else { return false }
        guard bundleURL.pathExtension == "app" else { return false }
        guard bundleIdentifier == expectedBundleIdentifier else { return false }
        if isDebugBuild && environment["ARGENT_ENABLE_SPARKLE_DEBUG"] != "1" { return false }
        guard let feed = infoDictionary?["SUFeedURL"] as? String,
              let feedURL = URL(string: feed),
              feedURL.scheme?.lowercased() == "https",
              let host = feedURL.host, !host.isEmpty else { return false }
        guard let key = infoDictionary?["SUPublicEDKey"] as? String, !key.isEmpty else { return false }
        return true
    }

    func start(for model: RollModel, bundle: Bundle = .main, environment: [String: String] = ProcessInfo.processInfo.environment) {
        self.model = model
        guard controller == nil else { return }
        #if DEBUG
        let isDebug = true
        #else
        let isDebug = false
        #endif
        let isTesting = NSClassFromString("XCTestCase") != nil
        guard Self.shouldStartUpdater(
            bundleURL: bundle.bundleURL,
            bundleIdentifier: bundle.bundleIdentifier,
            infoDictionary: bundle.infoDictionary,
            environment: environment,
            isDebugBuild: isDebug,
            isRunningTests: isTesting
        ) else { return }

        let standard = SPUStandardUpdaterController(startingUpdater: false, updaterDelegate: self, userDriverDelegate: nil)
        do {
            try standard.updater.start()
        } catch {
            Self.logger.error("Sparkle updater failed to start: \(error.localizedDescription, privacy: .public)")
            return
        }
        controller = standard
        isAvailable = true
        syncFromUpdater(standard.updater)
        observe(standard.updater)
    }

    func checkForUpdates() {
        guard canCheckForUpdates else { return }
        controller?.checkForUpdates(nil)
    }

    func setAutomaticallyChecksForUpdates(_ enabled: Bool) {
        automaticallyChecksForUpdates = enabled
        guard let updater = controller?.updater else { return }
        updater.automaticallyChecksForUpdates = enabled
        allowsAutomaticUpdates = updater.allowsAutomaticUpdates
    }

    func setAutomaticallyDownloadsUpdates(_ enabled: Bool) {
        automaticallyDownloadsUpdates = enabled
        controller?.updater.automaticallyDownloadsUpdates = enabled
    }

    var channelNote: String {
        if channel == .stable, let pending = pendingQuitUpdate, pending.isNightly {
            return "Nightly \(pending.version) will still install on quit; Stable applies to subsequent updates"
        }
        return channel.note
    }

    func notePendingQuitUpdate(_ update: PendingQuitUpdate?) {
        pendingQuitUpdate = update
    }

    func noteUserUpdateChoice(_ choice: SPUUserUpdateChoice, buildVersion: String) {
        if choice == .skip, pendingQuitUpdate?.buildVersion == buildVersion {
            pendingQuitUpdate = nil
        }
    }

    func setChannel(_ newChannel: UpdateChannel) {
        guard channel != newChannel else { return }
        if channel == .nightly, newChannel == .stable, let pending = pendingQuitUpdate, pending.isNightly {
            guard confirmChannelSwitchWithPendingNightly(pending) else { return }
        }
        channel = newChannel
        defaults.set(newChannel.rawValue, forKey: Self.channelDefaultsKey)
        controller?.updater.resetUpdateCycleAfterShortDelay()
    }

    private static func askAboutPendingNightlySwitch(_ pending: PendingQuitUpdate) -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = "Nightly \(pending.version) is already staged to install on quit."
        alert.informativeText = "Sparkle cannot cancel an update already staged in the background. Switching to Stable will apply to subsequent updates after this install finishes."
        alert.addButton(withTitle: "Switch to Stable")
        alert.addButton(withTitle: "Keep Nightly")
        return alert.runModal() == .alertFirstButtonReturn
    }

    nonisolated static func activeWorkDescription(
        isDeveloping: Bool,
        isImporting: Bool,
        isDownloadingModels: Bool,
        isMovingFrames: Bool,
        hasActiveAgentCalls: Bool = false
    ) -> String? {
        if isDeveloping { return "developing frames" }
        if isImporting { return "importing a roll" }
        if isDownloadingModels { return "downloading models" }
        if isMovingFrames { return "moving frames" }
        if hasActiveAgentCalls { return "handling an agent call" }
        return nil
    }

    private func currentActiveWork() -> String? {
        guard let model else { return nil }
        return Self.activeWorkDescription(
            isDeveloping: model.isDeveloping,
            isImporting: model.importSession.isCopying,
            isDownloadingModels: model.maskModels.isRunning || model.removeModel.isRunning,
            isMovingFrames: model.frameMove != nil,
            hasActiveAgentCalls: AgentService.current(for: model)?.hasActiveCalls == true
        )
    }

    func deferRelaunchUntilIdle(isBusy: @escaping @MainActor () -> Bool, installHandler: @escaping () -> Void) {
        pendingInstallHandler = installHandler
        activeWorkWatchTask?.cancel()
        activeWorkWatchTask = Task { @MainActor [weak self] in
            while let self, !Task.isCancelled {
                if !isBusy() {
                    let handler = self.pendingInstallHandler
                    self.pendingInstallHandler = nil
                    self.activeWorkWatchTask = nil
                    handler?()
                    return
                }
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
    }

    private func syncFromUpdater(_ updater: SPUUpdater) {
        canCheckForUpdates = updater.canCheckForUpdates
        automaticallyChecksForUpdates = updater.automaticallyChecksForUpdates
        automaticallyDownloadsUpdates = updater.automaticallyDownloadsUpdates
        allowsAutomaticUpdates = updater.allowsAutomaticUpdates
        lastUpdateCheckDate = updater.lastUpdateCheckDate
    }

    private func observe(_ updater: SPUUpdater) {
        observations = [
            updater.observe(\.canCheckForUpdates, options: [.new]) { [weak self] updater, _ in
                Task { @MainActor [weak self] in self?.canCheckForUpdates = updater.canCheckForUpdates }
            },
            updater.observe(\.automaticallyChecksForUpdates, options: [.new]) { [weak self] updater, _ in
                Task { @MainActor [weak self] in
                    self?.automaticallyChecksForUpdates = updater.automaticallyChecksForUpdates
                    self?.allowsAutomaticUpdates = updater.allowsAutomaticUpdates
                }
            },
            updater.observe(\.automaticallyDownloadsUpdates, options: [.new]) { [weak self] updater, _ in
                Task { @MainActor [weak self] in self?.automaticallyDownloadsUpdates = updater.automaticallyDownloadsUpdates }
            },
            updater.observe(\.allowsAutomaticUpdates, options: [.new]) { [weak self] updater, _ in
                Task { @MainActor [weak self] in self?.allowsAutomaticUpdates = updater.allowsAutomaticUpdates }
            },
        ]
    }

    func allowedChannels(for updater: SPUUpdater) -> Set<String> {
        channel.sparkleChannels
    }

    #if DEBUG
    func feedURLString(for updater: SPUUpdater) -> String? {
        ProcessInfo.processInfo.environment["ARGENT_SPARKLE_FEED_URL"]
    }
    #endif

    func updater(_ updater: SPUUpdater, didFinishUpdateCycleFor updateCheck: SPUUpdateCheck, error: (any Error)?) {
        lastUpdateCheckDate = updater.lastUpdateCheckDate
    }

    func updater(_ updater: SPUUpdater, userDidMake choice: SPUUserUpdateChoice, forUpdate updateItem: SUAppcastItem, state: SPUUserUpdateState) {
        noteUserUpdateChoice(choice, buildVersion: updateItem.versionString)
    }

    func updater(_ updater: SPUUpdater, willInstallUpdateOnQuit item: SUAppcastItem, immediateInstallationBlock immediateInstallHandler: @escaping () -> Void) -> Bool {
        notePendingQuitUpdate(PendingQuitUpdate(
            buildVersion: item.versionString,
            version: item.displayVersionString,
            isNightly: item.channel != nil
        ))
        return false
    }

    func updater(_ updater: SPUUpdater, shouldPostponeRelaunchForUpdate item: SUAppcastItem, untilInvokingBlock installHandler: @escaping () -> Void) -> Bool {
        guard let work = currentActiveWork() else { return false }
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = "Argent is currently \(work)."
        alert.informativeText = "Wait until it finishes before installing the update, or stop now and relaunch."
        alert.addButton(withTitle: "Wait Until Finished")
        alert.addButton(withTitle: "Stop and Install Now")
        if alert.runModal() == .alertSecondButtonReturn {
            return false
        }
        deferRelaunchUntilIdle(isBusy: { [weak self] in self?.currentActiveWork() != nil }, installHandler: installHandler)
        return true
    }
}

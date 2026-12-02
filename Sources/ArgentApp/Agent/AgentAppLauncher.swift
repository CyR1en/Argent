import AppKit
import ArgentAgent

struct AgentAppLauncher: Sendable {
    private let bundleURL: URL
    private let bundleIdentifier: String?

    init(bundle: Bundle) {
        bundleURL = bundle.bundleURL.resolvingSymlinksInPath()
        bundleIdentifier = bundle.bundleIdentifier
    }

    static func knockName(bundleIdentifier: String) -> Notification.Name {
        Notification.Name(bundleIdentifier + ".agents-knock")
    }

    func knock() {
        guard let bundleIdentifier else { return }
        DistributedNotificationCenter.default().postNotificationName(
            Self.knockName(bundleIdentifier: bundleIdentifier), object: nil, userInfo: nil, deliverImmediately: true
        )
    }

    @MainActor
    func launchIfNeeded(switchFile: AgentSwitchFile) throws -> Bool {
        try Task.checkCancellation()
        guard switchFile.isEnabled else { throw AgentCode.agentsOff }
        guard let bundleIdentifier, bundleURL.pathExtension == "app" else { throw AgentCode.appUnreachable }
        let bridgePID = ProcessInfo.processInfo.processIdentifier
        if NSRunningApplication.runningApplications(withBundleIdentifier: bundleIdentifier).contains(where: {
            $0.processIdentifier != bridgePID && !$0.isTerminated
                && $0.bundleURL?.resolvingSymlinksInPath() == bundleURL
        }) { return false }

        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = false
        configuration.addsToRecentItems = false
        configuration.arguments = []
        NSWorkspace.shared.openApplication(at: bundleURL, configuration: configuration, completionHandler: nil)
        return true
    }
}

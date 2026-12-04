import ArgentAgent
import Dispatch
import Foundation

enum AgentBridgeEntry {
    @MainActor
    static func run() -> Never {
        let bundle = Bundle.main
        let launcher = AgentAppLauncher(bundle: bundle)
        let switchFile = AgentSwitchFile()
        let bridge = AgentBridge(switchFile: switchFile, socketPath: ChannelSocket.path(),
                                 launch: { try await launcher.launchIfNeeded(switchFile: switchFile) },
                                 knock: { launcher.knock() }, log: log)
        let version = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
        let server = MCPServer(backend: bridge, version: version)
        Task {
            do {
                try await server.run()
                await bridge.close()
                exit(EX_OK)
            } catch {
                log("stdio_failed")
                await bridge.close()
                exit(EX_IOERR)
            }
        }
        dispatchMain()
    }

    private static func log(_ code: String) {
        try? FileHandle.standardError.write(contentsOf: Data((code + "\n").utf8))
    }
}

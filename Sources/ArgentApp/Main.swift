import SwiftUI

@main
struct Main {
    @MainActor static func main() {
        if CommandLine.arguments.dropFirst().first == "--mcp" {
            AgentBridgeEntry.run()
        }
        ArgentApp.main()
    }
}

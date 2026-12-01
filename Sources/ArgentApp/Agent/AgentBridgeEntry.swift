import Foundation

enum AgentBridgeEntry {
    static func run() -> Never {
        FileHandle.standardError.write(Data("bridge not built\n".utf8))
        exit(EX_CONFIG)
    }
}

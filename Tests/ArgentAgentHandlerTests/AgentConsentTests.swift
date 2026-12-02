@testable import ArgentApp
import Foundation
import Testing

struct AgentConsentTests {
    @Test func setupShowsTheExecutableAndArgumentSeparately() throws {
        let path = "/Applications/Argent's Test.app/Contents/MacOS/Argent"
        let command = try #require(AgentLaunchCommand(executable: URL(fileURLWithPath: path), isDiskImage: false))
        #expect(command.executable == path)
        #expect(command.argument == "--mcp")
        #expect(command.shellCommand == "'/Applications/Argent'\\''s Test.app/Contents/MacOS/Argent' --mcp")
    }

    @Test func setupHidesTheCommandUntilInstalled() {
        let translocated = URL(fileURLWithPath: "/private/var/folders/ab/T/AppTranslocation/123/d/Argent.app/Contents/MacOS/Argent")
        let mounted = URL(fileURLWithPath: "/Volumes/Argent/Argent.app/Contents/MacOS/Argent")
        #expect(AgentLaunchCommand(executable: translocated, isDiskImage: false) == nil)
        #expect(AgentLaunchCommand(executable: mounted, isDiskImage: true) == nil)
    }
}

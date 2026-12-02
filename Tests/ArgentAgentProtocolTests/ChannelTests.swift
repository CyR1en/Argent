import ArgentAgent
import Darwin
import Foundation
import Testing

struct ChannelTests {
    @Test func switchDefaultsOffAndPublishesAnOwnerOnlyFile() throws {
        let container = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: container, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: container) }
        let setting = AgentSwitchFile(container: container)

        #expect(!setting.isEnabled)
        try setting.setEnabled(true)
        #expect(setting.isEnabled)
        try #require(chmod(setting.url.path, 0) == 0)
        #expect(!setting.isEnabled)
        try setting.setEnabled(false)
        #expect(!setting.isEnabled)
        try setting.setEnabled(true)
        #expect(setting.isEnabled)
        var info = stat()
        try #require(lstat(setting.url.path, &info) == 0)
        #expect(info.st_mode & 0o777 == 0o600)

        try Data("10".utf8).write(to: setting.url)
        #expect(!setting.isEnabled)
        try FileManager.default.removeItem(at: setting.url)
        let substitute = container.appendingPathComponent("substitute")
        try Data("1".utf8).write(to: substitute)
        try FileManager.default.createSymbolicLink(at: setting.url, withDestinationURL: substitute)
        #expect(!setting.isEnabled)
    }
}

import ArgentRoll
import Foundation
import Testing

@Suite struct BookmarkStoreLoadFailureTests {
    private func temporaryFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("argent-bookmarks-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    @Test func aMalformedLibraryStaysOnDiskWhileTheStoreWorksInMemory() throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("Bookmarks.json")
        let original = BookmarkStore(file: file, securityScoped: false)
        try #require(original.addRoll(folder, name: "Saved Roll", origin: .inPlace) != nil)
        var json = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        var rolls = try #require(json["rolls"] as? [[String: Any]])
        rolls[0]["frameCount"] = "damaged"
        json["rolls"] = rolls
        let bytes = try JSONSerialization.data(withJSONObject: json)
        try bytes.write(to: file)

        let store = BookmarkStore(file: file, securityScoped: false)
        #expect(store.rolls.isEmpty)
        #expect(store.noteOpened(folder))
        #expect(store.addRoll(folder, name: "New Roll", origin: .inPlace) != nil)
        #expect(store.rememberDestination(folder, forRoll: folder, usesSubfolder: true))
        #expect(store.recents.count == 1)
        #expect(store.rolls.map(\.name) == ["New Roll"])
        #expect(store.usedSubfolder(folder, forRoll: folder) == true)
        #expect(try Data(contentsOf: file) == bytes)
    }

    @Test func aLibraryUnreadableAtLaunchStaysOnDiskWhenPermissionsReturn() throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("Bookmarks.json")
        let original = BookmarkStore(file: file, securityScoped: false)
        let saved = try #require(original.addRoll(folder, name: "Saved Roll", origin: .inPlace))
        let bytes = try Data(contentsOf: file)

        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: file.path)
        #expect(throws: CocoaError.self) { try Data(contentsOf: file) }
        let store = BookmarkStore(file: file, securityScoped: false)
        #expect(store.rolls.isEmpty)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)

        #expect(store.noteOpened(folder))
        #expect(try Data(contentsOf: file) == bytes)
        let reopened = BookmarkStore(file: file, securityScoped: false)
        #expect(reopened.rolls == [saved])
    }
}

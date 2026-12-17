import Foundation
import Testing
@testable import ArgentRoll

@Suite struct PerfPassParityTests {
    @Test func aByteCountIsTheItemsOwnSizeAsResourceValuesGaveIt() throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let manager = FileManager.default
        let raw = folder.appendingPathComponent("DSC00001.ARW")
        try Data(repeating: 7, count: 12_345).write(to: raw)
        let link = folder.appendingPathComponent("DSC00002.ARW")
        try manager.createSymbolicLink(at: link, withDestinationURL: raw)
        let broken = folder.appendingPathComponent("DSC00003.ARW")
        try manager.createSymbolicLink(atPath: broken.path, withDestinationPath: folder.appendingPathComponent("gone.ARW").path)
        let directory = folder.appendingPathComponent("DSC00004.ARW", isDirectory: true)
        try manager.createDirectory(at: directory, withIntermediateDirectories: false)
        let directoryLink = folder.appendingPathComponent("DSC00005.ARW")
        try manager.createSymbolicLink(at: directoryLink, withDestinationURL: directory)
        let empty = folder.appendingPathComponent("DSC00006.ARW")
        try Data().write(to: empty)
        let missing = folder.appendingPathComponent("DSC00007.ARW")

        func resourceValuesSize(_ url: URL) -> Int {
            (try? URL(fileURLWithPath: url.path).resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        }
        for url in [raw, link, broken, directory, directoryLink, empty, missing] {
            #expect(RecipeStore.byteCount(of: url) == resourceValuesSize(url), "\(url.lastPathComponent)")
        }
        #expect(RecipeStore.byteCount(of: raw) == 12_345)
        #expect(RecipeStore.byteCount(of: link) == raw.path.utf8.count)
        #expect(RecipeStore.byteCount(of: directory) == 0)
        #expect(RecipeStore.byteCount(of: missing) == 0)
    }
}

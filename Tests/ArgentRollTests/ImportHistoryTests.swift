import ArgentCore
import Foundation
import Testing
@testable import ArgentRoll

@Suite struct ImportHistoryTests {
    private static func tempDir(_ label: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("argent-import-history-\(label)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private static func minimalARW(captured: String, model: String = "ILCE-7M4", padding: Int = 0) -> Data {
        func u16(_ v: Int) -> [UInt8] { [UInt8(v & 0xFF), UInt8(v >> 8 & 0xFF)] }
        func u32(_ v: Int) -> [UInt8] { (0..<4).map { UInt8(v >> (8 * $0) & 0xFF) } }
        func entry(_ tag: Int, _ type: Int, _ count: Int, _ value: [UInt8]) -> [UInt8] {
            u16(tag) + u16(type) + u32(count) + value + [UInt8](repeating: 0, count: 4 - value.count)
        }
        let ifd0 = 8
        let exif = ifd0 + 2 + 2 * 12 + 4
        let modelBytes = Array(model.utf8) + [0]
        let dateBytes = Array(captured.utf8) + [0]
        let modelOffset = exif + 2 + 12 + 4
        let dateOffset = modelOffset + modelBytes.count + modelBytes.count % 2
        var bytes: [UInt8] = [0x49, 0x49] + u16(42) + u32(ifd0)
            + u16(2)
            + entry(0x0110, 2, modelBytes.count, u32(modelOffset))
            + entry(0x8769, 4, 1, u32(exif))
            + u32(0)
            + u16(1)
            + entry(0x9003, 2, dateBytes.count, u32(dateOffset))
            + u32(0)
            + modelBytes + (modelBytes.count % 2 == 1 ? [0] : [])
            + dateBytes
        if padding > 0 { bytes += [UInt8](repeating: 0xAA, count: padding) }
        return Data(bytes)
    }

    @Test func fingerprintMatchingChecksNameSizeCaptureDateAndModel() {
        let base = ImportedFrameFingerprint(fileName: "DSC04142.ARW", byteSize: 42_000_000,
                                            captureDateMs: 1_763_120_000_123, cameraModel: "ILCE-7M4")
        let lowerName = ImportedFrameFingerprint(fileName: "dsc04142.arw", byteSize: 42_000_000,
                                                 captureDateMs: 1_763_120_000_123, cameraModel: "ilce-7m4")
        let rolloverDate = ImportedFrameFingerprint(fileName: "DSC04142.ARW", byteSize: 42_000_000,
                                                    captureDateMs: 1_763_999_000_000, cameraModel: "ILCE-7M4")
        let differentSize = ImportedFrameFingerprint(fileName: "DSC04142.ARW", byteSize: 42_000_001,
                                                     captureDateMs: 1_763_120_000_123, cameraModel: "ILCE-7M4")
        let differentBody = ImportedFrameFingerprint(fileName: "DSC04142.ARW", byteSize: 42_000_000,
                                                     captureDateMs: 1_763_120_000_123, cameraModel: "ILCE-7RM5")
        let missingDate = ImportedFrameFingerprint(fileName: "DSC04142.ARW", byteSize: 42_000_000,
                                                   captureDateMs: nil, cameraModel: "ILCE-7M4")
        let otherMissingDate = ImportedFrameFingerprint(fileName: "DSC04142.ARW", byteSize: 42_000_000,
                                                        captureDateMs: nil, cameraModel: "ILCE-7M4")

        #expect(base.matches(lowerName))
        #expect(!base.matches(rolloverDate))
        #expect(!base.matches(differentSize))
        #expect(!base.matches(differentBody))
        #expect(!base.matches(missingDate))
        #expect(!missingDate.matches(otherMissingDate))
    }

    @Test func storePersistsUpdatesAndRemovalsByRoll() throws {
        let dir = try Self.tempDir("store")
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("ImportHistory.json")

        let rollA = UUID()
        let rollB = UUID()
        let fp1 = ImportedFrameFingerprint(fileName: "DSC00001.ARW", byteSize: 1000, captureDateMs: 1_700_000_000_000, cameraModel: "ILCE-7M4")
        let fp2 = ImportedFrameFingerprint(fileName: "DSC00002.ARW", byteSize: 2000, captureDateMs: 1_700_000_001_000, cameraModel: "ILCE-7M4")

        let store = ImportHistoryStore(file: file)
        store.record([
            .init(fingerprint: fp1, sha256: "aaa", rollID: rollA),
            .init(fingerprint: fp2, sha256: "bbb", rollID: rollB),
        ])
        let undated = ImportedFrameFingerprint(fileName: "DSC00009.ARW", byteSize: 500, captureDateMs: nil, cameraModel: "ILCE-7M4")
        store.record([.init(fingerprint: undated, sha256: "ccc", rollID: rollB)])
        store.record([.init(fingerprint: undated, sha256: "ccc", rollID: rollB)])
        #expect(store.count == 3)
        #expect(store.records(in: rollA).map(\.fingerprint) == [fp1])
        #expect(Set(store.records(in: rollB).compactMap(\.sha256)) == ["bbb", "ccc"])

        store.flush()
        let reloaded = ImportHistoryStore(file: file)
        #expect(reloaded.records(in: rollA) == store.records(in: rollA))

        let removedAt = Date()
        reloaded.markRemoved(named: ["DSC00002.ARW", "DSC00009.ARW"], in: rollB, at: removedAt)
        #expect(reloaded.records(in: rollB).map(\.removedAt) == [removedAt, removedAt])
        #expect(reloaded.records(in: rollA) == store.records(in: rollA))

        reloaded.removeRoll(id: rollA)
        reloaded.flush()
        let afterRemove = ImportHistoryStore(file: file)
        #expect(afterRemove.count == 2)
        #expect(afterRemove.records(in: rollA).isEmpty)
        #expect(afterRemove.records(in: rollB) == reloaded.records(in: rollB))
    }

    @Test func corruptedHistoryFileIsNotOverwritten() throws {
        let dir = try Self.tempDir("corrupt")
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("ImportHistory.json")
        let corrupt = Data("{ not json".utf8)
        try corrupt.write(to: file)

        let store = ImportHistoryStore(file: file)
        #expect(store.count == 0)
        #expect(store.readIssue == .damaged)
        store.record([
            .init(fingerprint: ImportedFrameFingerprint(fileName: "DSC00001.ARW", byteSize: 10, captureDateMs: nil, cameraModel: ""),
                  sha256: nil, rollID: UUID()),
        ])
        #expect(try Data(contentsOf: file) == corrupt)
    }

    @Test func indexMatchesHistoryAndFallsBackToLiveLibraryRolls() throws {
        let dir = try Self.tempDir("index")
        defer { try? FileManager.default.removeItem(at: dir) }

        let cardDir = dir.appendingPathComponent("Card/DCIM/100MSDCF", isDirectory: true)
        let inPlaceRollDir = dir.appendingPathComponent("ExistingRoll", isDirectory: true)
        let offlineRollDir = dir.appendingPathComponent("OfflineRoll", isDirectory: true)
        try FileManager.default.createDirectory(at: cardDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: inPlaceRollDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: offlineRollDir, withIntermediateDirectories: true)

        let raw1 = Self.minimalARW(captured: "2026:11:14 09:00:01", padding: 10)
        let raw2 = Self.minimalARW(captured: "2026:11:14 09:00:02", padding: 20)
        let raw3 = Self.minimalARW(captured: "2026:11:14 09:00:03", padding: 30)
        let raw3DifferentDate = Self.minimalARW(captured: "2026:11:20 09:00:03", padding: 30)

        let card1 = cardDir.appendingPathComponent("DSC00001.ARW")
        let card2 = cardDir.appendingPathComponent("DSC00002.ARW")
        let card3 = cardDir.appendingPathComponent("DSC00003.ARW")
        try raw1.write(to: card1)
        try raw2.write(to: card2)
        try raw3.write(to: card3)

        // raw2 exists in an in-place library roll; raw3 has same filename & byte size but different capture date.
        try raw2.write(to: inPlaceRollDir.appendingPathComponent("DSC00002.ARW"))
        try raw3DifferentDate.write(to: inPlaceRollDir.appendingPathComponent("DSC00003.ARW"))

        let bookmarks = BookmarkStore(file: dir.appendingPathComponent("bookmarks.json"), securityScoped: false)
        let inPlaceEntry = try #require(bookmarks.addRoll(inPlaceRollDir, name: "In-Place Roll", origin: .inPlace))
        // Adding the card's own DCF subfolder to the library must not cause its originals to match themselves.
        _ = bookmarks.addRoll(cardDir, name: "100MSDCF", origin: .inPlace)

        // raw1 is recorded only in history (simulating an offline drive).
        let history = ImportHistoryStore(file: dir.appendingPathComponent("history.json"))
        let offlineRoll = try #require(bookmarks.addRoll(offlineRollDir, name: "Offline Roll", origin: .imported))
        let fp1 = try #require(ImportedFrameFingerprint.read(from: card1))
        history.record([.init(fingerprint: fp1, sha256: "deadbeef", rollID: offlineRoll.id)])

        let candidates = [
            ImportedFrameIndex.Candidate(id: "DCIM/100MSDCF/DSC00001.ARW", url: card1, info: try? ARWFrameInfo.read(from: card1)),
            ImportedFrameIndex.Candidate(id: "DCIM/100MSDCF/DSC00002.ARW", url: card2, info: try? ARWFrameInfo.read(from: card2)),
            ImportedFrameIndex.Candidate(id: "DCIM/100MSDCF/DSC00003.ARW", url: card3, info: try? ARWFrameInfo.read(from: card3)),
        ]
        let matches = try ImportedFrameIndex.findMatches(
            for: candidates,
            history: history,
            rolls: bookmarks.rolls,
            notConnected: [offlineRoll.id],
            resolve: bookmarks.folderResolver
        )

        #expect(matches["DCIM/100MSDCF/DSC00001.ARW"] == AlreadyImportedMatch(rollID: offlineRoll.id, rollName: offlineRoll.name, state: .notConnected))
        #expect(matches["DCIM/100MSDCF/DSC00002.ARW"] == AlreadyImportedMatch(rollID: inPlaceEntry.id, rollName: inPlaceEntry.name))
        #expect(matches["DCIM/100MSDCF/DSC00003.ARW"] == nil)
    }
}

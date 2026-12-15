import ArgentCore
import Foundation
import Synchronization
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
        let fp1 = ImportedFrameFingerprint(fileName: "DSC00002.ARW", byteSize: 1000, captureDateMs: 1_700_000_000_000, cameraModel: "ILCE-7M4")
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
        #expect(afterRemove.records(in: rollB).allSatisfy { reloaded.records(in: rollB).contains($0) })
    }

    @Test func undoRestoresMissingHistoryAndKeepsNewerRecordsWithTheSameName() throws {
        let dir = try Self.tempDir("undo")
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("ImportHistory.json")
        let store = ImportHistoryStore(file: file)
        let id = UUID()
        let original = Self.record(named: "a.arw", in: id)
        let other = Self.record(named: "b.arw", in: id)
        store.record([original, other])
        let removal = store.removal(of: id)
        removal.apply()
        var replacement = original
        replacement.sha256 = "new"
        store.record([replacement])
        removal.undo()
        store.flush()
        let restored = ImportHistoryStore(file: file).records(in: id)
        #expect(restored.count == 2)
        #expect(restored.contains(replacement))
        #expect(restored.contains(other))
    }

    @Test func laterVersionIsRecognizedWithoutDecodingItsRecordsAndNeverSavedOver() throws {
        let dir = try Self.tempDir("future")
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("ImportHistory.json")
        let future = Data(#"{"format":"argent.import-history","version":2,"records":{"new":"shape"}}"#.utf8)
        try future.write(to: file)

        let store = ImportHistoryStore(file: file)
        #expect(store.readIssue == .laterVersion)
        #expect(store.count == 0)
        store.record([Self.record(named: "DSC00001.ARW", in: UUID())])
        store.flush()
        #expect(try Data(contentsOf: file) == future)
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path) == ["ImportHistory.json"])
    }

    @Test func damagedHistoryIsMovedAsideKeepingTheNewestAndTheStoreSavesAgain() throws {
        let dir = try Self.tempDir("corrupt")
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("ImportHistory.json")
        let rollID = UUID()
        let record = Self.record(named: "DSC00001.ARW", in: rollID)

        for corrupt in [Data("{ not json".utf8), Data(#"{"version":1,"records":false}"#.utf8)] {
            try corrupt.write(to: file)
            let store = ImportHistoryStore(file: file)
            #expect(store.readIssue == .damaged)
            #expect(store.count == 0)
            let backups = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
            #expect(!FileManager.default.fileExists(atPath: file.path))
            let backup = try #require(backups.first)
            #expect(backups.count == 1)
            #expect(try Data(contentsOf: backup) == corrupt)
            store.record([record])
            store.flush()
            let reloaded = ImportHistoryStore(file: file)
            #expect(reloaded.readIssue == nil)
            #expect(reloaded.records(in: rollID) == [record])
        }
    }

    @Test func versionOneWithRollNamesAndNoFormatStillLoads() throws {
        let dir = try Self.tempDir("legacy")
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("ImportHistory.json")
        let rollID = UUID()
        let legacy = """
        {"version":1,"records":[{"rollID":"\(rollID)","rollName":"Old Name","importedAt":0,
        "fingerprint":{"fileName":"dsc00001.arw","byteSize":10,"cameraModel":""}}]}
        """
        try Data(legacy.utf8).write(to: file)
        let store = ImportHistoryStore(file: file)
        #expect(store.readIssue == nil)
        #expect(store.records(in: rollID) == [
            Self.record(named: "DSC00001.ARW", in: rollID, importedAt: Date(timeIntervalSinceReferenceDate: 0)),
        ])
    }

    @MainActor
    @Test func flushSavesAllQueuedChangesOnceEvenWhenASaveIsDue() async throws {
        let dir = try Self.tempDir("flush")
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("ImportHistory.json")
        let writesOnMain = Mutex<[Bool]>([])
        let store = ImportHistoryStore(file: file, saveDelay: .seconds(60)) { data, location in
            try data.write(to: location, options: .atomic)
            writesOnMain.withLock { $0.append(Thread.isMainThread) }
        }
        let rollID = UUID()
        let a = Self.record(named: "DSC00001.ARW", in: rollID)
        let b = Self.record(named: "DSC00002.ARW", in: rollID)
        store.record([a])
        await Task.detached {
            store.record([b])
            store.markRemoved(named: [b.fingerprint.fileName], in: rollID, at: b.importedAt)
        }.value
        #expect(store.count == 2)
        #expect(!FileManager.default.fileExists(atPath: file.path))

        store.flush()
        let saved = ImportHistoryStore(file: file)
        #expect(saved.count == 2)
        #expect(saved.records(in: rollID).first { $0.fingerprint == b.fingerprint }?.removedAt == b.importedAt)
        await Task.detached { store.flush() }.value
        #expect(writesOnMain.withLock { $0 } == [false])
        let data = try Data(contentsOf: file)
        let header = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(header["format"] as? String == "argent.import-history")
        #expect(header["version"] as? Int == 1)
    }

    @Test func severalChangesAreSavedTogetherWithoutFlushing() async throws {
        let dir = try Self.tempDir("coalesce")
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("ImportHistory.json")
        let writes = Mutex(0)
        let store = ImportHistoryStore(file: file, saveDelay: .seconds(1)) { data, location in
            try data.write(to: location, options: .atomic)
            writes.withLock { $0 += 1 }
        }
        let rollID = UUID()
        store.record([Self.record(named: "DSC00001.ARW", in: rollID)])
        store.record([Self.record(named: "DSC00002.ARW", in: rollID)])
        store.markRemoved(named: ["DSC00002.ARW"], in: rollID)
        #expect(store.count == 2)
        #expect(writes.withLock { $0 } == 0)

        let deadline = ContinuousClock.now + .seconds(5)
        while writes.withLock({ $0 }) == 0, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(writes.withLock { $0 } == 1)
        let saved = ImportHistoryStore(file: file)
        #expect(saved.count == 2)
        #expect(saved.records(in: rollID).first { $0.fingerprint.fileName == "dsc00002.arw" }?.removedAt != nil)
    }

    @Test func aFailedSaveIsRetriedOnTheNextFlush() throws {
        let dir = try Self.tempDir("retry")
        defer { try? FileManager.default.removeItem(at: dir) }
        let parent = dir.appendingPathComponent("blocked")
        let file = parent.appendingPathComponent("ImportHistory.json")
        let store = ImportHistoryStore(file: file)
        #expect(store.readIssue == nil)
        try Data().write(to: parent)
        let rollID = UUID()
        let record = Self.record(named: "DSC00001.ARW", in: rollID)
        store.record([record])
        store.flush()
        #expect(!FileManager.default.fileExists(atPath: file.path))
        try FileManager.default.removeItem(at: parent)

        store.flush()
        #expect(ImportHistoryStore(file: file).records(in: rollID) == [record])
    }

    @Test func takingRecordsAndPuttingThemBackOrMovingThemKeepsOnePerNameAndRoll() throws {
        let dir = try Self.tempDir("move")
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("ImportHistory.json")
        let store = ImportHistoryStore(file: file)
        let from = UUID(), to = UUID()
        let moving = Self.record(named: "DSC00001.ARW", in: from)
        let staying = Self.record(named: "DSC00002.ARW", in: from)
        let old = Self.record(named: "DSC00001.ARW", in: to)
        store.record([moving, staying, old])
        let removedAt = Date()
        store.markRemoved(named: ["DSC00001.ARW"], in: from, at: removedAt)

        let taken = store.takeFrames(named: ["DSC00001.ARW", "dsc00002.arw"], from: from)
        #expect(taken.count == 2)
        #expect(taken.first { $0.fingerprint == moving.fingerprint }?.removedAt == removedAt)
        #expect(store.records(in: from).isEmpty)
        store.flush()
        #expect(ImportHistoryStore(file: file).records(in: from).isEmpty)

        var arrived = try #require(taken.first { $0.fingerprint == moving.fingerprint })
        arrived.rollID = to
        store.record([arrived, staying])
        arrived.removedAt = nil
        #expect(store.records(in: to) == [arrived])
        #expect(store.records(in: from) == [staying])
    }

    @Test func forgettingFramesLeavesOtherNamesAndRollsAndLetsNewRecordsTakeTheirPlaces() throws {
        let dir = try Self.tempDir("forget")
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("ImportHistory.json")
        let store = ImportHistoryStore(file: file)
        let rollID = UUID(), otherID = UUID()
        let removed = Self.record(named: "DSC00001.ARW", in: rollID)
        let plain = Self.record(named: "DSC00002.ARW", in: rollID)
        let kept = Self.record(named: "DSC00003.ARW", in: rollID)
        let other = Self.record(named: "DSC00001.ARW", in: otherID)
        store.record([removed, plain, kept, other])
        store.markRemoved(named: ["DSC00001.ARW"], in: rollID)

        store.forgetFrames(named: ["DSC00001.ARW", "dsc00002.arw"], in: rollID)
        #expect(store.records(in: rollID) == [kept])
        #expect(store.records(in: otherID) == [other])

        let replacement = Self.record(named: "DSC00001.ARW", in: rollID)
        store.forgetFrames(named: ["DSC00001.ARW"], in: rollID)
        store.record([replacement])
        store.flush()
        let saved = ImportHistoryStore(file: file)
        #expect(Set(saved.records(in: rollID).map(\.fingerprint)) == [kept.fingerprint, replacement.fingerprint])
        #expect(saved.records(in: rollID).first { $0.fingerprint == replacement.fingerprint } == replacement)
        #expect(saved.records(in: otherID) == [other])
    }

    @Test func clearRemovedOnlyClearsNamedFramesInTheGivenRoll() throws {
        let dir = try Self.tempDir("clear")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = ImportHistoryStore(file: dir.appendingPathComponent("ImportHistory.json"))
        defer { store.flush() }
        let rollA = UUID(), rollB = UUID()
        let a = Self.record(named: "DSC00001.ARW", in: rollA)
        let b = Self.record(named: "DSC00002.ARW", in: rollA)
        let c = Self.record(named: "DSC00001.ARW", in: rollB)
        store.record([a, b, c])
        let removedAt = Date()
        store.markRemoved(named: ["DSC00001.ARW", "DSC00002.ARW", "UNKNOWN.ARW"], in: rollA, at: removedAt)
        store.markRemoved(named: ["DSC00001.ARW"], in: rollB, at: removedAt)
        store.clearRemoved(named: ["DSC00001.ARW"], in: rollA)
        #expect(store.count == 3)
        #expect(store.records(in: rollA).first { $0.fingerprint == a.fingerprint } == a)
        #expect(store.records(in: rollA).first { $0.fingerprint == b.fingerprint }?.removedAt == removedAt)
        #expect(store.records(in: rollB).first?.removedAt == removedAt)
    }

    @Test func markingRemovedReturnsOnlyTheNamesNewlyMarked() throws {
        let dir = try Self.tempDir("mark")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = ImportHistoryStore(file: dir.appendingPathComponent("ImportHistory.json"))
        defer { store.flush() }
        let rollID = UUID()
        let old = Self.record(named: "DSC00001.ARW", in: rollID)
        let new = Self.record(named: "DSC00002.ARW", in: rollID)
        store.record([old, new])
        let earlier = Date(timeIntervalSince1970: 1)
        let later = Date(timeIntervalSince1970: 2)
        #expect(store.markRemoved(named: ["DSC00001.ARW"], in: rollID, at: earlier) == ["dsc00001.arw"])
        #expect(store.markRemoved(named: ["DSC00001.ARW", "DSC00002.ARW", "dsc00002.arw", "UNKNOWN.ARW"],
                                  in: rollID, at: later) == ["dsc00002.arw"])
        let records = store.records(in: rollID)
        #expect(records.first { $0.fingerprint == old.fingerprint }?.removedAt == earlier)
        #expect(records.first { $0.fingerprint == new.fingerprint }?.removedAt == later)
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
        defer { history.flush() }
        let resolve = bookmarks.folderResolver
        var resolved: [UUID] = []
        let matches = try ImportedFrameIndex.findMatches(
            for: candidates,
            history: history,
            rolls: bookmarks.rolls,
            notConnected: [offlineRoll.id],
            resolve: {
                resolved.append($0.id)
                return resolve($0)
            }
        )

        #expect(!resolved.contains(offlineRoll.id))
        #expect(history.records(in: offlineRoll.id).count == 1)
        #expect(matches["DCIM/100MSDCF/DSC00001.ARW"] == AlreadyImportedMatch(rollID: offlineRoll.id, rollName: offlineRoll.name, state: .notConnected))
        #expect(matches["DCIM/100MSDCF/DSC00002.ARW"] == AlreadyImportedMatch(rollID: inPlaceEntry.id, rollName: inPlaceEntry.name))
        #expect(matches["DCIM/100MSDCF/DSC00003.ARW"] == nil)
    }

    @Test func aNonFileSourceCannotBorrowTheFingerprintOfALocalFile() throws {
        let lookup = try Lookup()
        defer { lookup.close() }
        let local = try lookup.raw(in: lookup.source)
        let remote = try #require(URL(string: "test://card\(local.path)"))
        let info = try ARWFrameInfo.read(from: local)
        #expect(remote.path == local.path)
        #expect(ImportedFrameFingerprint.read(from: remote) == nil)
        let candidate = ImportedFrameIndex.Candidate(id: "remote", url: remote, info: info)
        let roll = try lookup.roll(named: "Local")
        _ = try lookup.raw(in: roll.url)
        #expect(try lookup.match(candidate, in: [roll.entry]) == nil)
    }

    @Test(arguments: [false, true])
    func aNonFileRollCannotUseALocalFolderAtTheSamePath(recorded: Bool) throws {
        let lookup = try Lookup()
        defer { lookup.close() }
        let roll = try lookup.roll(named: "Local")
        let original = try lookup.raw(in: lookup.source)
        _ = try lookup.raw(in: roll.url)
        let record = try lookup.record(for: original, in: roll.entry.id)
        if recorded { lookup.history.record([record]) }
        let remote = try #require(URL(string: "test://roll\(roll.url.path)"))
        #expect(remote.path == roll.url.path)
        #expect(throws: URLError(.unsupportedURL)) {
            try ImportedFrameIndex.findMatches(for: [lookup.candidate(original)], history: lookup.history,
                                               rolls: [roll.entry]) { _ in remote }
        }
        #expect(lookup.history.records(in: roll.entry.id) == (recorded ? [record] : []))
    }

    @Test func aReachableRecordNeedsAFrameOfTheRightSizeAndIsDroppedIfMissing() throws {
        let lookup = try Lookup()
        defer { lookup.close() }
        let roll = try lookup.roll(named: "Renamed")
        let unused = try lookup.roll(named: "Unused")
        let original = try lookup.raw(in: lookup.source)
        let copy = try lookup.raw(in: roll.url)
        let candidate = lookup.candidate(original)
        let record = try lookup.record(for: original, in: roll.entry.id)
        lookup.history.record([record])

        // A current record needs the right name and size, without opening the copy's header.
        let differentCapture = Self.minimalARW(captured: "2026:11:15 10:00:00")
        try differentCapture.write(to: copy)
        var resolved: [UUID] = []
        let matches = try ImportedFrameIndex.findMatches(for: [candidate], history: lookup.history, rolls: [roll.entry, unused.entry]) {
            resolved.append($0.id)
            return $0.id == roll.entry.id ? roll.url : unused.url
        }
        #expect(matches[candidate.id] == .init(rollID: roll.entry.id, rollName: "Renamed"))
        #expect(resolved == [roll.entry.id])

        try FileManager.default.removeItem(at: copy)
        #expect(try lookup.match(candidate, in: [roll.entry]) == nil)
        #expect(lookup.history.records(in: roll.entry.id).isEmpty)

        lookup.history.record([record])
        try Data([0]).write(to: copy)
        #expect(try lookup.match(candidate, in: [roll.entry]) == nil)
        #expect(lookup.history.records(in: roll.entry.id).isEmpty)
    }

    @Test func onlyRollsStillInTheLibraryCanMatchARecord() throws {
        let lookup = try Lookup()
        defer { lookup.close() }
        let forgotten = try lookup.roll(named: "Forgotten")
        let other = try lookup.roll(named: "Other")
        let original = try lookup.raw(in: lookup.source)
        _ = try lookup.raw(in: forgotten.url)
        lookup.history.record([try lookup.record(for: original, in: forgotten.entry.id)])

        let candidate = lookup.candidate(original)
        var resolved: [UUID] = []
        let matches = try ImportedFrameIndex.findMatches(for: [candidate], history: lookup.history, rolls: [other.entry]) {
            resolved.append($0.id)
            return $0.id == forgotten.entry.id ? forgotten.url : other.url
        }
        #expect(matches.isEmpty)
        #expect(resolved == [other.entry.id])
        #expect(lookup.history.records(in: forgotten.entry.id).count == 1)
    }

    @Test func aScanBeatsOfflineAndRemovedRecordsAndOfflineBeatsRemoved() throws {
        let lookup = try Lookup()
        defer { lookup.close() }
        let removed = try lookup.roll(named: "Removed")
        let offline = try lookup.roll(named: "Offline")
        let reachable = try lookup.roll(named: "Reachable")
        let original = try lookup.raw(in: lookup.source)
        let copy = try lookup.raw(in: reachable.url)
        let candidate = lookup.candidate(original)
        lookup.history.record([
            try lookup.record(for: original, in: offline.entry.id),
            try lookup.record(for: original, in: removed.entry.id),
        ])
        lookup.history.markRemoved(named: [original.lastPathComponent], in: removed.entry.id)
        try FileManager.default.removeItem(at: offline.url)
        let rolls = [removed.entry, offline.entry, reachable.entry]

        #expect(try lookup.match(candidate, in: rolls) == .init(rollID: reachable.entry.id, rollName: "Reachable"))
        try FileManager.default.removeItem(at: copy)
        #expect(try lookup.match(candidate, in: rolls) == .init(rollID: offline.entry.id, rollName: "Offline", state: .notConnected))
        #expect(try lookup.match(candidate, in: [removed.entry]) == .init(rollID: removed.entry.id, rollName: "Removed", state: .removed))
        #expect(lookup.history.records(in: offline.entry.id).count == 1)
        #expect(lookup.history.records(in: removed.entry.id).first?.removedAt != nil)
    }

    @Test func anAddedRollUsesPreparedHeadersWithoutRevisitingOtherRolls() async throws {
        let lookup = try Lookup()
        defer { lookup.close() }
        let existing = try lookup.roll(named: "Existing")
        let added = try lookup.roll(named: "Added")
        let first = try lookup.raw(in: lookup.source)
        let second = try lookup.raw(named: "DSC00002.ARW", in: lookup.source)
        let firstCopy = try lookup.raw(in: existing.url)
        let secondCopy = try lookup.raw(named: second.lastPathComponent, in: added.url)
        let candidates = try await CardCull.run(folder: lookup.source).candidates
        let reads = Mutex<[String]>([])
        var index = try ImportedFrameIndex(candidates: candidates) { url in
            reads.withLock { $0.append(url.canonicalPath) }
            return try ARWFrameInfo.read(from: url)
        }
        #expect(reads.withLock { $0 }.isEmpty)
        var resolved: [UUID] = []
        let resolve = lookup.bookmarks.folderResolver
        func matches(_ rolls: [BookmarkStore.LibraryRoll]) throws -> [String: AlreadyImportedMatch] {
            try index.findMatches(history: lookup.history, rolls: rolls) {
                resolved.append($0.id)
                return resolve($0)
            }
        }
        let initial = try matches([existing.entry])
        #expect(reads.withLock { $0 } == [firstCopy.canonicalPath])
        #expect(initial[first.lastPathComponent]?.rollID == existing.entry.id)
        #expect(initial[second.lastPathComponent] == nil)
        let updated = try matches([existing.entry, added.entry])
        #expect(reads.withLock { $0 } == [firstCopy.canonicalPath, secondCopy.canonicalPath])
        #expect(updated[first.lastPathComponent] == initial[first.lastPathComponent])
        #expect(updated[second.lastPathComponent]?.rollID == added.entry.id)
        #expect(resolved == [existing.entry.id, added.entry.id])
    }

    @Test(arguments: [false, true], [false, true])
    func aLostRollCopyReopensOnlyTheAffectedLookups(recorded: Bool, replaced: Bool) throws {
        let lookup = try Lookup()
        defer { lookup.close() }
        let winning = try lookup.roll(named: "Winning")
        let other = try lookup.roll(named: "Other")
        let added = try lookup.roll(named: "Added")
        let first = try lookup.raw(in: lookup.source)
        let second = try lookup.raw(named: "DSC00002.ARW", in: lookup.source)
        let copies = try [first, second].map { try lookup.raw(named: $0.lastPathComponent, in: winning.url) }
        _ = try lookup.raw(in: other.url)
        if recorded {
            lookup.history.record(try copies.map { try lookup.record(for: $0, in: winning.entry.id) })
        }
        var index = try ImportedFrameIndex(candidates: [lookup.candidate(first), lookup.candidate(second)])
        let resolve = lookup.bookmarks.folderResolver
        let rolls = [winning.entry, other.entry]
        let initial = try index.findMatches(history: lookup.history, rolls: rolls, resolve: resolve)
        try #require(initial.count == 2 && initial.values.allSatisfy { $0.rollID == winning.entry.id })
        for copy in copies {
            if replaced {
                let different = Self.minimalARW(captured: "2026:11:15 10:00:00")
                try #require(SourceStamp.of(copy)?.size == Int64(different.count))
                try different.write(to: copy, options: .atomic)
            } else {
                try FileManager.default.removeItem(at: copy)
            }
        }
        let updated = try index.findMatches(history: lookup.history, rolls: rolls + [added.entry], resolve: resolve)
        #expect(updated == [first.path: .init(rollID: other.entry.id, rollName: "Other")])
        #expect(lookup.history.records(in: winning.entry.id).isEmpty)
        let repeated = try index.findMatches(history: lookup.history, rolls: rolls + [added.entry]) { _ in
            Issue.record("The replacement and missing copies were already checked")
            return nil
        }
        #expect(repeated == updated)
    }

    @Test(arguments: [false, true], [false, true])
    func aReplacementReopensOnlyTheMissesThatDependedOnIt(removed: Bool, sameSize: Bool) throws {
        let lookup = try Lookup()
        defer { lookup.close() }
        var roll = try lookup.roll(named: "First")
        let last = try lookup.roll(named: "Last")
        let original = try lookup.raw(in: lookup.source)
        let other = try lookup.raw(named: "DSC00002.ARW", in: lookup.source)
        let copy = roll.url.appendingPathComponent(original.lastPathComponent)
        let wrong = Self.minimalARW(captured: "2026:11:15 10:00:00", padding: sameSize ? 0 : 10)
        try wrong.write(to: copy)
        try Self.minimalARW(captured: "2026:11:15 10:00:00").write(to: roll.url.appendingPathComponent(other.lastPathComponent))
        _ = try lookup.raw(in: last.url)
        let record = try lookup.record(for: original, in: roll.entry.id)
        if removed {
            lookup.history.record([record])
            lookup.history.markRemoved(named: [original.lastPathComponent], in: roll.entry.id)
            roll.entry.frameCount = 0
        }
        let reads = Mutex<[String]>([])
        var index = try ImportedFrameIndex(candidates: [lookup.candidate(original), lookup.candidate(other)]) { url in
            reads.withLock { $0.append(url.canonicalPath) }
            return try ARWFrameInfo.read(from: url)
        }
        let resolve = lookup.bookmarks.folderResolver
        let rolls = [roll.entry, last.entry]
        let initial = try index.findMatches(history: lookup.history, rolls: rolls, resolve: resolve)
        try #require(initial[original.path]?.rollID == last.entry.id && initial[other.path] == nil)
        reads.withLock { $0.removeAll() }
        let unchanged = try index.findMatches(history: lookup.history, rolls: rolls) { _ in
            Issue.record("Unchanged misses should reuse their inspection")
            return nil
        }
        #expect(unchanged == initial)
        #expect(reads.withLock { $0 }.isEmpty)
        try Data(contentsOf: original).write(to: copy, options: .atomic)
        let updated = try index.findMatches(history: lookup.history, rolls: [roll.entry], resolve: resolve)
        #expect(updated == [original.path: .init(rollID: roll.entry.id, rollName: "First")])
        #expect(reads.withLock { $0 } == [copy.canonicalPath])
        #expect(lookup.history.records(in: roll.entry.id) == (removed ? [record] : []))
    }

    @Test func anInPlaceRewriteOfEitherSameNamedCopyCanTurnAMissIntoAMatch() throws {
        let lookup = try Lookup()
        defer { lookup.close() }
        let roll = try lookup.roll(named: "Roll")
        let original = try lookup.raw(in: lookup.source)
        let different = Self.minimalARW(captured: "2026:11:15 10:00:00")
        let copies = try ["100MSDCF", "101MSDCF"].map { name in
            let folder = roll.url.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let copy = folder.appendingPathComponent(original.lastPathComponent)
            try different.write(to: copy)
            return copy
        }
        var index = try ImportedFrameIndex(candidates: [lookup.candidate(original)])
        func matches() throws -> [String: AlreadyImportedMatch] {
            try index.findMatches(history: lookup.history, rolls: [roll.entry], resolve: lookup.bookmarks.folderResolver)
        }
        try #require(try matches().isEmpty)
        for copy in copies {
            try Data(contentsOf: original).write(to: copy)
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 42)], ofItemAtPath: copy.path)
            #expect(try matches()[original.path]?.rollID == roll.entry.id)
            try different.write(to: copy, options: .atomic)
            #expect(try matches().isEmpty)
        }
    }

    @Test(arguments: [false, true], [false, true])
    func anInterruptedHeaderReadPreservesHistoryAndRetries(recorded: Bool, changedDuringRead: Bool) throws {
        let lookup = try Lookup()
        defer { lookup.close() }
        var roll = try lookup.roll(named: "Roll")
        let original = try lookup.raw(in: lookup.source)
        let copy = try lookup.raw(in: roll.url)
        let record = try lookup.record(for: original, in: roll.entry.id)
        if changedDuringRead { roll.entry.frameCount = 1 }
        if recorded { lookup.history.record([record]) }
        let attempts = Mutex(0)
        let firstVersion = try #require(SourceStamp.of(copy))
        var index = try ImportedFrameIndex(candidates: [lookup.candidate(original)]) { url in
            guard url.canonicalPath == copy.canonicalPath, SourceStamp.of(url) != firstVersion else {
                return try ARWFrameInfo.read(from: url)
            }
            let attempt = attempts.withLock { count in
                count += 1
                return count
            }
            guard attempt == 1 else { return try ARWFrameInfo.read(from: url) }
            guard changedDuringRead else { throw CocoaError(.fileReadUnknown) }
            let obsolete = try ARWFrameInfo.read(from: url)
            try Data(contentsOf: original).write(to: url, options: .atomic)
            return obsolete
        }
        let resolve = lookup.bookmarks.folderResolver
        let initial = try index.findMatches(history: lookup.history, rolls: [roll.entry], resolve: resolve)
        try #require(initial[original.path]?.state == .inRoll)
        let bytes = try changedDuringRead ? Self.minimalARW(captured: "2026:11:15 10:00:00") : Data(contentsOf: original)
        try bytes.write(to: copy, options: .atomic)
        let failed = try index.findMatches(history: lookup.history, rolls: [roll.entry], resolve: resolve)
        #expect(failed.isEmpty)
        #expect(attempts.withLock { $0 } == 1)
        lookup.history.flush()
        let saved = ImportHistoryStore(file: lookup.history.file)
        #expect(saved.records(in: roll.entry.id) == (recorded ? [record] : []))
        let recovered = try index.findMatches(history: lookup.history, rolls: [roll.entry], resolve: resolve)
        #expect(recovered == initial)
        #expect(attempts.withLock { $0 } == 2)
        #expect(lookup.history.records(in: roll.entry.id) == (recorded ? [record] : []))
    }

    @Test(arguments: [false, true])
    func aCachedCopyFollowsItsRollOfflineAndBack(recorded: Bool) throws {
        let lookup = try Lookup()
        defer { lookup.close() }
        let roll = try lookup.roll(named: "Roll")
        let raw = try lookup.raw(in: lookup.source)
        _ = try lookup.raw(in: roll.url)
        if recorded { lookup.history.record([try lookup.record(for: raw, in: roll.entry.id)]) }
        var index = try ImportedFrameIndex(candidates: [lookup.candidate(raw)])
        let resolve = lookup.bookmarks.folderResolver
        let initial = try index.findMatches(history: lookup.history, rolls: [roll.entry], resolve: resolve)
        try #require(initial[raw.path]?.state == .inRoll)
        let offline = try index.findMatches(history: lookup.history, rolls: [roll.entry], notConnected: [roll.entry.id]) { _ in
            Issue.record("The disconnected roll was asked for its folder")
            return nil
        }
        #expect(offline[raw.path]?.state == (recorded ? .notConnected : nil))
        let connected = try index.findMatches(history: lookup.history, rolls: [roll.entry], resolve: resolve)
        #expect(connected == initial)
    }

    @Test func aCopyMovedWithinARollIsVerifiedAtItsNewPath() throws {
        let lookup = try Lookup()
        defer { lookup.close() }
        var roll = try lookup.roll(named: "Roll")
        let raw = try lookup.raw(in: lookup.source)
        let copy = try lookup.raw(in: roll.url)
        roll.entry.frameCount = 1
        lookup.history.record([try lookup.record(for: raw, in: roll.entry.id)])
        var index = try ImportedFrameIndex(candidates: [lookup.candidate(raw)])
        let resolve = lookup.bookmarks.folderResolver
        let initial = try index.findMatches(history: lookup.history, rolls: [roll.entry], resolve: resolve)
        try #require(initial[raw.path]?.state == .inRoll)
        let subfolder = roll.url.appendingPathComponent("DCIM")
        try FileManager.default.createDirectory(at: subfolder, withIntermediateDirectories: false)
        let moved = subfolder.appendingPathComponent(copy.lastPathComponent)
        try FileManager.default.moveItem(at: copy, to: moved)
        let updated = try index.findMatches(history: lookup.history, rolls: [roll.entry], resolve: resolve)
        #expect(updated == initial)
        #expect(lookup.history.records(in: roll.entry.id).isEmpty)
        try FileManager.default.removeItem(at: moved)
        let gone = try index.findMatches(history: lookup.history, rolls: [roll.entry], resolve: resolve)
        #expect(gone.isEmpty)
    }

    @Test(arguments: [false, true], [false, true])
    func aReplacementBeforeIndexingUsesItsOwnHeader(recorded: Bool, fromCull: Bool) async throws {
        let lookup = try Lookup()
        defer { lookup.close() }
        let earlier = try lookup.roll(named: "Earlier")
        let current = try lookup.roll(named: "Current")
        let raw = try lookup.raw(in: lookup.source)
        let candidate: ImportedFrameIndex.Candidate
        if fromCull {
            let cull = try await CardCull.run(folder: lookup.source)
            candidate = try #require(cull.candidates.first)
        } else {
            candidate = lookup.candidate(raw)
        }
        _ = try lookup.raw(in: earlier.url)
        let previous = try lookup.record(for: raw, in: earlier.entry.id)
        let replacement = Self.minimalARW(captured: "2026:11:15 10:00:00")
        try replacement.write(to: raw, options: .atomic)
        try replacement.write(to: current.url.appendingPathComponent(raw.lastPathComponent))
        let latest = try lookup.record(for: raw, in: current.entry.id)
        try #require(previous.fingerprint.byteSize == latest.fingerprint.byteSize)
        if recorded { lookup.history.record([previous, latest]) }
        let result = try lookup.match(candidate, in: [earlier.entry, current.entry])
        #expect(result == .init(rollID: current.entry.id, rollName: "Current"))
    }

    @Test(arguments: [false, true], [false, true])
    func aTemporarilyMissingCardIsRetriedInRetainedRolls(recorded: Bool, beforeIndexing: Bool) throws {
        let lookup = try Lookup()
        defer { lookup.close() }
        let retained = try lookup.roll(named: "Retained")
        let added = try lookup.roll(named: "Added")
        let raw = try lookup.raw(in: lookup.source)
        _ = try lookup.raw(in: retained.url)
        if recorded { lookup.history.record([try lookup.record(for: raw, in: retained.entry.id)]) }
        let original = try #require(SourceStamp.of(raw))
        let away = lookup.root.appendingPathComponent("Away")
        let candidate = ImportedFrameIndex.Candidate(id: raw.path, reading: raw)
        if beforeIndexing { try FileManager.default.moveItem(at: lookup.source, to: away) }
        var index = try ImportedFrameIndex(candidates: [candidate])
        if !beforeIndexing { try FileManager.default.moveItem(at: lookup.source, to: away) }
        let resolve = lookup.bookmarks.folderResolver
        let initial = try index.findMatches(history: lookup.history, rolls: [retained.entry], resolve: resolve)
        #expect(initial.isEmpty)
        try FileManager.default.moveItem(at: away, to: lookup.source)
        try #require(SourceStamp.of(raw) == original)
        let updated = try index.findMatches(history: lookup.history, rolls: [retained.entry, added.entry], resolve: resolve)
        #expect(updated[raw.path] == .init(rollID: retained.entry.id, rollName: "Retained"))
        #expect(lookup.history.records(in: retained.entry.id).count == (recorded ? 1 : 0))
    }

    @Test func aReappearingSourceRetriesOnlyInconclusiveChecksForItsOwnPath() throws {
        let lookup = try Lookup()
        defer { lookup.close() }
        let unrelated = try lookup.roll(named: "Unrelated")
        let retained = try lookup.roll(named: "Retained")
        let added = try lookup.roll(named: "Added")
        let subfolder = lookup.source.appendingPathComponent("100MSDCF")
        try FileManager.default.createDirectory(at: subfolder, withIntermediateDirectories: false)
        let first = try lookup.raw(in: lookup.source)
        let second = try lookup.raw(in: subfolder)
        _ = try lookup.raw(in: retained.url)
        _ = try lookup.raw(in: added.url)
        var index = try ImportedFrameIndex(candidates: [lookup.candidate(first), lookup.candidate(second)])
        let away = lookup.root.appendingPathComponent("Away")
        try FileManager.default.moveItem(at: subfolder, to: away)
        let rolls = [unrelated.entry, retained.entry]
        let resolve = lookup.bookmarks.folderResolver
        let initial = try index.findMatches(history: lookup.history, rolls: rolls, resolve: resolve)
        #expect(initial[first.path]?.rollID == retained.entry.id)
        #expect(initial[second.path] == nil)
        let stillAway = try index.findMatches(history: lookup.history, rolls: rolls) { _ in
            Issue.record("The source is still away")
            return nil
        }
        #expect(stillAway == initial)
        try FileManager.default.moveItem(at: away, to: subfolder)
        var visited: [UUID] = []
        let recovered = try index.findMatches(history: lookup.history, rolls: rolls + [added.entry]) {
            visited.append($0.id)
            return resolve($0)
        }
        #expect(visited == [retained.entry.id, added.entry.id])
        #expect(recovered[first.path] == initial[first.path])
        #expect(recovered[second.path]?.rollID == retained.entry.id)
    }

    @Test(arguments: [false, true])
    func aChangedSourceCannotMatchAnAddedRollOrKeepAnEarlierMatch(recorded: Bool) throws {
        let lookup = try Lookup()
        defer { lookup.close() }
        let first = try lookup.roll(named: "First")
        let added = try lookup.roll(named: "Added")
        let deleted = try lookup.raw(in: lookup.source)
        let replaced = try lookup.raw(named: "DSC00002.ARW", in: lookup.source)
        let rewritten = try lookup.raw(named: "DSC00003.ARW", in: lookup.source)
        let unchanged = try lookup.raw(named: "DSC00004.ARW", in: lookup.source)
        let sources = [deleted, replaced, rewritten, unchanged]
        _ = try lookup.raw(in: first.url)
        for source in sources where !recorded || source != deleted {
            _ = try lookup.raw(named: source.lastPathComponent, in: added.url)
        }
        let records = try sources.map { try lookup.record(for: $0, in: added.entry.id) }
        if recorded { lookup.history.record(records) }
        var index = try ImportedFrameIndex(candidates: sources.map(lookup.candidate))
        let resolve = lookup.bookmarks.folderResolver
        let initial = try index.findMatches(history: lookup.history, rolls: [first.entry], resolve: resolve)
        #expect(initial[deleted.path]?.rollID == first.entry.id)
        let different = Self.minimalARW(captured: "2026:11:15 10:00:00")
        try FileManager.default.removeItem(at: deleted)
        try different.write(to: replaced, options: .atomic)
        try different.write(to: rewritten)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 42)], ofItemAtPath: rewritten.path)
        let updated = try index.findMatches(history: lookup.history, rolls: [first.entry, added.entry], resolve: resolve)
        #expect(updated == [unchanged.path: .init(rollID: added.entry.id, rollName: "Added")])
        #expect(lookup.history.records(in: added.entry.id).count == (recorded ? records.count : 0))
    }

    @Test(arguments: [false, true], [false, true])
    func losingAMatchRechecksARollThatCouldNotBeReached(recorded: Bool, knownOffline: Bool) throws {
        let lookup = try Lookup()
        defer { lookup.close() }
        var offline = try lookup.roll(named: "Offline")
        let last = try lookup.roll(named: "Last")
        let source = try lookup.raw(in: lookup.source)
        _ = try lookup.raw(in: offline.url)
        _ = try lookup.raw(in: last.url)
        offline.entry.frameCount = 1
        if recorded { lookup.history.record([try lookup.record(for: source, in: offline.entry.id)]) }
        var index = try ImportedFrameIndex(candidates: [lookup.candidate(source)])
        let initial = try index.findMatches(history: lookup.history, rolls: [offline.entry, last.entry],
                                            notConnected: knownOffline ? [offline.entry.id] : []) { roll in
            if knownOffline { #expect(roll.id == last.entry.id) }
            return roll.id == last.entry.id ? last.url : nil
        }
        #expect(initial[source.path]?.rollID == last.entry.id)
        let updated = try index.findMatches(history: lookup.history, rolls: [offline.entry],
                                            resolve: lookup.bookmarks.folderResolver)
        #expect(updated[source.path] == .init(rollID: offline.entry.id, rollName: "Offline"))
    }

    @Test func aFolderThatDisappearsAfterResolutionIsNotRememberedAsEmpty() throws {
        let lookup = try Lookup()
        defer { lookup.close() }
        let first = try lookup.roll(named: "First")
        let last = try lookup.roll(named: "Last")
        let source = try lookup.raw(in: lookup.source)
        _ = try lookup.raw(in: last.url)
        var index = try ImportedFrameIndex(candidates: [lookup.candidate(source)])
        try FileManager.default.removeItem(at: first.url)
        let initial = try index.findMatches(history: lookup.history, rolls: [first.entry, last.entry]) {
            $0.id == first.entry.id ? first.url : last.url
        }
        #expect(initial[source.path]?.rollID == last.entry.id)
        try FileManager.default.createDirectory(at: first.url, withIntermediateDirectories: false)
        _ = try lookup.raw(in: first.url)
        let updated = try index.findMatches(history: lookup.history, rolls: [first.entry]) { _ in first.url }
        #expect(updated[source.path]?.rollID == first.entry.id)
    }

    /// The library is the same from one lookup to the next, so only the roll's own folder can say it is back. A
    /// bookmark may fail to resolve, or resolve to a folder whose drive has just gone.
    @Test(arguments: [false, true], [false, true])
    func aRollThatCouldNotBeReachedIsAskedAgainUntilItAnswers(recorded: Bool, resolved: Bool) throws {
        let lookup = try Lookup()
        defer { lookup.close() }
        let roll = try lookup.roll(named: "Roll")
        let raw = try lookup.raw(in: lookup.source)
        _ = try lookup.raw(in: roll.url)
        if recorded { lookup.history.record([try lookup.record(for: raw, in: roll.entry.id)]) }
        let candidate = lookup.candidate(raw)
        var index = try ImportedFrameIndex(candidates: [candidate])
        let away = lookup.root.appendingPathComponent("Away")
        try FileManager.default.moveItem(at: roll.url, to: away)
        var asked = 0
        func unreached(_: BookmarkStore.LibraryRoll) -> URL? {
            asked += 1
            return resolved ? roll.url : nil
        }
        let first = try index.findMatches(history: lookup.history, rolls: [roll.entry], resolve: unreached)
        #expect(first[raw.path]?.state == (recorded ? .notConnected : nil))
        let stillAway = try index.findMatches(history: lookup.history, rolls: [roll.entry], resolve: unreached)
        #expect(stillAway == first)
        #expect(asked == 2)
        #expect(lookup.history.records(in: roll.entry.id).count == (recorded ? 1 : 0))
        try FileManager.default.moveItem(at: away, to: roll.url)
        let reached = try index.findMatches(history: lookup.history, rolls: [roll.entry]) { _ in roll.url }
        #expect(reached == [raw.path: .init(rollID: roll.entry.id, rollName: "Roll")])
        let fresh = try ImportedFrameIndex.findMatches(for: [candidate], history: lookup.history, rolls: [roll.entry]) { _ in roll.url }
        #expect(reached == fresh)
        #expect(lookup.history.records(in: roll.entry.id).count == (recorded ? 1 : 0))
    }

    @Test(arguments: [false, true])
    func aRecordStopsAnsweringOnceItsRollIsReachedWithoutTheFrame(resolved: Bool) throws {
        let lookup = try Lookup()
        defer { lookup.close() }
        let roll = try lookup.roll(named: "Roll")
        let raw = try lookup.raw(in: lookup.source)
        lookup.history.record([try lookup.record(for: raw, in: roll.entry.id)])
        var index = try ImportedFrameIndex(candidates: [lookup.candidate(raw)])
        let away = lookup.root.appendingPathComponent("Away")
        try FileManager.default.moveItem(at: roll.url, to: away)
        let unreached = try index.findMatches(history: lookup.history, rolls: [roll.entry]) { _ in resolved ? roll.url : nil }
        #expect(unreached[raw.path]?.state == .notConnected)
        try FileManager.default.moveItem(at: away, to: roll.url)
        let reached = try index.findMatches(history: lookup.history, rolls: [roll.entry]) { _ in roll.url }
        #expect(reached.isEmpty)
        #expect(lookup.history.records(in: roll.entry.id).isEmpty)
    }

    @Test(arguments: [false, true])
    func aRollReachedAgainIsScannedInItsPlaceBeforeLaterFolders(resolved: Bool) throws {
        let lookup = try Lookup()
        defer { lookup.close() }
        let first = try lookup.roll(named: "First")
        let last = try lookup.roll(named: "Last")
        let inBoth = try lookup.raw(in: lookup.source)
        let inFirst = try lookup.raw(named: "DSC00002.ARW", in: lookup.source)
        let inNeither = try lookup.raw(named: "DSC00003.ARW", in: lookup.source)
        _ = try lookup.raw(in: first.url)
        _ = try lookup.raw(named: "DSC00002.ARW", in: first.url)
        _ = try lookup.raw(in: last.url)
        let candidates = [inBoth, inFirst, inNeither].map(lookup.candidate)
        let rolls = [first.entry, last.entry]
        var index = try ImportedFrameIndex(candidates: candidates)
        let away = lookup.root.appendingPathComponent("Away")
        try FileManager.default.moveItem(at: first.url, to: away)
        let unreached = try index.findMatches(history: lookup.history, rolls: rolls) {
            $0.id == last.entry.id ? last.url : resolved ? first.url : nil
        }
        #expect(unreached == [inBoth.path: .init(rollID: last.entry.id, rollName: "Last")])
        try FileManager.default.moveItem(at: away, to: first.url)
        var visited: [UUID] = []
        let reached = try index.findMatches(history: lookup.history, rolls: rolls) {
            visited.append($0.id)
            return $0.id == first.entry.id ? first.url : last.url
        }
        #expect(visited == [first.entry.id])
        #expect(reached == [inBoth.path: .init(rollID: first.entry.id, rollName: "First"),
                            inFirst.path: .init(rollID: first.entry.id, rollName: "First")])
        let fresh = try ImportedFrameIndex.findMatches(for: candidates, history: lookup.history, rolls: rolls) {
            $0.id == first.entry.id ? first.url : last.url
        }
        #expect(reached == fresh)
    }

    /// A roll the app believes is away is not asked. One that only failed to answer is asked again about its own
    /// record, once, and the frame that lost its match elsewhere is not looked for in it.
    @Test(arguments: [false, true])
    func losingAMatchAddsNoWorkForAnUnrelatedRecordInARollThatIsAway(knownOffline: Bool) throws {
        let lookup = try Lookup()
        defer { lookup.close() }
        var offline = try lookup.roll(named: "Offline")
        let last = try lookup.roll(named: "Last")
        let a = try lookup.raw(in: lookup.source)
        let b = try lookup.raw(named: "DSC00002.ARW", in: lookup.source)
        _ = try lookup.raw(in: last.url)
        offline.entry.frameCount = 1
        lookup.history.record([try lookup.record(for: b, in: offline.entry.id)])
        var index = try ImportedFrameIndex(candidates: [lookup.candidate(a), lookup.candidate(b)])
        let notConnected: Set<UUID> = knownOffline ? [offline.entry.id] : []
        var asked: [UUID] = []
        func resolve(_ roll: BookmarkStore.LibraryRoll) -> URL? {
            asked.append(roll.id)
            return roll.id == last.entry.id ? last.url : nil
        }
        let initial = try index.findMatches(history: lookup.history, rolls: [offline.entry, last.entry],
                                            notConnected: notConnected, resolve: resolve)
        #expect(initial[a.path]?.rollID == last.entry.id)
        #expect(initial[b.path]?.state == .notConnected)
        asked = []
        let updated = try index.findMatches(history: lookup.history, rolls: [offline.entry],
                                            notConnected: notConnected, resolve: resolve)
        #expect(asked == (knownOffline ? [] : [offline.entry.id]))
        #expect(updated[a.path] == nil)
        #expect(updated[b.path] == initial[b.path])
    }

    @Test func removingTheOnlyMatchInTheLastFolderDoesNotRepeatEarlierMisses() throws {
        let lookup = try Lookup()
        defer { lookup.close() }
        let first = try lookup.roll(named: "First")
        let last = try lookup.roll(named: "Last")
        let source = try lookup.raw(in: lookup.source)
        _ = try lookup.raw(in: last.url)
        var index = try ImportedFrameIndex(candidates: [lookup.candidate(source)])
        let initial = try index.findMatches(history: lookup.history, rolls: [first.entry, last.entry],
                                            resolve: lookup.bookmarks.folderResolver)
        #expect(initial[source.path]?.rollID == last.entry.id)
        let updated = try index.findMatches(history: lookup.history, rolls: [first.entry]) { _ in
            Issue.record("The first folder was already checked for this frame")
            return first.url
        }
        #expect(updated.isEmpty)
    }

    @Test func losingTwoMatchesChecksOnlyTheFolderThatSkippedAFrame() throws {
        let lookup = try Lookup()
        defer { lookup.close() }
        let empty = try lookup.roll(named: "Empty")
        let first = try lookup.roll(named: "First")
        let middle = try lookup.roll(named: "Middle")
        let last = try lookup.roll(named: "Last")
        let a = try lookup.raw(in: lookup.source)
        let b = try lookup.raw(named: "DSC00002.ARW", in: lookup.source)
        _ = try lookup.raw(in: first.url)
        _ = try lookup.raw(in: middle.url)
        _ = try lookup.raw(named: b.lastPathComponent, in: last.url)
        var index = try ImportedFrameIndex(candidates: [lookup.candidate(a), lookup.candidate(b)])
        let resolve = lookup.bookmarks.folderResolver
        let initial = try index.findMatches(history: lookup.history, rolls: [empty.entry, first.entry, middle.entry, last.entry],
                                            resolve: resolve)
        #expect(initial[a.path]?.rollID == first.entry.id)
        #expect(initial[b.path]?.rollID == last.entry.id)
        var visited: [UUID] = []
        let updated = try index.findMatches(history: lookup.history, rolls: [empty.entry, middle.entry]) {
            visited.append($0.id)
            return resolve($0)
        }
        #expect(visited == [middle.entry.id])
        #expect(updated[a.path]?.rollID == middle.entry.id)
        #expect(updated[b.path] == nil)
    }

    @Test func removingTheWinningRollLetsAnEarlierSkippedFolderMatch() throws {
        let lookup = try Lookup()
        defer { lookup.close() }
        let original = try lookup.raw(in: lookup.source)
        let recorded = try lookup.roll(named: "Recorded")
        let skipped = try lookup.roll(named: "Skipped")
        let added = try lookup.roll(named: "Added")
        _ = try lookup.raw(in: recorded.url)
        _ = try lookup.raw(in: skipped.url)
        lookup.history.record([try lookup.record(for: original, in: recorded.entry.id)])
        let candidate = lookup.candidate(original)
        var index = try ImportedFrameIndex(candidates: [candidate])
        let resolve = lookup.bookmarks.folderResolver
        let initial = try index.findMatches(history: lookup.history, rolls: [recorded.entry, skipped.entry]) {
            #expect($0.id == recorded.entry.id)
            return resolve($0)
        }
        #expect(initial[candidate.id]?.rollID == recorded.entry.id)
        _ = try lookup.raw(in: added.url)
        let combined = try index.findMatches(history: lookup.history, rolls: [recorded.entry, skipped.entry, added.entry],
                                             resolve: resolve)
        #expect(combined[candidate.id]?.rollID == recorded.entry.id)
        let updated = try index.findMatches(history: lookup.history, rolls: [skipped.entry, added.entry], resolve: resolve)
        #expect(updated[candidate.id]?.rollID == skipped.entry.id)
    }

    @Test(arguments: [false, true])
    func addingRollsUsesTheSamePrecedenceAsCheckingTheWholeLibrary(insertFirst: Bool) throws {
        let lookup = try Lookup()
        defer { lookup.close() }
        let removed = try lookup.roll(named: "Removed")
        let offline = try lookup.roll(named: "Offline")
        let firstScan = try lookup.roll(named: "First scan")
        let lastScan = try lookup.roll(named: "Last scan")
        let older = try lookup.roll(named: "Older import")
        let newer = try lookup.roll(named: "Newer import")
        let tied = try lookup.roll(named: "Same date")
        let original = try lookup.raw(in: lookup.source)
        for roll in [firstScan, lastScan, older, newer, tied] { _ = try lookup.raw(in: roll.url) }
        let candidate = lookup.candidate(original)
        let fingerprint = try #require(ImportedFrameFingerprint.read(from: original))
        func record(_ roll: BookmarkStore.LibraryRoll, _ seconds: TimeInterval) -> ImportHistoryStore.Record {
            .init(fingerprint: fingerprint, sha256: nil, rollID: roll.id, importedAt: Date(timeIntervalSince1970: seconds))
        }
        lookup.history.record([record(removed.entry, 40), record(offline.entry, 30),
                               record(older.entry, 10), record(newer.entry, 20), record(tied.entry, 20)])
        lookup.history.markRemoved(named: [original.lastPathComponent], in: removed.entry.id)
        try FileManager.default.removeItem(at: offline.url)
        var index = try ImportedFrameIndex(candidates: [candidate])
        var library: [BookmarkStore.LibraryRoll] = []
        let additions = [removed, offline, lastScan, firstScan, older, newer, tied]
        let expected = [removed, offline, lastScan, insertFirst ? firstScan : lastScan, older, newer, insertFirst ? newer : tied]
        for (roll, winner) in zip(additions, expected) {
            library.insert(roll.entry, at: insertFirst ? 0 : library.endIndex)
            let matches = try index.findMatches(history: lookup.history, rolls: library, resolve: lookup.bookmarks.folderResolver)
            let fresh = try lookup.match(candidate, in: library)
            #expect(matches[candidate.id] == fresh)
            #expect(matches[candidate.id]?.rollID == winner.entry.id)
        }
        library.removeAll { $0.id == newer.entry.id }
        let matches = try index.findMatches(history: lookup.history, rolls: library, resolve: lookup.bookmarks.folderResolver)
        #expect(matches[candidate.id]?.rollID == tied.entry.id)
    }

    @Test func puttingBackARemovedFrameClearsTheMark() throws {
        let lookup = try Lookup()
        defer { lookup.close() }
        let roll = try lookup.roll(named: "Restored")
        let original = try lookup.raw(in: lookup.source)
        let candidate = lookup.candidate(original)
        let record = try lookup.record(for: original, in: roll.entry.id)
        lookup.history.record([record])
        lookup.history.markRemoved(named: [original.lastPathComponent], in: roll.entry.id)
        let marked = try #require(lookup.history.records(in: roll.entry.id).first)
        let removed = AlreadyImportedMatch(rollID: roll.entry.id, rollName: "Restored", state: .removed)
        #expect(try lookup.match(candidate, in: [roll.entry]) == removed)

        let copy = roll.url.appendingPathComponent(original.lastPathComponent)
        try Self.minimalARW(captured: "2026:11:15 10:00:00").write(to: copy)
        let other = try #require(ImportedFrameFingerprint.read(from: copy))
        try #require(other.byteSize == record.fingerprint.byteSize && !other.matches(record.fingerprint))
        #expect(try lookup.match(candidate, in: [roll.entry]) == removed)
        #expect(lookup.history.records(in: roll.entry.id) == [marked])

        try Data(contentsOf: original).write(to: copy)
        #expect(try lookup.match(candidate, in: [roll.entry]) == .init(rollID: roll.entry.id, rollName: "Restored"))
        #expect(lookup.history.records(in: roll.entry.id) == [record])
    }

    @Test(arguments: [false, true])
    func aFrameAtItsOwnPathNeverMatchesThroughTheRecordOrTheScan(hardLink: Bool) throws {
        let lookup = try Lookup()
        defer { lookup.close() }
        let roll = try lookup.roll(named: "Source")
        let original = try lookup.raw(in: roll.url)
        let alias = lookup.root.appendingPathComponent("Alias", isDirectory: true)
        if hardLink {
            try FileManager.default.createDirectory(at: alias, withIntermediateDirectories: false)
            try FileManager.default.linkItem(at: original, to: alias.appendingPathComponent(original.lastPathComponent))
        } else {
            try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: roll.url)
        }
        let candidate = lookup.candidate(alias.appendingPathComponent(original.lastPathComponent))
        #expect(try lookup.match(candidate, in: [roll.entry]) == nil)

        lookup.history.record([try lookup.record(for: original, in: roll.entry.id)])
        #expect(try lookup.match(candidate, in: [roll.entry]) == nil)
        #expect(lookup.history.records(in: roll.entry.id).count == 1)
    }

    @Test func onlyRollsWithUncoveredFrameCountsAreListed() throws {
        let lookup = try Lookup()
        defer { lookup.close() }
        var roll = try lookup.roll(named: "Counted")
        let original = try lookup.raw(in: lookup.source)
        let nested = roll.url.appendingPathComponent("DCIM/100MSDCF")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        _ = try lookup.raw(in: nested)
        let known = try lookup.raw(named: "KNOWN.ARW", in: roll.url)
        lookup.history.record([try lookup.record(for: known, in: roll.entry.id)])
        let candidate = lookup.candidate(original)
        let expected = AlreadyImportedMatch(rollID: roll.entry.id, rollName: "Counted")

        roll.entry.frameCount = 1
        #expect(try lookup.match(candidate, in: [roll.entry]) == nil)
        roll.entry.frameCount = 0
        #expect(try lookup.match(candidate, in: [roll.entry]) == expected)
        roll.entry.frameCount = 2
        #expect(try lookup.match(candidate, in: [roll.entry]) == expected)
        roll.entry.frameCount = nil
        #expect(try lookup.match(candidate, in: [roll.entry]) == expected)
        roll.entry.frameCount = 1
        lookup.history.markRemoved(named: [known.lastPathComponent], in: roll.entry.id)
        #expect(try lookup.match(candidate, in: [roll.entry]) == expected)
    }

    @Test func cancellingDuringLookupThrowsAndLeavesStaleRecordsAlone() async throws {
        let lookup = try Lookup()
        defer { lookup.close() }
        let stale = try lookup.roll(named: "Stale")
        let other = try lookup.roll(named: "Other")
        let original = try lookup.raw(in: lookup.source)
        lookup.history.record([try lookup.record(for: original, in: stale.entry.id)])

        #expect(throws: CancellationError.self) {
            try ImportedFrameIndex.findMatches(
                for: [lookup.candidate(original)], history: lookup.history, rolls: [stale.entry, other.entry]
            ) { roll in
                if roll.id == other.entry.id { withUnsafeCurrentTask { $0?.cancel() } }
                return roll.id == stale.entry.id ? stale.url : other.url
            }
        }
        #expect(lookup.history.records(in: stale.entry.id).count == 1)
    }

    private static func record(named name: String, in rollID: UUID, importedAt: Date = Date()) -> ImportHistoryStore.Record {
        .init(fingerprint: .init(fileName: name, byteSize: 10, captureDateMs: nil, cameraModel: ""),
              sha256: nil, rollID: rollID, importedAt: importedAt)
    }

    private struct Lookup {
        let root: URL
        let source: URL
        let history: ImportHistoryStore
        let bookmarks: BookmarkStore

        init() throws {
            root = try ImportHistoryTests.tempDir("lookup")
            source = root.appendingPathComponent("Card")
            try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
            history = ImportHistoryStore(file: root.appendingPathComponent("ImportHistory.json"))
            bookmarks = BookmarkStore(file: root.appendingPathComponent("Bookmarks.json"), securityScoped: false)
        }

        func close() {
            history.flush()
            try? FileManager.default.removeItem(at: root)
        }

        func roll(named name: String) throws -> (entry: BookmarkStore.LibraryRoll, url: URL) {
            let folder = root.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            return (try #require(bookmarks.addRoll(folder, name: name, origin: .imported)), folder)
        }

        func raw(named name: String = "DSC00001.ARW", in folder: URL) throws -> URL {
            let url = folder.appendingPathComponent(name)
            try ImportHistoryTests.minimalARW(captured: "2026:11:14 10:00:00").write(to: url)
            return url
        }

        func candidate(_ original: URL) -> ImportedFrameIndex.Candidate {
            .init(id: original.path, url: original, info: try? ARWFrameInfo.read(from: original))
        }

        func record(for raw: URL, in rollID: UUID) throws -> ImportHistoryStore.Record {
            .init(fingerprint: try #require(ImportedFrameFingerprint.read(from: raw)), sha256: nil, rollID: rollID)
        }

        func match(_ candidate: ImportedFrameIndex.Candidate, in rolls: [BookmarkStore.LibraryRoll]) throws -> AlreadyImportedMatch? {
            try ImportedFrameIndex.findMatches(for: [candidate], history: history, rolls: rolls,
                                               resolve: bookmarks.folderResolver)[candidate.id]
        }
    }
}

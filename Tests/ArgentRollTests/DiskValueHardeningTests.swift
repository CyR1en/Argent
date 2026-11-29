import ArgentCore
import Darwin
import Foundation
import Testing
@testable import ArgentRoll

@Suite struct DiskValueHardeningTests {
    @Test func anOutOfRangeFlagsDateLeavesTheRecordUnreadableAndPreserved() throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = FlagStore(library: folder)
        let roll = folder.appendingPathComponent("roll")
        let data = Data(#"{"format":"camera.argent.flags","version":1,"frames":[{"fileName":"DSC00001.ARW","byteCount":1,"captureDate":1e20}]}"#.utf8)
        let file = store.file(for: roll)
        try FileManager.default.createDirectory(at: store.folder, withIntermediateDirectories: true)
        try data.write(to: file)

        #expect(store.stored(for: roll) == .unreadable)
        #expect(try !store.save(FlagRecord(frames: []), for: roll))
        #expect(try Data(contentsOf: file) == data)
    }

    @Test func anOutOfRangeFlagsDateDoesNotMatchAnAbsentDate() async {
        await #expect(processExitsWith: .success) {
            let invalid = FlagRecord.Entry(fileName: "DSC00001.ARW", byteCount: 1,
                                           captureDate: Date(timeIntervalSince1970: 1e20))
            let absent = FlagRecord.Entry(fileName: invalid.fileName, byteCount: invalid.byteCount, captureDate: nil)
            try #require(!invalid.matches(absent))
            try #require(!absent.matches(invalid))
            let record = FlagRecord(frames: [invalid, absent])
            try #require(record.frames.contains(absent))
        }
    }

    @Test func importLeavesAnUnrelatedHiddenPartialAndCopiesTheRaw() async throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let raw = root.appendingPathComponent("DSC00001.ARW")
        let destination = root.appendingPathComponent("keepers")
        let unrelated = destination.appendingPathComponent(".partial-DEADBEEF")
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        let rawBytes = Data([1, 2, 3])
        let unrelatedBytes = Data([4, 5, 6])
        try rawBytes.write(to: raw)
        try unrelatedBytes.write(to: unrelated)

        try await #require(processExitsWith: .success) { [raw = raw as URL, destination = destination as URL] in
            _ = try await KeeperCopy.run([raw], to: destination, allowsRawsVolume: true)
        }

        #expect(try Data(contentsOf: unrelated) == unrelatedBytes)
        #expect(try Data(contentsOf: destination.appendingPathComponent(raw.lastPathComponent)) == rawBytes)
    }

    @Test func minimumFileTimesRemainRepresentable() async {
        await #expect(processExitsWith: .success) {
            var info = stat()
            info.st_mtimespec = timespec(tv_sec: -9_223_372_037, tv_nsec: 145_224_192)
            info.st_ctimespec = info.st_mtimespec

            let stamp: SourceStamp? = SourceStamp(info, keepsChangeTime: true)

            try #require(stamp?.modified == Int64.min)
            try #require(stamp?.changed == Int64.min)
        }
    }

    @Test(arguments: [145_224_192, 999_999_998, 999_999_999])
    func importPreservesTimestampsInTheEarliestRepresentableSecond(nanoseconds: Int) async throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let raw = root.appendingPathComponent("DSC00001.ARW")
        let destination = root.appendingPathComponent("keepers")
        let copy = destination.appendingPathComponent(raw.lastPathComponent)
        let bytes = Data([1, 2, 3])
        try bytes.write(to: raw)

        let modified = timespec(tv_sec: -9_223_372_037, tv_nsec: nanoseconds)
        var times = [timespec(tv_sec: 0, tv_nsec: Int(UTIME_OMIT)), modified]
        try #require(utimensat(AT_FDCWD, raw.path, &times, 0) == 0)
        let expected = Int64.min + Int64(nanoseconds - 145_224_192)
        try #require(SourceStamp.of(raw)?.modified == expected)

        let outcomes = try await KeeperCopy.run([raw], to: destination, allowsRawsVolume: true)

        try #require(outcomes.count == 1)
        guard case .copied = outcomes[0] else {
            Issue.record("Import did not copy the RAW: \(outcomes)")
            return
        }
        #expect(try Data(contentsOf: copy) == bytes)
        #expect(SourceStamp.of(copy)?.modified == expected)
    }

    @Test func importLeavesNoCopyWhenWritingTheTimestampFails() async throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let raw = root.appendingPathComponent("DSC00001.ARW")
        let destination = root.appendingPathComponent("keepers")
        try Data([1, 2, 3]).write(to: raw)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        // The partial file can receive bytes but cannot have its modification time set.
        let chmod = try Process.run(URL(fileURLWithPath: "/bin/chmod"), arguments: [
            "+a", "everyone deny writeattr,file_inherit,only_inherit", destination.path,
        ])
        chmod.waitUntilExit()
        try #require(chmod.terminationStatus == 0)

        let stopped = await #expect(throws: KeeperCopy.Stopped.self) {
            try await KeeperCopy.run([raw], to: destination, allowsRawsVolume: true)
        }

        guard case .failed(.unwritable) = stopped?.outcome else {
            Issue.record("Expected an unwritable destination, got \(String(describing: stopped?.outcome))")
            return
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: destination.path).isEmpty)
    }

    @Test func unrepresentableFileTimesCannotMakeAStamp() async {
        await #expect(processExitsWith: .success) {
            var info = stat()
            info.st_ctimespec = timespec(tv_sec: 9_223_372_036, tv_nsec: 854_775_808)
            let keepingChangeTime: SourceStamp? = SourceStamp(info, keepsChangeTime: true)
            let ignoringChangeTime: SourceStamp? = SourceStamp(info, keepsChangeTime: false)
            try #require(keepingChangeTime == nil)
            try #require(ignoringChangeTime?.changed == 0)

            info.st_mtimespec = timespec(tv_sec: -9_223_372_037, tv_nsec: 145_224_191)
            let belowMinimum: SourceStamp? = SourceStamp(info, keepsChangeTime: false)
            try #require(belowMinimum == nil)
        }
    }

    @Test func invalidScalesInOtherwiseReadableHeadersAreCacheMisses() throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let gpu = try GPU()
        let cache = LinearDiskCache(folder: folder)
        let file = folder.appendingPathComponent("preview.linear")

        for scale: Float in [1e-30, 0, -0.5, 0.5] {
            let header = try JSONSerialization.data(withJSONObject: ["width": 2, "height": 1,
                                                                      "scale": scale, "decoderVersion": "test"])
            var data = Data("ARGENT-LINEAR-1\n".utf8)
            withUnsafeBytes(of: UInt32(header.count).littleEndian) { data.append(contentsOf: $0) }
            data.append(header)
            data.append(Data(count: 16))
            try data.write(to: file, options: .atomic)

            let hit = cache.load("preview", pool: gpu.texturePool)
            #expect(hit?.scale == (scale == 0.5 ? scale : nil), "scale: \(scale)")
        }
    }
}

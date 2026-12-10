import ArgentCore
import Darwin
import Foundation
import Metal
import Synchronization
import Testing
@testable import ArgentRoll

/// The disk cache as the app makes it (`LinearDiskCache(folder:)`, its writes on lanes beside its trims), against files it did
/// not write and a write landing during a trim.
@Suite struct LinearDiskCacheFileSafetyTests {
    private static func frame(_ gpu: GPU, side: Int, value: UInt16) throws -> LinearFrame {
        let texture = try gpu.texturePool.acquire(width: side, height: side)
        let values = [UInt16](repeating: value, count: side * side * 4)
        values.withUnsafeBytes {
            texture.texture.replace(region: MTLRegionMake2D(0, 0, side, side), mipmapLevel: 0, withBytes: $0.baseAddress!,
                                    bytesPerRow: side * 8)
        }
        return LinearFrame(image: texture, decoderVersion: "9", scale: 1)
    }

    private static func firstTexel(_ frame: LinearFrame) -> UInt16 {
        var texel = [UInt16](repeating: 0, count: 4)
        texel.withUnsafeMutableBytes {
            frame.texture.getBytes($0.baseAddress!, bytesPerRow: 8, from: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0)
        }
        return texel[0]
    }

    private static func inode(_ path: String) -> ino_t? {
        var info = stat()
        return lstat(path, &info) == 0 ? info.st_ino : nil
    }

    /// One queue wrote and trimmed, so a trim never deleted an entry written after it read the folder. Here the least recently
    /// used entry is stored again while a trim that read it is about to delete it: the new entry is kept.
    @Test func aTrimKeepsAnEntryWrittenOverAfterItsScan() throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let gpu = try GPU(maxIdlePoolBytes: 64 << 20)
        let probe = LinearDiskCache(folder: folder)
        probe.store(try Self.frame(gpu, side: 64, value: 1), key: "probe")
        probe.flush()
        let entryBytes = try #require(try FileManager.default.attributesOfItem(atPath: folder.appendingPathComponent("probe.linear").path)[.size] as? Int)
        try FileManager.default.removeItem(at: folder.appendingPathComponent("probe.linear"))

        // Room for one entry and a half: a trim of two deletes the older.
        let cache = LinearDiskCache(folder: folder, limitBytes: entryBytes + entryBytes / 2)
        cache.flush()
        cache.store(try Self.frame(gpu, side: 64, value: 1), key: "older")
        cache.store(try Self.frame(gpu, side: 64, value: 2), key: "newer")
        cache.flush()
        let olderPath = folder.appendingPathComponent("older.linear").path
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -3600)], ofItemAtPath: olderPath)
        let scannedInode = try #require(Self.inode(olderPath))

        let again = UncheckedSendable(try Self.frame(gpu, side: 64, value: 3))
        let written = DispatchSemaphore(value: 0)
        let reached = Flag()
        cache.temporaryWritten = { written.signal() }
        cache.trimScanned = {
            cache.store(again.value, key: "older")
            // Until the write has written its file and is about to rename it, during the scan.
            guard written.wait(timeout: .now() + 10) == .success else { return }
            reached.set()
            // A write that took no lock would rename within microseconds of here, and the trim would delete what it wrote.
            let deadline = ContinuousClock.now + .milliseconds(200)
            while ContinuousClock.now < deadline, Self.inode(olderPath) == scannedInode { usleep(1_000) }
        }
        cache.trim()
        cache.trimScanned = nil
        cache.temporaryWritten = nil
        cache.flush()
        #expect(reached.value, "the write did not reach its rename while the trim held its scan")
        let kept = try #require(cache.load("older", pool: gpu.texturePool), "the entry stored during the trim was deleted")
        #expect(Self.firstTexel(kept) == 3)
    }

    /// The temporary file is made new, as `Data.write(to:options: .atomic)` made it: a file linked at its name is passed over,
    /// not truncated and written through.
    @Test func aFileLinkedAtATemporaryNameIsLeftAlone() throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let gpu = try GPU(maxIdlePoolBytes: 64 << 20)
        let cache = LinearDiskCache(folder: folder)
        cache.flush()
        let victim = folder.appendingPathComponent("victim")
        let contents = Data("not the cache's".utf8)
        try contents.write(to: victim)
        // The write is handed these numbers for its temporary names: three linked to the victim, then a free one.
        let linked: [UInt64] = [1, 2, 3]
        for seq in linked {
            let name = folder.appendingPathComponent(".linked.linear.tmp-\(getpid())-\(seq)").path
            #expect(link(victim.path, name) == 0)
        }
        let numbers = Numbers(linked + [4])
        cache.temporaryNumber = { numbers.next() }
        cache.store(try Self.frame(gpu, side: 16, value: 7), key: "linked")
        cache.flush()
        cache.temporaryNumber = nil
        #expect(numbers.taken == 4, "the write tried each linked name, was refused, and took the free one")
        #expect(try Data(contentsOf: victim) == contents)
        var info = stat()
        #expect(lstat(victim.path, &info) == 0 && info.st_nlink == 4)
        let kept = try #require(cache.load("linked", pool: gpu.texturePool))
        #expect(Self.firstTexel(kept) == 7)
    }

    /// A header past `maxHeaderBytes` is read as a miss, never allocated for; the same entry with its header short loads.
    @Test func aHeaderPastTheLimitIsAMiss() throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let gpu = try GPU(maxIdlePoolBytes: 64 << 20)
        let cache = LinearDiskCache(folder: folder)
        cache.flush()
        func entry(padding: Int) -> Data {
            var json = Data(#"{"width":4,"height":4,"scale":1,"decoderVersion":"9"}"#.utf8)
            json.append(Data(repeating: 0x20, count: padding))
            var data = Data("ARGENT-LINEAR-1\n".utf8)
            withUnsafeBytes(of: UInt32(json.count).littleEndian) { data.append(contentsOf: $0) }
            data.append(json)
            data.append(Data(repeating: 0, count: 4 * 4 * 8))
            return data
        }
        try entry(padding: 0).write(to: folder.appendingPathComponent("short.linear"))
        try entry(padding: LinearDiskCache.maxHeaderBytes).write(to: folder.appendingPathComponent("long.linear"))
        #expect(cache.load("short", pool: gpu.texturePool) != nil)
        #expect(cache.load("long", pool: gpu.texturePool) == nil)
    }

    /// A frame whose header would be past `maxHeaderBytes` is not written, since no load would read it, and holds no room
    /// for a write; a frame with a short header beside it is written.
    @Test func aHeaderPastTheLimitIsNotStored() throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let gpu = try GPU(maxIdlePoolBytes: 64 << 20)
        let cache = LinearDiskCache(folder: folder)
        cache.flush()
        let texture = try Self.frame(gpu, side: 16, value: 5).image
        let long = LinearFrame(image: texture, decoderVersion: String(repeating: "9", count: LinearDiskCache.maxHeaderBytes), scale: 1)
        cache.store(long, key: "long")
        cache.store(try Self.frame(gpu, side: 16, value: 5), key: "short")
        cache.flush()
        #expect(!FileManager.default.fileExists(atPath: folder.appendingPathComponent("long.linear").path))
        #expect(cache.pendingBytes == 0)
        let kept = try #require(cache.load("short", pool: gpu.texturePool))
        #expect(Self.firstTexel(kept) == 5)
    }

    /// A key stored twice keeps its later picture, so a later frame whose header cannot be written leaves no earlier entry
    /// under its key: a load misses rather than reading the earlier frame. The removal is queued in the key's turn, after a
    /// write stored before it and before one stored after it.
    @Test func aHeaderPastTheLimitRemovesTheKeysEarlierEntry() throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let gpu = try GPU(maxIdlePoolBytes: 64 << 20)
        let cache = LinearDiskCache(folder: folder)
        cache.flush()
        let long = LinearFrame(image: try Self.frame(gpu, side: 16, value: 6).image,
                               decoderVersion: String(repeating: "9", count: LinearDiskCache.maxHeaderBytes), scale: 1)

        cache.store(try Self.frame(gpu, side: 16, value: 5), key: "replaced")
        cache.flush()
        #expect(cache.load("replaced", pool: gpu.texturePool) != nil)
        cache.store(long, key: "replaced")
        cache.flush()
        #expect(cache.load("replaced", pool: gpu.texturePool) == nil, "the earlier frame was kept under the key")

        // Stored back to back: the removal waits for the short write before it, and the short write after it is kept.
        cache.store(try Self.frame(gpu, side: 16, value: 7), key: "inTurn")
        cache.store(long, key: "inTurn")
        cache.flush()
        #expect(cache.load("inTurn", pool: gpu.texturePool) == nil)
        cache.store(long, key: "inTurn")
        cache.store(try Self.frame(gpu, side: 16, value: 8), key: "inTurn")
        cache.flush()
        let kept = try #require(cache.load("inTurn", pool: gpu.texturePool))
        #expect(Self.firstTexel(kept) == 8)
        #expect(cache.pendingBytes == 0)
    }

    /// A key names one file in the cache's folder. One with a separator would lead out of it, so nothing is read, written or
    /// removed for it: an entry beside the folder is neither loaded, written over, nor removed by a frame that cannot be written.
    @Test func aKeyThatLeadsOutOfTheFolderIsRefused() throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("cache", isDirectory: true)
        let gpu = try GPU(maxIdlePoolBytes: 64 << 20)
        let cache = LinearDiskCache(folder: folder)
        cache.flush()
        cache.store(try Self.frame(gpu, side: 16, value: 5), key: "inside")
        cache.flush()
        // A whole entry beside the folder, as another cache's would be.
        let outside = root.appendingPathComponent("outside.linear")
        try FileManager.default.copyItem(at: folder.appendingPathComponent("inside.linear"), to: outside)
        let entry = try Data(contentsOf: outside)

        #expect(cache.load("../outside", pool: gpu.texturePool) == nil)
        cache.store(try Self.frame(gpu, side: 16, value: 9), key: "../outside")
        cache.store(try Self.frame(gpu, side: 16, value: 9), key: "../written")
        cache.flush()
        #expect(try Data(contentsOf: outside) == entry)
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("written.linear").path))
        let long = LinearFrame(image: try Self.frame(gpu, side: 16, value: 6).image,
                               decoderVersion: String(repeating: "9", count: LinearDiskCache.maxHeaderBytes), scale: 1)
        cache.store(long, key: "../outside")
        cache.flush()
        #expect(try Data(contentsOf: outside) == entry, "a frame that could not be written removed an entry outside the folder")
        #expect(cache.pendingBytes == 0)
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).sorted() == ["cache", "outside.linear"])
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["inside.linear"])

        // The keys the cache makes are entry names; a separator, a NUL or nothing at all is not.
        #expect(LinearDiskCache.isEntryName(LinearDiskCache.key(sha256: String(repeating: "a", count: 64), longSide: 960, decoderVersion: "9")))
        for key in ["", "a/b", "/a", "..", "../a", "a\0", "a\0/../b"] {
            #expect(!LinearDiskCache.isEntryName(key), "\(key.debugDescription)")
            #expect(cache.load(key, pool: gpu.texturePool) == nil)
        }
        #expect(cache.load("inside", pool: gpu.texturePool) != nil)
    }
}

/// Set once by a trim's hook and read after the trim returns.
private final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var isSet = false
    func set() { lock.withLock { isSet = true } }
    var value: Bool { lock.withLock { isSet } }
}

/// Hands out its numbers in order, then numbers past them, and counts how many were taken.
private final class Numbers: @unchecked Sendable {
    private let lock = NSLock()
    private let numbers: [UInt64]
    private var count = 0
    init(_ numbers: [UInt64]) { self.numbers = numbers }
    func next() -> UInt64 {
        lock.withLock {
            defer { count += 1 }
            return count < numbers.count ? numbers[count] : 1_000 + UInt64(count)
        }
    }
    var taken: Int { lock.withLock { count } }
}

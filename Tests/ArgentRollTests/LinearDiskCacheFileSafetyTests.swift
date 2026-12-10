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
        let folderPath = folder.path
        cache.trimScanned = {
            cache.store(again.value, key: "older")
            // Until the write has replaced the entry, or has written its file and waited a while to rename it.
            let deadline = ContinuousClock.now + .seconds(10)
            var written: ContinuousClock.Instant?
            while ContinuousClock.now < deadline {
                if let now = Self.inode(olderPath), now != scannedInode { return }
                let names = (try? FileManager.default.contentsOfDirectory(atPath: folderPath)) ?? []
                let full = names.contains { name in
                    guard name.hasPrefix(".older.linear.tmp-") else { return false }
                    let size = (try? FileManager.default.attributesOfItem(atPath: folderPath + "/" + name)[.size] as? Int) ?? 0
                    return size == entryBytes
                }
                if full {
                    if let written {
                        if ContinuousClock.now - written > .milliseconds(200) { return }
                    } else {
                        written = .now
                    }
                }
                usleep(2_000)
            }
        }
        cache.trim()
        cache.trimScanned = nil
        cache.flush()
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
        // The next names the cache's writes take; other suites' writes may take some first.
        let next = LinearDiskCache.tempCounter.load(ordering: .relaxed)
        for seq in (next + 1)...(next + 16) {
            let name = folder.appendingPathComponent(".linked.linear.tmp-\(getpid())-\(seq)").path
            #expect(link(victim.path, name) == 0)
        }
        cache.store(try Self.frame(gpu, side: 16, value: 7), key: "linked")
        cache.flush()
        #expect(try Data(contentsOf: victim) == contents)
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
}

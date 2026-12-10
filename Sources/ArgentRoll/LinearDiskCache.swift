import ArgentCore
import CryptoKit
import Darwin
import Foundation
import Metal
import Synchronization

/// The contact sheet's scene-linear decodes kept on disk, so a roll opened again renders from
/// files instead of decoding every raw again: 0.7 ms to read one into a texture against about
/// 160 ms to decode it (measured, docs/M2-shell.md section 8).
///
/// Each entry is one file in Caches named by its key: the raw's content (the SHA-256 of the whole
/// raw, `SourceDigests`, so a raw changed anywhere, even at the same size, is a miss), the decode pins' version, the decoder that made it (RAW 8, RAW 9
/// or the in-house one, `DecoderChoices`, so a frame from one is never read back for another), the
/// preview size, the macOS build, since an update may change what Apple's decoder returns, and the entries' own
/// `version`. The pixels are the
/// half-float texture as it is, 4.7 MB at 960 by 640; LZFSE saved a third for 560 ms a frame.
/// Least recently used entries go first once the folder passes `limitBytes`.
public final class LinearDiskCache: @unchecked Sendable {
    public let folder: URL
    private let folderPath: String
    public let limitBytes: Int
    private static let magicBytes: [UInt8] = Array("ARGENT-LINEAR-1\n".utf8)
    private static let magicLength = 16
    private static let osVersion = ProcessInfo.processInfo.operatingSystemVersionString
    private static let tempCounter = Atomic<UInt64>(0)
    private static let processPID = getpid()
    private let lock = NSLock()
    /// Held by a trim from its scan to its last deletion and by each write's rename, so a trim never deletes an entry written
    /// over since it read the entry's size and time: one queue wrote and trimmed, and a write ran wholly before or after a trim.
    private let renameLock = NSLock()
    /// Called by a trim between its scan and its deletions, holding `renameLock`, for tests.
    var trimScanned: (@Sendable () -> Void)?
    /// The numbers a write's temporary files are named by, in place of `tempCounter`, for tests; read when an entry is stored.
    var temporaryNumber: (@Sendable () -> UInt64)?
    /// Called by a write once its temporary file is written and closed, before it takes `renameLock` to rename it, for tests;
    /// read when an entry is stored.
    var temporaryWritten: (@Sendable () -> Void)?
    private let pending = NSCondition()
    private var pendingByteCount = 0
    private var nextWriteID: UInt64 = 0
    private struct PendingWrite {
        let id: UInt64
        let operation: DispatchWorkItem
        var hasWaiter = false
    }
    private var pendingWrites: [PendingWrite] = []
    private let pendingLimitBytes: Int
    private let write: @Sendable (Data, URL) throws -> Void
    private let usesConcurrentWrites: Bool

    /// Bytes reserved by copies and writes not yet finished.
    var pendingBytes: Int { pending.withLock { pendingByteCount } }
    private var storesSinceTrim = 0
    private let writeQueue = DispatchQueue(label: "Argent linear previews: disk", qos: .utility)
    /// Writes a few at a time, each lane one after another, so a write waiting its turn holds no thread.
    private let writeLanes = (0..<4).map { DispatchQueue(label: "Argent linear previews: disk io \($0)", qos: .utility) }
    private let writeGroup = DispatchGroup()

    private struct Header: Codable {
        var width: Int
        var height: Int
        var scale: Float
        var decoderVersion: String
        var pins: DecodePins?
        var readback: DecodeReadback?
        /// The picture's full size. An entry written before it was recorded has neither, and is read as before: its frame takes its own
        /// size for a mask's field, which at the sheet's size has the picture's aspect.
        var pictureWidth: Int?
        var pictureHeight: Int?
    }

    /// The longest header `load` reads, and `store` writes. A header is the frame's sizes and scale, its decoder's version and
    /// its `DecodePins` and `DecodeReadback`: numbers and short names the decoder sets, a few hundred bytes. A longer one read
    /// is a damaged or foreign file, a miss rather than allocated for; a longer one stored is not written, since no load
    /// would read it, and removes the key's earlier entry, since the key's picture is now the one not written.
    static let maxHeaderBytes = 64 << 10

    /// At most 64 MiB of pending payloads by default: about thirteen 960 by 640 frames.
    public convenience init(folder: URL = LinearDiskCache.defaultFolder, limitBytes: Int = 3 << 30,
                            pendingLimitBytes: Int = 64 << 20) {
        self.init(folder: folder, limitBytes: limitBytes, pendingLimitBytes: pendingLimitBytes,
                  usesConcurrentWrites: true, write: Self.atomicWrite)
    }

    convenience init(folder: URL, limitBytes: Int = 3 << 30, pendingLimitBytes: Int = 64 << 20,
                     write: @escaping @Sendable (Data, URL) throws -> Void) {
        self.init(folder: folder, limitBytes: limitBytes, pendingLimitBytes: pendingLimitBytes,
                  usesConcurrentWrites: false, write: write)
    }

    private init(folder: URL, limitBytes: Int, pendingLimitBytes: Int, usesConcurrentWrites: Bool,
                 write: @escaping @Sendable (Data, URL) throws -> Void) {
        self.folder = folder
        let path = folder.path
        self.folderPath = path.hasSuffix("/") ? String(path.dropLast()) : path
        self.limitBytes = limitBytes
        self.pendingLimitBytes = max(0, pendingLimitBytes)
        self.usesConcurrentWrites = usesConcurrentWrites
        self.write = write
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        writeQueue.async { [self] in performTrim() }
    }

    private static func atomicWrite(_ data: Data, to url: URL) throws {
        try atomicWrite(data, toPath: url.path, renameLock: nil)
    }

    /// Writes `data` to a temporary file of its own beside `destPath` and renames it there, holding `renameLock` for the rename.
    /// The temporary file is always made new (`O_EXCL`), as `Data.write(to:options: .atomic)` made it: a name left by a process
    /// that ended, or a link someone put there, is passed over for the next, never truncated or written through.
    /// `temporaryNumber` and `temporaryWritten` are the cache's hooks for tests, `nil` in the app.
    private static func atomicWrite(_ data: Data, toPath destPath: String, renameLock: NSLock?,
                                    temporaryNumber: (@Sendable () -> UInt64)? = nil,
                                    temporaryWritten: (@Sendable () -> Void)? = nil) throws {
        var tmpPath = ""
        var fd: Int32 = -1
        for _ in 0..<64 {
            let seq = temporaryNumber?() ?? tempCounter.wrappingAdd(1, ordering: .relaxed).newValue
            if let slash = destPath.lastIndex(of: "/") {
                let dir = destPath[...slash]
                let name = destPath[destPath.index(after: slash)...]
                tmpPath = "\(dir).\(name).tmp-\(processPID)-\(seq)"
            } else {
                tmpPath = ".\(destPath).tmp-\(processPID)-\(seq)"
            }
            fd = open(tmpPath, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o644)
            if fd >= 0 || errno != EEXIST { break }
        }
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let writeError: Int32 = data.withUnsafeBytes { bytes in
            guard let base = bytes.baseAddress else { return 0 }
            var written = 0
            while written < bytes.count {
                let n = Darwin.write(fd, base + written, bytes.count - written)
                if n < 0 {
                    if errno == EINTR { continue }
                    return errno
                }
                if n == 0 { return EIO }
                written += n
            }
            return 0
        }
        let closeResult = close(fd)
        if writeError != 0 || closeResult != 0 {
            let code = writeError != 0 ? writeError : errno
            unlink(tmpPath)
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
        temporaryWritten?()
        renameLock?.lock()
        let renamed = rename(tmpPath, destPath)
        let renameError = errno
        renameLock?.unlock()
        if renamed != 0 {
            let code = renameError
            unlink(tmpPath)
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
    }

    /// Caches/Argent/Linear Previews, inside the app's container when sandboxed; a test process may not
    /// use it (`Caches`).
    public static var defaultFolder: URL {
        Caches.folder.appendingPathComponent("Linear Previews", isDirectory: true)
    }

    /// The key for `raw` decoded to `longSide` pixels with today's pins by the decoder whose
    /// version is `decoderVersion`; `nil` if the raw cannot be read whole. Reads the raw whole
    /// unless `digests` knows its version.
    public static func key(for raw: URL, longSide: Int, decoderVersion: String, lensCorrection: Bool = true, digests: SourceDigests = .shared) -> String? {
        guard let content = try? digests.digest(of: raw) else { return nil }
        return key(sha256: content.sha256, longSide: longSide, decoderVersion: decoderVersion, lensCorrection: lensCorrection)
    }

    /// The entries' version, in every key. 2 since 2026-10-29: before it, RAW 9 decodes made two at once
    /// could keep a tile of RAW 9's network black or garbled (`AppleRawDecoder`), as 36 of the 83 RAW 9
    /// entries in the owner's cache did, so no entry written before it is read (docs/decoder.md section 18).
    public static let version = "2"

    /// The key for a raw whose SHA-256 is `sha256`, as `key(for:longSide:decoderVersion:digests:)`.
    ///
    /// A merged frame's decode is kept under its merge document's SHA-256, which names each member by its own SHA-256, its
    /// measured stops and fit and the base (`MergeDocument`), so the document's content is the merge's input whole; `mergeLaw`,
    /// the merge's law version (`BracketMerge.lawVersion`), keys how it was merged, and `decoderVersion` is its base's. A raw's
    /// key, without `mergeLaw`, is as it was, and no merged decode can be read for a raw: the two hash different files, and a
    /// merged key holds a part no raw's does.
    public static func key(sha256: String, longSide: Int, decoderVersion: String, lensCorrection: Bool = true,
                           mergeLaw: Int? = nil) -> String {
        var hash = SHA256()
        let context = "\(version)|\(sha256)|\(DecodePins.currentVersion)|\(decoderVersion)|\(longSide)|"
            + osVersion + (lensCorrection ? "" : "|decoder-lens-off")
            + (mergeLaw.map { "|merge-law-\($0)" } ?? "")
        let hashed = context.utf8.withContiguousStorageIfAvailable { bytes -> Bool in
            hash.update(bufferPointer: UnsafeRawBufferPointer(bytes))
            return true
        } ?? false
        if !hashed { hash.update(data: Data(context.utf8)) }
        return hash.finalize().hexString
    }

    /// Whether `key` names one entry in the folder: a file name of its own, with no separator to lead out of the folder and no
    /// NUL to end the path early. The keys this cache makes are SHA-256 hex (the `key` functions above), which every caller
    /// in the app passes; `load` and `store` make no path of anything else: a key that is not a name is a miss, and is not stored.
    static func isEntryName(_ key: String) -> Bool {
        !key.isEmpty && key != "." && key != ".." && !key.utf8.contains { $0 == UInt8(ascii: "/") || $0 == 0 }
    }

    private func file(_ key: String) -> URL { folder.appendingPathComponent(key).appendingPathExtension("linear") }
    private func filePath(_ key: String) -> String { "\(folderPath)/\(key).linear" }

    private static func preadAll(_ fd: Int32, into dst: UnsafeMutableRawPointer, count: Int, offset: Int) -> Bool {
        var got = 0
        while got < count {
            let n = pread(fd, dst + got, count - got, off_t(offset + got))
            if n < 0 {
                if errno == EINTR { continue }
                return false
            }
            if n == 0 { return false }
            got += n
        }
        return true
    }

    /// The entry for `key` in a texture from `pool`, or `nil` if there is none, it cannot be
    /// read, or `key` is not an entry's name. A hit counts as a use for eviction.
    public func load(_ key: String, pool: TexturePool) -> LinearFrame? {
        guard Self.isEntryName(key) else { return nil }
        let path = filePath(key)
        let fd = open(path, O_RDONLY)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
        let fileSize = Int(info.st_size)
        guard fileSize > Self.magicLength + 4 else { return nil }

        let prefixCap = min(fileSize, 4096)
        return withUnsafeTemporaryAllocation(of: UInt8.self, capacity: prefixCap) { prefixSlice -> LinearFrame? in
            let prefixBuf = UnsafeMutableRawPointer(prefixSlice.baseAddress!)
            guard Self.preadAll(fd, into: prefixBuf, count: prefixCap, offset: 0) else { return nil }

            let magicMatches = Self.magicBytes.withUnsafeBytes { expected in
                memcmp(prefixBuf, expected.baseAddress!, Self.magicLength) == 0
            }
            guard magicMatches else { return nil }

            var offset = Self.magicLength
            let length = Int(UInt32(littleEndian: prefixBuf.loadUnaligned(fromByteOffset: offset, as: UInt32.self)))
            offset += 4
            guard length <= Self.maxHeaderBytes, length <= fileSize - offset else { return nil }

            let header: Header
            if offset + length <= prefixCap {
                let jsonData = Data(bytesNoCopy: prefixBuf + offset, count: length, deallocator: .none)
                guard let decoded = try? JSONDecoder().decode(Header.self, from: jsonData) else { return nil }
                header = decoded
            } else {
                let jsonBuf = UnsafeMutableRawPointer.allocate(byteCount: length, alignment: 16)
                defer { jsonBuf.deallocate() }
                guard Self.preadAll(fd, into: jsonBuf, count: length, offset: offset),
                      let decoded = try? JSONDecoder().decode(Header.self, from: Data(bytesNoCopy: jsonBuf, count: length, deallocator: .none))
                else { return nil }
                header = decoded
            }
            offset += length

            guard header.width > 0, header.height > 0, header.scale.isFinite, header.scale > 0 else { return nil }
            // Grain reconstructs the develop's long side from a reduced frame's scale.
            let longSide = max(header.width, header.height)
            guard header.scale >= 1 || Int(exactly: (Float(longSide) / header.scale).rounded()) != nil else { return nil }
            let rowBytes = header.width.multipliedReportingOverflow(by: 8)
            let pixelBytes = rowBytes.partialValue.multipliedReportingOverflow(by: header.height)
            guard !rowBytes.overflow, !pixelBytes.overflow, fileSize - offset == pixelBytes.partialValue,
                  let texture = try? pool.acquire(width: header.width, height: header.height)
            else { return nil }

            let stride = rowBytes.partialValue
            let totalPixels = pixelBytes.partialValue
            let width = header.width, height = header.height
            let mtlTexture = texture.texture
            if offset + totalPixels <= prefixCap {
                mtlTexture.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0,
                                   withBytes: prefixBuf + offset, bytesPerRow: stride)
            } else if height >= 256 && totalPixels >= 524_288 {
                let stripHeight = 128
                let strips = (height + stripHeight - 1) / stripHeight
                let failed = Atomic<Bool>(false)
                let pixelBaseOffset = offset
                let texBox = UncheckedSendable(mtlTexture)
                DispatchQueue.concurrentPerform(iterations: strips) { strip in
                    guard !failed.load(ordering: .relaxed) else { return }
                    let y0 = strip * stripHeight
                    let sh = min(stripHeight, height - y0)
                    let len = sh * stride
                    let buf = UnsafeMutableRawPointer.allocate(byteCount: len, alignment: 64)
                    defer { buf.deallocate() }
                    guard Self.preadAll(fd, into: buf, count: len, offset: pixelBaseOffset + y0 * stride) else {
                        failed.store(true, ordering: .relaxed)
                        return
                    }
                    texBox.value.replace(region: MTLRegionMake2D(0, y0, width, sh), mipmapLevel: 0,
                                         withBytes: buf, bytesPerRow: stride)
                }
                if failed.load(ordering: .relaxed) { return nil }
            } else {
                let buf = UnsafeMutableRawPointer.allocate(byteCount: totalPixels, alignment: 64)
                defer { buf.deallocate() }
                guard Self.preadAll(fd, into: buf, count: totalPixels, offset: offset) else { return nil }
                mtlTexture.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0,
                                   withBytes: buf, bytesPerRow: stride)
            }

            writeQueue.async {
                _ = utimensat(AT_FDCWD, path, nil, 0)
            }
            let picture = header.pictureWidth.flatMap { width in header.pictureHeight.flatMap { try? MaskSpace(width: width, height: $0) } }
            return LinearFrame(image: texture, decoderVersion: header.decoderVersion, scale: header.scale,
                               pins: header.pins, readback: header.readback, picture: picture)
        }
    }

    /// Waits for room, copies `frame` out of its texture, and writes it in the background. Nothing is stored under a key
    /// that is not an entry's name (`isEntryName`).
    public func store(_ frame: LinearFrame, key: String) {
        // Before anything is written or removed for it: the key's path would not be in the folder.
        guard Self.isEntryName(key) else { return }
        let header = Header(width: frame.width, height: frame.height, scale: frame.scale,
                            decoderVersion: frame.decoderVersion, pins: frame.pins, readback: frame.readback,
                            pictureWidth: frame.picture?.width, pictureHeight: frame.picture?.height)
        guard let json = try? JSONEncoder().encode(header), json.count <= Self.maxHeaderBytes else {
            // The frame cannot be written, so the key's earlier entry, if any, is not its picture: removed in the key's turn.
            remove(key)
            return
        }
        let width = frame.width, height = frame.height
        let rowBytes = width * 8
        let pixelBytes = rowBytes * height
        let start = Self.magicLength + 4 + json.count
        let payloadBytes = start + pixelBytes
        pending.lock()
        while pendingByteCount > 0 && payloadBytes > pendingLimitBytes - pendingByteCount {
            if let write = pendingWrites.first, !write.hasWaiter {
                pendingWrites[0].hasWaiter = true
                pending.unlock()
                // A work-item wait donates the blocked producer's priority to the writer.
                write.operation.wait()
                pending.lock()
            } else {
                pending.wait()
            }
        }
        pendingByteCount += payloadBytes
        nextWriteID &+= 1
        let writeID = nextWriteID
        pending.unlock()

        guard let raw = malloc(payloadBytes) else {
            pending.lock()
            pendingByteCount -= payloadBytes
            pending.broadcast()
            pending.unlock()
            return
        }
        _ = Self.magicBytes.withUnsafeBytes { memcpy(raw, $0.baseAddress!, Self.magicLength) }
        var jsonLenLE = UInt32(json.count).littleEndian
        memcpy(raw + Self.magicLength, &jsonLenLE, 4)
        json.withUnsafeBytes { bytes in
            if let base = bytes.baseAddress, !bytes.isEmpty {
                memcpy(raw + Self.magicLength + 4, base, bytes.count)
            }
        }
        let mtlTexture = frame.texture
        if height >= 256 && pixelBytes >= 524_288 {
            let stripHeight = 128
            let strips = (height + stripHeight - 1) / stripHeight
            let pixelAddr = UInt(bitPattern: raw + start)
            let texBox = UncheckedSendable(mtlTexture)
            DispatchQueue.concurrentPerform(iterations: strips) { strip in
                let y0 = strip * stripHeight
                let sh = min(stripHeight, height - y0)
                let dst = UnsafeMutableRawPointer(bitPattern: pixelAddr + UInt(y0 * rowBytes))!
                texBox.value.getBytes(dst, bytesPerRow: rowBytes,
                                      from: MTLRegionMake2D(0, y0, width, sh), mipmapLevel: 0)
            }
        } else {
            mtlTexture.getBytes(raw + start, bytesPerRow: rowBytes,
                                from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
        }
        let payload = Data(bytesNoCopy: raw, count: payloadBytes, deallocator: .free)
        let destPath = usesConcurrentWrites ? filePath(key) : ""
        let destURL = usesConcurrentWrites ? nil : file(key)
        let temporaryNumber = temporaryNumber, temporaryWritten = temporaryWritten
        writeGroup.enter()
        let operation = DispatchWorkItem { [self] in
            defer {
                pending.lock()
                pendingByteCount -= payloadBytes
                if let index = pendingWrites.firstIndex(where: { $0.id == writeID }) {
                    pendingWrites.remove(at: index)
                }
                pending.broadcast()
                pending.unlock()
                writeGroup.leave()
            }
            if usesConcurrentWrites {
                try? Self.atomicWrite(payload, toPath: destPath, renameLock: renameLock,
                                      temporaryNumber: temporaryNumber, temporaryWritten: temporaryWritten)
            } else if let destURL {
                try? write(payload, destURL)
            }
            let due = lock.withLock {
                storesSinceTrim += 1
                guard storesSinceTrim >= 32 else { return false }
                storesSinceTrim = 0
                return true
            }
            if due {
                if usesConcurrentWrites {
                    writeQueue.async { [self] in performTrim() }
                } else {
                    performTrim()
                }
            }
        }
        pending.lock()
        pendingWrites.append(PendingWrite(id: writeID, operation: operation))
        if usesConcurrentWrites {
            lane(for: key).async(execute: operation)
        } else {
            writeQueue.async(execute: operation)
        }
        pending.broadcast()
        pending.unlock()
    }

    /// Removes `key`'s entry where its writes are queued, so the removal lands after each write of `key` stored before it and
    /// before each stored after, and `flush` waits for it. It holds `renameLock` as a write's rename does, so a trim's scan
    /// never counts an entry removed before its deletions.
    private func remove(_ key: String) {
        let path = filePath(key)
        writeGroup.enter()
        let operation = DispatchWorkItem { [self] in
            defer { writeGroup.leave() }
            renameLock.withLock { _ = unlink(path) }
        }
        if usesConcurrentWrites {
            lane(for: key).async(execute: operation)
        } else {
            writeQueue.async(execute: operation)
        }
    }

    /// The lane `key`'s writes take: always the same one, so a key stored twice is written in the order it was stored, as
    /// one queue wrote every entry, and its later picture is the one kept. Keys are SHA-256 hex, so they spread over the lanes.
    private func lane(for key: String) -> DispatchQueue {
        var hash: UInt32 = 2_166_136_261
        for byte in key.utf8 { hash = (hash ^ UInt32(byte)) &* 16_777_619 }
        return writeLanes[Int(hash % UInt32(writeLanes.count))]
    }

    /// Waits for the writes queued so far, for tests.
    public func flush() {
        if usesConcurrentWrites {
            for lane in writeLanes { lane.sync {} }
        }
        writeGroup.wait()
        writeQueue.sync {}
    }

    /// Deletes the least recently used entries until the folder is under `limitBytes`.
    public func trim() {
        writeQueue.sync { performTrim() }
    }

    private func performTrim() {
        renameLock.lock()
        defer { renameLock.unlock() }
        guard let dir = opendir(folderPath) else { return }
        defer { closedir(dir) }
        let dirFD = dirfd(dir)
        var entries: [(name: String, size: Int, mtimeSec: Int, mtimeNsec: Int)] = []
        var total = 0
        while let entryPtr = readdir(dir) {
            let entry = entryPtr.pointee
            let len = Int(entry.d_namlen)
            guard len > 7 else { continue } // ".linear"
            var dName = entry.d_name
            withUnsafePointer(to: &dName) { tuplePtr in
                tuplePtr.withMemoryRebound(to: CChar.self, capacity: len + 1) { p in
                    // Check ".linear" suffix
                    guard p[len - 7] == 46 && p[len - 6] == 108 && p[len - 5] == 105 && p[len - 4] == 110
                            && p[len - 3] == 101 && p[len - 2] == 97 && p[len - 1] == 114 else { return }
                    var st = stat()
                    guard fstatat(dirFD, p, &st, AT_SYMLINK_NOFOLLOW) == 0 else { return }
                    let size = Int(st.st_size)
                    total += size
                    entries.append((String(cString: p), size, Int(st.st_mtimespec.tv_sec), Int(st.st_mtimespec.tv_nsec)))
                }
            }
        }
        trimScanned?()
        guard total > limitBytes else { return }
        entries.sort { ($0.mtimeSec, $0.mtimeNsec) < ($1.mtimeSec, $1.mtimeNsec) }
        for item in entries where total > limitBytes {
            _ = unlinkat(dirFD, item.name, 0)
            total -= item.size
        }
    }

    /// Empties the cache.
    public func removeAll() {
        writeGroup.wait()
        writeQueue.sync {
            for url in (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [] {
                try? FileManager.default.removeItem(at: url)
            }
        }
    }
}

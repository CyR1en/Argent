import ArgentCore
import CryptoKit
import Darwin
import Foundation
import Synchronization

/// On a network share the status time is the contents' time (`ChangeTimes`): there a file mapped into
/// memory, as Apple's decoder and Quick Look map one, can have its status time moved without a byte of
/// it changing, so a raw changed only in status, or written over with its time put back, is not seen.
public struct SourceStamp: Sendable, Hashable, Codable {
    public var device: Int32
    public var inode: UInt64
    public var size: Int64
    public var modified: Int64
    public var changed: Int64

    init?(_ info: stat, keepsChangeTime: Bool) {
        func nanoseconds(_ time: timespec) -> Int64? {
            Int64(exactly: Int128(time.tv_sec) * 1_000_000_000 + Int128(time.tv_nsec))
        }
        guard let modified = nanoseconds(info.st_mtimespec),
              let changed = keepsChangeTime ? nanoseconds(info.st_ctimespec) : modified else { return nil }
        device = info.st_dev
        inode = info.st_ino
        size = info.st_size
        self.modified = modified
        self.changed = changed
    }

    public static func of(_ url: URL) -> SourceStamp? {
        guard url.isFileURL else { return nil }
        let path = url.path
        var info = stat()
        guard stat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
        return SourceStamp(info, path: path)
    }

    init?(_ info: stat, path: String) {
        self.init(info, keepsChangeTime: ChangeTimes.shared.kept(on: info.st_dev) { statfs(path, &$0) })
    }

    static func of(descriptor: Int32) -> SourceStamp? {
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
        return SourceStamp(info, keepsChangeTime: ChangeTimes.shared.kept(on: info.st_dev) { fstatfs(descriptor, &$0) })
    }

    public var key: String { "\(device):\(inode):\(size):\(modified):\(changed)" }

    /// Whether `other`, a stamp of the file at the same path, is this version of it, the volume
    /// perhaps mounted again between them: a network share's device number is given again at each
    /// mount, and at one path the inode, size and times say the rest.
    public func isSameVersion(atSamePathAs other: SourceStamp) -> Bool {
        isSameFile(atSamePathAs: other) && changed == other.changed
    }

    public func isSameFile(atSamePathAs other: SourceStamp) -> Bool {
        inode == other.inode && size == other.size && modified == other.modified
    }

    public static func isMissing(_ url: URL) -> Bool {
        var info = stat()
        return stat(url.path, &info) != 0 && (errno == ENOENT || errno == ENOTDIR)
    }
}

/// Which volumes' status times say a file changed, by device: a local volume's do; a network share's
/// need not. On an SMB share (Samba on ZimaOS, measured 2026-10-09) mapping a file into memory moves
/// its status time, even with no page of it read, while reading it moves only its access time; so a
/// develop's own decode, through Apple's decoder, made every raw there one that changed while it was
/// developed (docs/M2-shell.md section 6). Read once per device, since `statfs` costs 59 us on that
/// share against 5 us for `stat`; a device is a new number at each mount.
final class ChangeTimes: @unchecked Sendable {
    static let shared = ChangeTimes()
    private let lock = NSLock()
    private var local: [Int32: Bool] = [:]

    func kept(on device: Int32, read: (inout statfs) -> Int32) -> Bool {
        if let known = lock.withLock({ local[device] }) { return known }
        var volume = statfs()
        guard read(&volume) == 0 else { return true }
        let isLocal = volume.f_flags & UInt32(MNT_LOCAL) != 0
        lock.withLock { local[device] = isLocal }
        return isLocal
    }
}

public struct FrameMeasurement: Sendable, Equatable {
    public var analysis: ExposureAnalysis
    public var source: SourceStamp

    public init(analysis: ExposureAnalysis, source: SourceStamp) {
        self.analysis = analysis
        self.source = source
    }
}

public final class SourceDigests: @unchecked Sendable {
    public static let shared = SourceDigests()

    public enum Failure: Error, Equatable, CustomStringConvertible, LocalizedError {
        case unreadable(String)
        case incomplete(expected: Int64, read: Int64)
        case changedWhileRead
        case stopped

        public var description: String {
            switch self {
            case .unreadable(let reason): return "the raw could not be read: \(reason)"
            case .incomplete(let expected, let read): return "\(read) bytes of the raw read where it had \(expected)"
            case .changedWhileRead: return "the raw changed while it was read"
            case .stopped: return "stopped"
            }
        }

        public var errorDescription: String? { description }
    }

    public struct Verified: Sendable, Equatable {
        public var sha256: String
        public var source: SourceStamp
    }

    private struct Entry: Codable {
        var sha256: String
        var used: Double
    }

    private struct Saved: Codable {
        var version: Int
        var entries: [String: Entry]
    }

    public let limit: Int
    private let lock = NSLock()
    private var entries: [String: Entry] = [:]
    private var file: URL?
    private var isDirty = false
    private var isSaveDue = false
    private var reads = 0
    private let saveQueue = DispatchQueue(label: "Argent source digests: disk", qos: .utility)
    let settleNanoseconds: Int64

    public init(limit: Int = 20_000, settle: Double = 2) {
        self.limit = max(1, limit)
        settleNanoseconds = Int64(settle * 1e9)
    }

    public static var defaultFile: URL {
        Caches.folder.appendingPathComponent("Source Digests.json")
    }

    public func persist(to file: URL) {
        let saved = (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode(Saved.self, from: $0) }
        lock.withLock {
            self.file = file
            if let saved, saved.version == 1 { entries.merge(saved.entries) { mine, _ in mine } }
        }
    }

    public var readCount: Int { lock.withLock { reads } }

    public func known(_ url: URL) -> Verified? {
        guard url.isFileURL, let source = SourceStamp.of(url) else { return nil }
        let key = Self.key(source, url)
        return lock.withLock {
            guard var entry = entries[key] else { return nil }
            entry.used = Date().timeIntervalSince1970
            entries[key] = entry
            return Verified(sha256: entry.sha256, source: source)
        }
    }

    public func digest(of url: URL, stopped: () -> Bool = { false }) throws -> Verified {
        if let known = known(url) { return known }
        let started = Int64(Date().timeIntervalSince1970 * 1e9)
        let verified = try Self.read(url, stopped: stopped)
        lock.withLock { reads += 1 }
        let settled = started - settleNanoseconds
        if verified.source.modified < settled, verified.source.changed < settled {
            keep(verified.sha256, under: Self.key(verified.source, url))
        }
        return verified
    }

    /// Read a megabyte at a time into one buffer of its own: `FileHandle` handed each chunk back autoreleased, and a worker
    /// thread drains its pool only when the whole check ends, so 10 raws held about 480 MB that way (measured, 2026-10-18).
    public static func read(_ url: URL, stopped: () -> Bool = { false }) throws -> Verified {
        // Only a file URL names a file: `path` of another scheme's URL would be read as a local path, as
        // `FileHandle(forReadingFrom:)` read it too. The app never passes one.
        guard url.isFileURL else { throw Failure.unreadable("\(url.absoluteString) is not a file URL") }
        var code = EINVAL
        let fd: Int32 = url.withUnsafeFileSystemRepresentation { path in
            guard let path else { return -1 }
            let fd = open(path, O_RDONLY | O_CLOEXEC)
            if fd < 0 { code = errno }
            return fd
        }
        if fd < 0 {
            do { try FileHandle(forReadingFrom: url).close() } catch { throw Failure.unreadable(error.localizedDescription) }
            throw Failure.unreadable(String(cString: strerror(code)))
        }
        defer { close(fd) }
        guard let before = SourceStamp.of(descriptor: fd) else { throw Failure.unreadable("not a file") }
        let chunk = 1 << 20
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: chunk, alignment: 16_384)
        defer { buffer.deallocate() }
        var hash = SHA256()
        var count: Int64 = 0
        while true {
            if stopped() { throw Failure.stopped }
            let read = Darwin.read(fd, buffer, chunk)
            if read < 0 {
                let code = errno
                if code == EINTR { continue }
                throw Failure.unreadable(String(cString: strerror(code)))
            }
            if read == 0 { break }
            hash.update(bufferPointer: UnsafeRawBufferPointer(start: buffer, count: read))
            count += Int64(read)
        }
        guard count == before.size else { throw Failure.incomplete(expected: before.size, read: count) }
        guard SourceStamp.of(descriptor: fd) == before, SourceStamp.of(url) == before else {
            throw Failure.changedWhileRead
        }
        return Verified(sha256: hash.finalize().hexString, source: before)
    }

    public func flush() {
        saveQueue.sync { save() }
    }

    public func removeAll() {
        lock.withLock {
            entries.removeAll()
            isDirty = true
        }
        flush()
    }

    /// `volumeName(of:)` by device, each for `volumeNameLifetime` only: a roll opening asks for every frame's at once, and asking the
    /// volume costs tens of microseconds each time, but a device number is given again at the next mount, so a name is never kept
    /// for longer than it takes to unmount one volume and mount another.
    private static let volumeNames = Mutex<[Int32: (name: String?, until: UInt64)]>([:])
    private static let volumeNameLifetime: UInt64 = 1_000_000_000

    private static func cachedVolumeName(for device: Int32, url: URL) -> String? {
        let now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        if let known = volumeNames.withLock({ $0[device] }), now < known.until { return known.name }
        let name = volumeName(of: url)
        volumeNames.withLock { names in
            if names.count > 64 { names = names.filter { now < $0.value.until } }
            names[device] = (name, now + volumeNameLifetime)
        }
        return name
    }

    /// The key a digest is kept under: the file's stamp, with the volume named by `volumeName(of:)`
    /// where it can be, since a volume's device number is given again at each mount.
    private static func key(_ source: SourceStamp, _ url: URL) -> String {
        "\(cachedVolumeName(for: source.device, url: url) ?? "device-\(source.device)")|\(source.inode)|\(source.size)|\(source.modified)|\(source.changed)"
    }

    /// What names `url`'s volume from one mount to the next: its UUID, or for a network share, which
    /// has none, the address it is mounted from without the user, as smb://ZimaOS._smb._tcp.local/Shared.
    /// Mounted again, a share's files keep their numbers, sizes and times (measured on an SMB share,
    /// docs/M2-shell.md section 6), so an unchanged roll on it is not read whole again.
    static func volumeName(of url: URL) -> String? {
        let keys: Set<URLResourceKey> = [.volumeUUIDStringKey, .volumeURLForRemountingKey]
        let values = try? URL(fileURLWithPath: url.path).resourceValues(forKeys: keys)
        if let uuid = values?.volumeUUIDString { return uuid }
        guard let remote = values?.volumeURLForRemounting,
              var address = URLComponents(url: remote, resolvingAgainstBaseURL: false) else { return nil }
        address.user = nil
        address.password = nil
        return address.string
    }

    private func keep(_ sha256: String, under key: String) {
        let due = lock.withLock { () -> Bool in
            entries[key] = Entry(sha256: sha256, used: Date().timeIntervalSince1970)
            if entries.count > limit {
                let drop = max(1, entries.count - limit + limit / 10)
                for old in entries.sorted(by: { $0.value.used < $1.value.used }).prefix(drop) { entries[old.key] = nil }
            }
            isDirty = true
            guard file != nil, !isSaveDue else { return false }
            isSaveDue = true
            return true
        }
        if due { saveQueue.asyncAfter(deadline: .now() + 2) { [self] in save() } }
    }

    private func save() {
        let snapshot = lock.withLock { () -> (URL, [String: Entry])? in
            isSaveDue = false
            guard isDirty, let file else { return nil }
            isDirty = false
            return (file, entries)
        }
        guard let (file, entries) = snapshot,
              let data = try? JSONEncoder().encode(Saved(version: 1, entries: entries)) else { return }
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: file, options: .atomic)
    }
}

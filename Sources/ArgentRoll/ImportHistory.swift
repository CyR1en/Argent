import ArgentCore
import Darwin
import Foundation

/// A lightweight identity for a raw file, built without reading its full pixel data: its case-folded
/// file name, byte size, EXIF capture timestamp (to the millisecond), and camera model.
public struct ImportedFrameFingerprint: Sendable, Hashable, Codable {
    public var fileName: String
    public var byteSize: Int64
    /// Whole milliseconds since 1970 of `ARWFrameInfo.captureDate`, or `nil` when absent.
    public var captureDateMs: Int64?
    public var cameraModel: String

    public init(fileName: String, byteSize: Int64, captureDateMs: Int64?, cameraModel: String) {
        self.fileName = fileName.lowercased()
        self.byteSize = byteSize
        self.captureDateMs = captureDateMs
        self.cameraModel = cameraModel.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public init(fileName: String, byteSize: Int64, captureDate: Date?, cameraModel: String) {
        self.init(fileName: fileName, byteSize: byteSize,
                  captureDateMs: captureDate.map(Self.wholeMilliseconds),
                  cameraModel: cameraModel)
    }

    /// Reads the file's size via `stat` and pairs it with `info` (reading `ARWFrameInfo` when `info`
    /// is not supplied). Returns `nil` when `url` is not a regular readable file.
    public static func read(from url: URL, info: ARWFrameInfo? = nil) -> ImportedFrameFingerprint? {
        guard let size = regularFileSize(at: url) else { return nil }
        let frameInfo = info ?? (try? ARWFrameInfo.read(from: url))
        return ImportedFrameFingerprint(fileName: url.lastPathComponent, byteSize: size,
                                        captureDate: frameInfo?.captureDate,
                                        cameraModel: frameInfo?.model ?? "")
    }

    /// Whether `other` describes the same raw photo: identical name and size, matching non-nil
    /// capture timestamp, and compatible camera model when both record one. Undated raws are never
    /// matched by metadata alone so fixed-size uncompressed raws cannot collide.
    public func matches(_ other: ImportedFrameFingerprint) -> Bool {
        guard fileName == other.fileName, byteSize == other.byteSize else { return false }
        guard let date = captureDateMs, date == other.captureDateMs else { return false }
        if !cameraModel.isEmpty, !other.cameraModel.isEmpty,
           cameraModel.caseInsensitiveCompare(other.cameraModel) != .orderedSame {
            return false
        }
        return true
    }

    static func regularFileSize(at url: URL) -> Int64? {
        var info = stat()
        guard stat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
        return info.st_size
    }

    static func wholeMilliseconds(_ date: Date) -> Int64 {
        Int64((date.timeIntervalSince1970 * 1000).rounded())
    }
}

/// Where an already-imported frame was found.
public struct AlreadyImportedMatch: Sendable, Equatable, Hashable {
    public var rollID: UUID?
    public var rollName: String
    public var sha256: String?

    public init(rollID: UUID?, rollName: String, sha256: String? = nil) {
        self.rollID = rollID
        self.rollName = rollName
        self.sha256 = sha256
    }
}

/// Persistent ledger of frames copied by Import, kept under Application Support so already-imported
/// photos are recognized immediately even when their roll lives on an offline drive.
public final class ImportHistoryStore: @unchecked Sendable {
    public struct Record: Sendable, Equatable, Codable {
        public var fingerprint: ImportedFrameFingerprint
        public var sha256: String?
        public var rollID: UUID
        public var rollName: String
        public var importedAt: Date

        public init(fingerprint: ImportedFrameFingerprint, sha256: String?, rollID: UUID, rollName: String,
                    importedAt: Date = Date()) {
            self.fingerprint = fingerprint
            self.sha256 = sha256
            self.rollID = rollID
            self.rollName = rollName
            self.importedAt = importedAt
        }
    }

    private struct Contents: Codable {
        var version = 1
        var records: [Record] = []
    }

    struct SizeNameKey: Hashable {
        let fileName: String
        let byteSize: Int64
    }

    public let file: URL
    private let lock = NSLock()
    private let ioLock = NSLock()
    private let canSave: Bool
    private var records: [Record]
    private var bySizeName: [SizeNameKey: [Int]] = [:]
    private var bySHA256: [String: Int] = [:]

    /// Application Support/Argent/ImportHistory.json, inside the app's container when sandboxed;
    /// a test process may not use it (`ApplicationSupport`).
    public static var defaultFile: URL {
        ApplicationSupport.folder.appendingPathComponent("ImportHistory.json")
    }

    public init(file: URL = ImportHistoryStore.defaultFile) {
        self.file = file
        do {
            let decoded = try JSONDecoder().decode(Contents.self, from: Data(contentsOf: file))
            records = decoded.records
            canSave = true
        } catch CocoaError.fileReadNoSuchFile {
            records = []
            canSave = true
        } catch {
            records = []
            canSave = false
        }
        rebuildIndexesLocked()
    }

    public var count: Int {
        lock.withLock { records.count }
    }

    /// Adds or updates `newRecords` in the ledger and writes it atomically.
    public func record(_ newRecords: [Record]) {
        guard !newRecords.isEmpty else { return }
        lock.withLock {
            for incoming in newRecords {
                let key = SizeNameKey(fileName: incoming.fingerprint.fileName, byteSize: incoming.fingerprint.byteSize)
                if let existingIndex = bySizeName[key]?.first(where: {
                    records[$0].rollID == incoming.rollID && records[$0].fingerprint.matches(incoming.fingerprint)
                }) {
                    records[existingIndex] = incoming
                } else {
                    records.append(incoming)
                }
            }
            rebuildIndexesLocked()
        }
        persist()
    }

    /// Forgets all records belonging to `rollID` so a roll removed from the library can be re-imported.
    public func removeRoll(id rollID: UUID) {
        let changed: Bool = lock.withLock {
            let before = records.count
            records.removeAll { $0.rollID == rollID }
            guard records.count != before else { return false }
            rebuildIndexesLocked()
            return true
        }
        if changed { persist() }
    }

    /// Forgets records for `fileNames` in `rollID`, e.g. when frames are trashed from a roll.
    public func removeFrames(in rollID: UUID, fileNames: Set<String>) {
        let lowered = Set(fileNames.map { $0.lowercased() })
        guard !lowered.isEmpty else { return }
        let changed: Bool = lock.withLock {
            let before = records.count
            records.removeAll { $0.rollID == rollID && lowered.contains($0.fingerprint.fileName) }
            guard records.count != before else { return false }
            rebuildIndexesLocked()
            return true
        }
        if changed { persist() }
    }

    /// Keeps stored roll names in sync when a library roll is renamed.
    public func renameRoll(id rollID: UUID, to name: String) {
        let changed: Bool = lock.withLock {
            var updated = false
            for index in records.indices where records[index].rollID == rollID && records[index].rollName != name {
                records[index].rollName = name
                updated = true
            }
            return updated
        }
        if changed { persist() }
    }

    /// Returns the most recent matching import record for `fingerprint`, if any.
    public func match(_ fingerprint: ImportedFrameFingerprint) -> AlreadyImportedMatch? {
        let key = SizeNameKey(fileName: fingerprint.fileName, byteSize: fingerprint.byteSize)
        return lock.withLock {
            guard let indices = bySizeName[key] else { return nil }
            var best: Record?
            for index in indices {
                let candidate = records[index]
                guard candidate.fingerprint.matches(fingerprint) else { continue }
                if let current = best {
                    if candidate.importedAt >= current.importedAt { best = candidate }
                } else {
                    best = candidate
                }
            }
            return best.map { AlreadyImportedMatch(rollID: $0.rollID, rollName: $0.rollName, sha256: $0.sha256) }
        }
    }

    /// Returns the matching import record for an exact `sha256`, if any.
    public func match(sha256: String) -> AlreadyImportedMatch? {
        lock.withLock {
            guard let index = bySHA256[sha256] else { return nil }
            let record = records[index]
            return AlreadyImportedMatch(rollID: record.rollID, rollName: record.rollName, sha256: record.sha256)
        }
    }

    private func rebuildIndexesLocked() {
        bySizeName.removeAll(keepingCapacity: true)
        bySHA256.removeAll(keepingCapacity: true)
        for (index, record) in records.enumerated() {
            let key = SizeNameKey(fileName: record.fingerprint.fileName, byteSize: record.fingerprint.byteSize)
            bySizeName[key, default: []].append(index)
            if let sha256 = record.sha256 {
                bySHA256[sha256] = index
            }
        }
    }

    private func persist() {
        ioLock.withLock {
            let snapshot: Contents? = lock.withLock { canSave ? Contents(records: records) : nil }
            if let snapshot { write(snapshot) }
        }
    }

    private func write(_ contents: Contents) {
        guard let data = try? JSONEncoder().encode(contents) else { return }
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: file, options: .atomic)
    }
}

/// Matches candidate import frames against `ImportHistoryStore` and reachable library rolls without
/// reading full raw files or mounting offline volumes.
public enum ImportedFrameIndex {
    public struct Candidate: Sendable {
        public let id: String
        public let url: URL
        public let info: ARWFrameInfo?

        public init(id: String, url: URL, info: ARWFrameInfo?) {
            self.id = id
            self.url = url
            self.info = info
        }
    }

    /// Finds which `candidates` already exist in `history` or in reachable `libraryRolls`.
    /// Any library roll at or inside `sourceRoot` (e.g., a card subfolder opened in place) and any
    /// file at the same canonical path as a candidate are skipped so originals never match themselves.
    public static func findMatches(
        for candidates: [Candidate],
        history: ImportHistoryStore,
        libraryRolls: [BookmarkStore.LibraryRoll],
        resolutionOptions: URL.BookmarkResolutionOptions,
        sourceRoot: URL? = nil
    ) -> [String: AlreadyImportedMatch] {
        guard !candidates.isEmpty else { return [:] }
        var matches: [String: AlreadyImportedMatch] = [:]
        var unmatchedByKey: [ImportHistoryStore.SizeNameKey: [(id: String, path: String, fingerprint: ImportedFrameFingerprint)]] = [:]

        for candidate in candidates {
            if Task.isCancelled { return matches }
            guard let fingerprint = ImportedFrameFingerprint.read(from: candidate.url, info: candidate.info) else {
                continue
            }
            if let hit = history.match(fingerprint) {
                matches[candidate.id] = hit
            } else {
                let key = ImportHistoryStore.SizeNameKey(fileName: fingerprint.fileName, byteSize: fingerprint.byteSize)
                unmatchedByKey[key, default: []].append((candidate.id, candidate.url.canonicalPath, fingerprint))
            }
        }

        guard !unmatchedByKey.isEmpty, !libraryRolls.isEmpty else { return matches }

        let sourcePath = sourceRoot?.canonicalPath
        let options = resolutionOptions.union([.withoutUI, .withoutMounting])
        for roll in libraryRolls {
            if Task.isCancelled || unmatchedByKey.isEmpty { break }
            var stale = false
            guard let folder = try? URL(resolvingBookmarkData: roll.bookmark, options: options,
                                        relativeTo: nil, bookmarkDataIsStale: &stale) else {
                continue
            }
            let folderPath = folder.canonicalPath
            if let sourcePath, folderPath == sourcePath || folderPath.hasPrefix(sourcePath + "/") {
                continue
            }
            let accessing = folder.startAccessingSecurityScopedResource()
            defer { if accessing { folder.stopAccessingSecurityScopedResource() } }

            let rawFiles = RollScanner.rawFiles(in: folder)
            for raw in rawFiles {
                if Task.isCancelled || unmatchedByKey.isEmpty { break }
                let name = raw.lastPathComponent.lowercased()
                guard let size = ImportedFrameFingerprint.regularFileSize(at: raw) else { continue }
                let key = ImportHistoryStore.SizeNameKey(fileName: name, byteSize: size)
                guard let waiting = unmatchedByKey[key] else { continue }
                let rawPath = raw.canonicalPath
                guard waiting.contains(where: { $0.path != rawPath }) else { continue }
                guard let existing = ImportedFrameFingerprint.read(from: raw) else { continue }

                var remaining: [(id: String, path: String, fingerprint: ImportedFrameFingerprint)] = []
                for item in waiting {
                    if item.path != rawPath, item.fingerprint.matches(existing) {
                        matches[item.id] = AlreadyImportedMatch(rollID: roll.id, rollName: roll.name, sha256: nil)
                    } else {
                        remaining.append(item)
                    }
                }
                if remaining.isEmpty {
                    unmatchedByKey.removeValue(forKey: key)
                } else {
                    unmatchedByKey[key] = remaining
                }
            }
        }

        return matches
    }
}

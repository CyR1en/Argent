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

/// What Argent knows of a frame at an import's source.
public struct AlreadyImportedMatch: Sendable, Equatable, Hashable {
    public enum State: Sendable, Equatable, Hashable {
        /// The frame is in the roll's folder.
        case inRoll
        /// Import recorded the frame in a roll whose folder cannot be reached now.
        case notConnected
        /// The record says the frame left the roll by Remove from Roll.
        case removed
    }

    public var rollID: UUID
    /// The roll's name in the library when the match was made.
    public var rollName: String
    public var state: State

    public init(rollID: UUID, rollName: String, state: State = .inRoll) {
        self.rollID = rollID
        self.rollName = rollName
        self.state = state
    }
}

/// Persistent ledger of frames copied by Import, kept under Application Support so already-imported
/// photos are recognized immediately even when their roll lives on an offline drive.
public final class ImportHistoryStore: @unchecked Sendable {
    public struct Record: Sendable, Equatable, Codable {
        public var fingerprint: ImportedFrameFingerprint
        public var sha256: String?
        public var rollID: UUID
        public var importedAt: Date
        /// When Remove from Roll took the frame out, or nil while the record says it is there.
        public var removedAt: Date?

        public init(fingerprint: ImportedFrameFingerprint, sha256: String?, rollID: UUID,
                    importedAt: Date = Date(), removedAt: Date? = nil) {
            self.fingerprint = fingerprint
            self.sha256 = sha256
            self.rollID = rollID
            self.importedAt = importedAt
            self.removedAt = removedAt
        }
    }

    public enum ReadIssue: Sendable, Equatable {
        /// The file could not be read as an import record.
        case damaged
        /// A later version of Argent wrote the file.
        case laterVersion
    }

    private struct Contents: Codable {
        var version = 1
        var records: [Record] = []
    }

    struct SizeNameKey: Hashable {
        let fileName: String
        let byteSize: Int64
    }

    private struct RollFrameKey: Hashable {
        let rollID: UUID
        let fileName: String

        init(_ record: Record) {
            rollID = record.rollID
            fileName = record.fingerprint.fileName
        }
    }

    public let file: URL
    public let readIssue: ReadIssue?
    private let lock = NSLock()
    private let ioLock = NSLock()
    private var records: [Record]
    private var bySizeName: [SizeNameKey: [Int]] = [:]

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
            readIssue = nil
        } catch CocoaError.fileReadNoSuchFile {
            records = []
            readIssue = nil
        } catch {
            records = []
            readIssue = .damaged
        }
        rebuildIndexesLocked()
    }

    public var count: Int {
        lock.withLock { records.count }
    }

    public func records(in rollID: UUID) -> [Record] {
        lock.withLock { records.filter { $0.rollID == rollID } }
    }

    /// Keeps one record per roll and frame name, clearing any mark from Remove from Roll.
    public func record(_ frames: [Record]) {
        guard !frames.isEmpty else { return }
        lock.withLock {
            replaceRecordsLocked(with: frames.map { frame in
                var record = frame
                record.removedAt = nil
                return record
            })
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

    /// Move to Roll, before the files move: takes the records of the named frames out of `rollID` and returns
    /// them, so the record says nothing of a frame while it is on its way. `record(_:)` then puts each where
    /// its frame is: the roll it arrived in, or the roll it stayed in.
    public func takeFrames(named fileNames: Set<String>, from rollID: UUID) -> [Record] {
        let lowered = Set(fileNames.map { $0.lowercased() })
        guard !lowered.isEmpty else { return [] }
        let taken: [Record] = lock.withLock {
            let taken = records.filter { $0.rollID == rollID && lowered.contains($0.fingerprint.fileName) }
            guard !taken.isEmpty else { return [] }
            records.removeAll { $0.rollID == rollID && lowered.contains($0.fingerprint.fileName) }
            rebuildIndexesLocked()
            return taken
        }
        if !taken.isEmpty { persist() }
        return taken
    }

    /// Marks the records of frames taken out with Remove from Roll.
    public func markRemoved(named fileNames: Set<String>, in rollID: UUID, at date: Date = Date()) {
        let lowered = Set(fileNames.map { $0.lowercased() })
        guard !lowered.isEmpty else { return }
        let changed: Bool = lock.withLock {
            var updated = false
            for index in records.indices where records[index].rollID == rollID
                && lowered.contains(records[index].fingerprint.fileName) {
                records[index].removedAt = date
                updated = true
            }
            return updated
        }
        if changed { persist() }
    }

    /// Remove from Roll, for frames the Trash refused: their records are plain again.
    public func clearRemoved(named fileNames: Set<String>, in rollID: UUID) {
        let lowered = Set(fileNames.map { $0.lowercased() })
        guard !lowered.isEmpty else { return }
        let changed: Bool = lock.withLock {
            var updated = false
            for index in records.indices where records[index].rollID == rollID && records[index].removedAt != nil
                && lowered.contains(records[index].fingerprint.fileName) {
                records[index].removedAt = nil
                updated = true
            }
            return updated
        }
        if changed { persist() }
    }

    /// Changes are already saved before they return.
    public func flush() {}

    /// Returns the most recent matching record for a roll that is still in the library.
    fileprivate func match(_ fingerprint: ImportedFrameFingerprint, in rollIDs: Set<UUID>) -> Record? {
        let key = SizeNameKey(fileName: fingerprint.fileName, byteSize: fingerprint.byteSize)
        return lock.withLock {
            guard let indices = bySizeName[key] else { return nil }
            var best: Record?
            for index in indices {
                let candidate = records[index]
                guard rollIDs.contains(candidate.rollID), candidate.fingerprint.matches(fingerprint) else { continue }
                if let current = best {
                    if candidate.importedAt >= current.importedAt { best = candidate }
                } else {
                    best = candidate
                }
            }
            return best
        }
    }

    private func replaceRecordsLocked(with newRecords: [Record]) {
        let replacements = Dictionary(newRecords.map { (RollFrameKey($0), $0) }, uniquingKeysWith: { _, last in last })
        records.removeAll { replacements[RollFrameKey($0)] != nil }
        records.append(contentsOf: replacements.values)
        rebuildIndexesLocked()
    }

    private func rebuildIndexesLocked() {
        bySizeName.removeAll(keepingCapacity: true)
        for (index, record) in records.enumerated() {
            let key = SizeNameKey(fileName: record.fingerprint.fileName, byteSize: record.fingerprint.byteSize)
            bySizeName[key, default: []].append(index)
        }
    }

    private func persist() {
        ioLock.withLock {
            let snapshot: Contents? = lock.withLock { readIssue == nil ? Contents(records: records) : nil }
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

    /// Looks up recorded frames in the library, then scans reachable rolls for unmatched frames.
    /// The scan ignores a raw at the candidate's own path. Rolls in `notConnected` are never resolved.
    public static func findMatches(
        for candidates: [Candidate],
        history: ImportHistoryStore,
        rolls: [BookmarkStore.LibraryRoll],
        notConnected: Set<UUID> = [],
        resolve: (BookmarkStore.LibraryRoll) -> URL?
    ) throws -> [String: AlreadyImportedMatch] {
        try Task.checkCancellation()
        guard !candidates.isEmpty else { return [:] }
        var matches: [String: AlreadyImportedMatch] = [:]
        var unmatchedByKey: [ImportHistoryStore.SizeNameKey: [(id: String, path: String, fingerprint: ImportedFrameFingerprint)]] = [:]
        let rollsByID = Dictionary(rolls.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let rollIDs = Set(rollsByID.keys)
        var resolved: [UUID: URL?] = [:]

        func folder(for roll: BookmarkStore.LibraryRoll) -> URL? {
            guard !notConnected.contains(roll.id) else { return nil }
            if let folder = resolved[roll.id] { return folder }
            let folder = resolve(roll)
            resolved.updateValue(folder, forKey: roll.id)
            return folder
        }

        for candidate in candidates {
            try Task.checkCancellation()
            guard let fingerprint = ImportedFrameFingerprint.read(from: candidate.url, info: candidate.info) else {
                continue
            }
            if let record = history.match(fingerprint, in: rollIDs), let roll = rollsByID[record.rollID] {
                let state: AlreadyImportedMatch.State
                if record.removedAt != nil {
                    state = .removed
                } else {
                    state = folder(for: roll) == nil ? .notConnected : .inRoll
                }
                matches[candidate.id] = AlreadyImportedMatch(rollID: roll.id, rollName: roll.name, state: state)
            } else {
                let key = ImportHistoryStore.SizeNameKey(fileName: fingerprint.fileName, byteSize: fingerprint.byteSize)
                unmatchedByKey[key, default: []].append((candidate.id, candidate.url.canonicalPath, fingerprint))
            }
        }

        for roll in rolls {
            try Task.checkCancellation()
            if unmatchedByKey.isEmpty { break }
            guard let folder = folder(for: roll) else { continue }
            let accessing = folder.startAccessingSecurityScopedResource()
            defer { if accessing { folder.stopAccessingSecurityScopedResource() } }

            let rawFiles = RollScanner.rawFiles(in: folder)
            for raw in rawFiles {
                try Task.checkCancellation()
                if unmatchedByKey.isEmpty { break }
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
                        matches[item.id] = AlreadyImportedMatch(rollID: roll.id, rollName: roll.name)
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

        try Task.checkCancellation()
        return matches
    }
}

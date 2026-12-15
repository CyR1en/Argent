import ArgentCore
import Darwin
import Foundation
import os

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

    public static func read(from url: URL) -> Self? {
        guard let stamp = SourceStamp.of(url) else { return nil }
        return read(from: url, stamp: stamp)
    }

    package static func forVerifiedCopy(at url: URL) -> Self? {
        guard let stamp = SourceStamp.of(url) else { return nil }
        return read(from: url, stamp: stamp) { (try? ARWFrameInfo.read(from: $0)) ?? ARWFrameInfo() }
    }

    fileprivate static func read(from url: URL, stamp: SourceStamp, verifiedHeader: ARWFrameInfo? = nil,
                                 readHeader: (URL) throws -> ARWFrameInfo = ARWFrameInfo.read(from:)) -> Self? {
        guard let frameInfo = verifiedHeader ?? (try? readHeader(url)) else { return nil }
        guard verifiedHeader != nil || SourceStamp.of(url) == stamp else { return nil }
        return Self(fileName: url.lastPathComponent, byteSize: stamp.size,
                    captureDate: frameInfo.captureDate, cameraModel: frameInfo.model)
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

/// The record of frames copied by Import, kept under Application Support so a frame can be
/// recognized even while its roll is out of reach. A roll's folder is the authority whenever it can
/// be reached, so the record must never say more than the folders hold: what it keeps, and the order
/// its changes are made in, are in docs/M2-shell.md, section 29, and a model of that order is checked
/// by `.claude/skills/verify-import-record`.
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
        /// The record could not be read. The store starts with an empty record.
        case damaged
        /// A later version of Argent wrote the record. This version leaves it as it is.
        case laterVersion
    }

    private struct Header: Decodable {
        var format: String?
        var version: Int
    }

    private struct Contents: Encodable {
        static let formatName = "argent.import-history"
        static let currentVersion = 1

        var format = Self.formatName
        var version = Self.currentVersion
        var records: [Record]
    }

    private static let log = Logger(subsystem: "camera.argent.Argent", category: "import-history")
    public let file: URL
    private let queue = DispatchQueue(label: "Argent import history", qos: .utility)
    private let saveDelay: DispatchTimeInterval
    private let write: @Sendable (Data, URL) throws -> Void

    // The queue owns the record and puts loads, changes, and saves in order.
    private var byRoll: [UUID: [String: Record]] = [:]
    private var undoRecords: [UUID: [String: Record]] = [:]
    private var issue: ReadIssue?
    private var canSave = true
    private var isDirty = false
    private var isSaveDue = false

    /// Application Support/Argent/ImportHistory.json, inside the app's container when sandboxed;
    /// a test process may not use it (`ApplicationSupport`).
    public static var defaultFile: URL {
        ApplicationSupport.folder.appendingPathComponent("ImportHistory.json")
    }

    /// Schedules the read on the store's queue.
    public convenience init(file: URL = ImportHistoryStore.defaultFile) {
        self.init(file: file, saveDelay: .seconds(1)) { data, file in
            try data.write(to: file, options: .atomic)
        }
    }

    init(file: URL, saveDelay: DispatchTimeInterval, write: @escaping @Sendable (Data, URL) throws -> Void) {
        self.file = file
        self.saveDelay = saveDelay
        self.write = write
        queue.async { self.load() }
    }

    /// Waits for the initial read.
    public var readIssue: ReadIssue? { queue.sync { issue } }

    /// Every record, including those marked removed. Waits for queued changes.
    public var count: Int { queue.sync { byRoll.values.reduce(0) { $0 + $1.count } } }

    /// Waits for queued changes to this roll.
    public func records(in rollID: UUID) -> [Record] {
        queue.sync { byRoll[rollID].map { Array($0.values) } ?? [] }
    }

    public func record(_ frames: [Record]) {
        queue.async {
            for var frame in frames {
                frame.removedAt = nil
                frame.fingerprint.fileName = frame.fingerprint.fileName.lowercased()
                self.byRoll[frame.rollID, default: [:]][frame.fingerprint.fileName] = frame
            }
            self.scheduleSave(changed: !frames.isEmpty)
        }
    }

    public final class RollRemoval: Sendable {
        private let history: ImportHistoryStore
        private let rollID: UUID
        private let token = UUID()

        fileprivate init(_ history: ImportHistoryStore, id: UUID) {
            self.history = history
            rollID = id
        }

        public func apply() {
            history.queue.async { [self] in
                guard let records = history.byRoll.removeValue(forKey: rollID) else { return }
                history.undoRecords[token] = records
                history.scheduleSave(changed: true)
            }
        }

        public func undo() {
            history.queue.async { [self] in
                guard let records = history.undoRecords.removeValue(forKey: token) else { return }
                if history.byRoll[rollID] == nil {
                    history.byRoll[rollID] = records
                } else {
                    history.byRoll[rollID]?.merge(records) { current, _ in current }
                }
                history.scheduleSave(changed: true)
            }
        }

        deinit {
            history.queue.async { [history, token] in history.undoRecords[token] = nil }
        }
    }

    public func removal(of id: UUID) -> RollRemoval {
        RollRemoval(self, id: id)
    }

    /// Forgets all records of a roll removed from Rolls.
    public func removeRoll(id: UUID) {
        removal(of: id).apply()
    }

    /// Takes the records of the named frames before they leave the roll. Waits for the change.
    public func takeFrames(named fileNames: Set<String>, from rollID: UUID) -> [Record] {
        queue.sync { removeRecords(named: fileNames, in: rollID) }
    }

    /// Forgets the named records when arriving frames take their place.
    public func forgetFrames(named fileNames: Set<String>, in rollID: UUID) {
        queue.async {
            _ = self.removeRecords(named: fileNames, in: rollID)
        }
    }

    private func removeRecords(named fileNames: Set<String>, in rollID: UUID) -> [Record] {
        let taken = fileNames.compactMap { byRoll[rollID]?.removeValue(forKey: $0.lowercased()) }
        if byRoll[rollID]?.isEmpty == true { byRoll[rollID] = nil }
        scheduleSave(changed: !taken.isEmpty)
        return taken
    }

    /// Marks just the recorded frames taken out with Remove from Roll.
    /// Waits for the change and returns the lowercased names newly marked.
    @discardableResult
    public func markRemoved(named fileNames: Set<String>, in rollID: UUID, at date: Date = Date()) -> Set<String> {
        queue.sync {
            var marked: Set<String> = []
            for name in fileNames {
                let key = name.lowercased()
                guard let existing = byRoll[rollID]?[key], existing.removedAt == nil else { continue }
                byRoll[rollID]?[key]?.removedAt = date
                marked.insert(key)
            }
            scheduleSave(changed: !marked.isEmpty)
            return marked
        }
    }

    /// Makes the records of frames the Trash refused plain again.
    public func clearRemoved(named fileNames: Set<String>, in rollID: UUID) {
        queue.async {
            var changed = false
            for name in fileNames {
                let key = name.lowercased()
                guard self.byRoll[rollID]?[key]?.removedAt != nil else { continue }
                self.byRoll[rollID]?[key]?.removedAt = nil
                changed = true
            }
            self.scheduleSave(changed: changed)
        }
    }

    /// Waits for the queue to save every change already asked for.
    public func flush() {
        // An async submission keeps the write on a worker even when the caller is on the main thread.
        let finished = DispatchSemaphore(value: 0)
        queue.async {
            self.save()
            finished.signal()
        }
        finished.wait()
    }

    fileprivate func snapshot() -> [UUID: [String: Record]] {
        queue.sync { byRoll }
    }

    /// Reconciles what the lookup saw, leaving records it did not observe and newer changes alone.
    fileprivate func reconcile(stale: [Record], restored: [Record]) {
        guard !stale.isEmpty || !restored.isEmpty else { return }
        queue.async {
            var changed = false
            for record in stale {
                let name = record.fingerprint.fileName
                guard self.byRoll[record.rollID]?[name] == record else { continue }
                self.byRoll[record.rollID]?[name] = nil
                if self.byRoll[record.rollID]?.isEmpty == true { self.byRoll[record.rollID] = nil }
                changed = true
            }
            for record in restored {
                let name = record.fingerprint.fileName
                guard self.byRoll[record.rollID]?[name] == record else { continue }
                self.byRoll[record.rollID]?[name]?.removedAt = nil
                changed = true
            }
            self.scheduleSave(changed: changed)
        }
    }

    private func load() {
        do {
            let data = try Data(contentsOf: file)
            let decoder = JSONDecoder()
            let header = try decoder.decode(Header.self, from: data)
            // The first version shipped without a format name.
            guard header.format == nil || header.format == Contents.formatName else {
                preserveDamaged()
                return
            }
            if header.version > Contents.currentVersion {
                issue = .laterVersion
                canSave = false
                return
            }
            guard header.version == Contents.currentVersion else {
                preserveDamaged()
                return
            }
            struct Payload: Decodable { var records: [Record] }
            for var record in try decoder.decode(Payload.self, from: data).records {
                record.fingerprint.fileName = record.fingerprint.fileName.lowercased()
                byRoll[record.rollID, default: [:]][record.fingerprint.fileName] = record
            }
        } catch CocoaError.fileReadNoSuchFile {
        } catch {
            preserveDamaged()
        }
    }

    private func preserveDamaged() {
        issue = .damaged
        let backup = file.deletingPathExtension().appendingPathExtension("damaged.json")
        // Both names are beside each other, so the newest damaged record replaces the old one atomically.
        if rename(file.path, backup.path) != 0 {
            let reason = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            canSave = false
            Self.log.error("Could not keep the damaged import record. \(reason.localizedDescription)")
        }
    }

    private func scheduleSave(changed: Bool) {
        guard canSave else { return }
        isDirty = isDirty || changed
        guard isDirty, !isSaveDue else { return }
        isSaveDue = true
        queue.asyncAfter(deadline: .now() + saveDelay) {
            self.isSaveDue = false
            self.save()
        }
    }

    private func save() {
        guard canSave, isDirty else { return }
        do {
            let contents = Contents(records: byRoll.values.flatMap(\.values))
            let data = try JSONEncoder().encode(contents)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try write(data, file)
            isDirty = false
        } catch {
            Self.log.error("Could not save the import record. \(error.localizedDescription)")
        }
    }
}

/// Matches candidate import frames against `ImportHistoryStore` and reachable library rolls without
/// reading full raw files or mounting offline volumes.
public struct ImportedFrameIndex: Sendable {
    public struct Candidate: Sendable {
        public let id: String
        public let url: URL
        public let info: ARWFrameInfo?
        let source: SourceStamp?

        public init(id: String, url: URL, info: ARWFrameInfo?) {
            self.id = id
            self.url = url
            self.info = info
            source = nil
        }

        init(id: String, reading url: URL) {
            self.id = id
            self.url = url
            let stamp = SourceStamp.of(url)
            let header = stamp.flatMap { _ in try? ARWFrameInfo.read(from: url) }
            guard let stamp, SourceStamp.of(url) == stamp else {
                info = nil
                source = nil
                return
            }
            info = header
            source = stamp
        }
    }

    private struct SourceFrame: Sendable {
        let index: Int
        let id: String
        let url: URL
        let stamp: SourceStamp
        let fingerprint: ImportedFrameFingerprint

        func isSameFile(device: Int32, inode: UInt64) -> Bool {
            stamp.device == device && stamp.inode == inode
        }
    }

    private struct ObservedFile: Sendable, Hashable {
        let url: URL
        let stamp: SourceStamp?

        var isCurrent: Bool {
            guard let stamp else { return SourceStamp.isMissing(url) }
            return SourceStamp.of(url) == stamp
        }
    }

    private enum RecordedCopy: Equatable {
        case present, isSource, missing, unreachable, unreadable
    }

    private enum Evidence: Sendable {
        case inRoll(importedAt: Date?)
        case notConnected(Date)
        case removed(Date)

        var state: AlreadyImportedMatch.State {
            switch self {
            case .inRoll: .inRoll
            case .notConnected: .notConnected
            case .removed: .removed
            }
        }

        var importedAt: Date? {
            switch self {
            case .inRoll(let date): date
            case .notConnected(let date), .removed(let date): date
            }
        }

        func supersedes(_ previous: Evidence) -> Bool {
            if state != previous.state {
                return state == .inRoll || (state == .notConnected && previous.state == .removed)
            }
            guard let importedAt else { return false }
            guard let earlier = previous.importedAt else { return true }
            return importedAt >= earlier
        }
    }

    private struct CheckedRoll: Sendable {
        let offline: Bool
        var folder: URL?
        var matches: [Int: Evidence] = [:]
        var inspected = IndexSet()
        var dependents: [ObservedFile: IndexSet] = [:]
        var unreadable = IndexSet()
        /// The candidates a record or a scan asked of this roll's folder while it could not be reached or listed in
        /// full. No file stands for that answer, so only asking the folder again can say it is back.
        var unreached = IndexSet()
        var unavailableSources = IndexSet()

        /// The candidates to check in this roll again. A roll the app believes is away is not asked.
        func changedCopies() throws -> IndexSet {
            guard !offline else { return unreadable }
            var changed = unreadable.union(unreached)
            guard let folder, !dependents.isEmpty else { return changed }
            let accessing = folder.startAccessingSecurityScopedResource()
            defer { if accessing { folder.stopAccessingSecurityScopedResource() } }
            for (file, indices) in dependents {
                try Task.checkCancellation()
                if !file.isCurrent { changed.formUnion(indices) }
            }
            return changed
        }

        mutating func invalidate(_ indices: IndexSet) {
            for index in indices { matches[index] = nil }
            for (file, affected) in dependents where !affected.isDisjoint(with: indices) {
                let remaining = affected.subtracting(indices)
                dependents[file] = remaining.isEmpty ? nil : remaining
            }
            unreadable.subtract(indices)
            unreached.subtract(indices)
            unavailableSources.subtract(indices)
            inspected.subtract(indices)
        }

        func retrying(_ candidates: IndexSet, changed: IndexSet) -> IndexSet {
            unavailableSources.intersection(candidates).union(changed)
        }
    }

    private let sourcesByName: [String: [Int]]
    private let sources: [SourceFrame]
    private let readHeader: @Sendable (URL) throws -> ARWFrameInfo
    private var checkedRolls: [UUID: CheckedRoll] = [:]

    package init(candidates: [Candidate],
                 readHeader: @escaping @Sendable (URL) throws -> ARWFrameInfo = ARWFrameInfo.read(from:)) throws {
        self.readHeader = readHeader
        var indices: [String: [Int]] = [:]
        var frames: [SourceFrame] = []
        for candidate in candidates {
            try Task.checkCancellation()
            guard let stamp = SourceStamp.of(candidate.url) ?? candidate.source else { continue }
            let header = candidate.source == stamp ? candidate.info : nil
            guard let fingerprint = ImportedFrameFingerprint.read(from: candidate.url, stamp: stamp,
                                                                   verifiedHeader: header, readHeader: readHeader) else { continue }
            indices[fingerprint.fileName, default: []].append(frames.count)
            frames.append(SourceFrame(index: frames.count, id: candidate.id, url: candidate.url,
                                      stamp: stamp, fingerprint: fingerprint))
        }
        sourcesByName = indices
        sources = frames
    }

    /// Checks reachable records first, then scans for frames still unmatched. The record answers
    /// for an unreachable roll or a removed frame only after the reachable rolls have been checked
    /// (docs/M2-shell.md, section 29).
    public static func findMatches(
        for candidates: [Candidate],
        history: ImportHistoryStore,
        rolls: [BookmarkStore.LibraryRoll],
        notConnected: Set<UUID> = [],
        resolve: (BookmarkStore.LibraryRoll) -> URL?
    ) throws -> [String: AlreadyImportedMatch] {
        var index = try Self(candidates: candidates)
        return try index.findMatches(history: history, rolls: rolls, notConnected: notConnected, resolve: resolve)
    }

    package mutating func findMatches(
        history: ImportHistoryStore,
        rolls library: [BookmarkStore.LibraryRoll],
        notConnected: Set<UUID> = [],
        resolve: (BookmarkStore.LibraryRoll) -> URL?
    ) throws -> [String: AlreadyImportedMatch] {
        try Task.checkCancellation()
        guard !sources.isEmpty else { return [:] }
        let frames = sources
        var current = [Bool?](repeating: nil, count: frames.count)
        func currentSource(_ index: Int) -> SourceFrame? {
            let frame = frames[index]
            if current[index] == nil { current[index] = SourceStamp.of(frame.url) == frame.stamp }
            return current[index] == true ? frame : nil
        }

        var retry = discardChangedRolls(in: library, notConnected: notConnected)
        let added = library.filter { checkedRolls[$0.id] == nil }
        var changed: [UUID: IndexSet] = [:]
        var unavailable = IndexSet()
        for (id, roll) in checkedRolls {
            try Task.checkCancellation()
            let indices = try roll.changedCopies()
            if !indices.isEmpty {
                changed[id] = indices
                retry.formUnion(indices)
            }
            unavailable.formUnion(roll.unavailableSources)
        }
        for index in unavailable {
            try Task.checkCancellation()
            if currentSource(index) != nil { retry.insert(index) }
        }
        if !retry.isEmpty {
            let retained = library.filter { checkedRolls[$0.id] != nil }
            try check(retained, candidates: retry, changed: changed, currentSource: currentSource,
                      history: history, notConnected: notConnected, resolve: resolve)
        }
        if !added.isEmpty {
            try check(added, candidates: IndexSet(integersIn: sources.indices), currentSource: currentSource,
                      history: history, notConnected: notConnected, resolve: resolve)
        }
        var matches: [String: AlreadyImportedMatch] = [:]
        for roll in library {
            try Task.checkCancellation()
            guard let checked = checkedRolls[roll.id] else { continue }
            for (index, fact) in checked.matches {
                try Task.checkCancellation()
                guard let id = currentSource(index)?.id else { continue }
                if let winner = matches[id], let previous = checkedRolls[winner.rollID]?.matches[index],
                   !fact.supersedes(previous) { continue }
                matches[id] = AlreadyImportedMatch(rollID: roll.id, rollName: roll.name, state: fact.state)
            }
        }
        return matches
    }

    private mutating func discardChangedRolls(in library: [BookmarkStore.LibraryRoll], notConnected: Set<UUID>) -> IndexSet {
        guard !checkedRolls.isEmpty else { return [] }
        let present = Set(library.lazy.map(\.id))
        let removed = checkedRolls.compactMap { id, roll in
            !present.contains(id) || roll.offline != notConnected.contains(id) ? id : nil
        }
        var lost = IndexSet()
        for rollID in removed {
            guard let roll = checkedRolls.removeValue(forKey: rollID) else { continue }
            for (index, fact) in roll.matches where fact.state == .inRoll { lost.insert(index) }
        }
        guard !lost.isEmpty, !checkedRolls.isEmpty else { return [] }
        for roll in checkedRolls.values {
            for (index, fact) in roll.matches where fact.state == .inRoll && fact.importedAt != nil { lost.remove(index) }
        }
        return lost
    }

    private mutating func check(_ rolls: [BookmarkStore.LibraryRoll], candidates: IndexSet,
                                changed: [UUID: IndexSet] = [:],
                                currentSource: (Int) -> SourceFrame?, history: ImportHistoryStore,
                                notConnected: Set<UUID>, resolve: (BookmarkStore.LibraryRoll) -> URL?) throws {
        let records = history.snapshot()

        var resolved: [UUID: URL?] = [:]
        func folder(for roll: BookmarkStore.LibraryRoll) throws -> URL? {
            guard !notConnected.contains(roll.id) else { return nil }
            if let known = resolved[roll.id] { return known }
            let folder = resolve(roll)
            if let folder, !folder.isFileURL { throw URLError(.unsupportedURL) }
            resolved.updateValue(folder, forKey: roll.id)
            return folder
        }

        var verified: [ObservedFile: ImportedFrameFingerprint?] = [:]
        func fingerprint(of file: ObservedFile) -> ImportedFrameFingerprint? {
            if let known = verified[file] { return known }
            guard let stamp = file.stamp else { return nil }
            return ImportedFrameFingerprint.read(from: file.url, stamp: stamp, readHeader: readHeader)
        }

        var updated = checkedRolls
        var pending = candidates
        var stale: [UUID: [ImportHistoryStore.Record]] = [:]
        var restored: [ImportHistoryStore.Record] = []

        for roll in rolls {
            try Task.checkCancellation()
            let previous = checkedRolls[roll.id]
            let retry = previous?.retrying(candidates, changed: changed[roll.id] ?? [])
            var inspection = previous ?? CheckedRoll(offline: notConnected.contains(roll.id))
            defer { updated[roll.id] = inspection }
            var rollRecords = records[roll.id] ?? [:]
            if let previous, let retry {
                for (index, fact) in previous.matches
                    where fact.state == .inRoll && fact.importedAt != nil && !retry.contains(index) {
                    pending.remove(index)
                }
                guard !retry.isEmpty else { continue }
                var deferred: [String: ImportHistoryStore.Record] = [:]
                for index in retry {
                    let name = sources[index].fingerprint.fileName
                    deferred[name] = rollRecords[name]
                }
                inspection.invalidate(retry)
                rollRecords = deferred
            }
            guard !rollRecords.isEmpty else { continue }
            var didStartAccess = false
            var accessedFolder: URL?
            defer { accessedFolder?.stopAccessingSecurityScopedResource() }
            for record in rollRecords.values {
                try Task.checkCancellation()
                guard let indices = sourcesByName[record.fingerprint.fileName] else { continue }
                var allMissing = true
                var checked = false
                var found = false
                for index in indices {
                    try Task.checkCancellation()
                    if let retry, !retry.contains(index) { continue }
                    guard sources[index].stamp.size == record.fingerprint.byteSize else { continue }
                    guard let source = currentSource(index) else {
                        inspection.unavailableSources.insert(index)
                        continue
                    }
                    guard record.fingerprint.matches(source.fingerprint) else { continue }
                    let folder = try folder(for: roll)
                    if !didStartAccess {
                        didStartAccess = true
                        if let folder {
                            inspection.folder = folder
                            if folder.startAccessingSecurityScopedResource() { accessedFolder = folder }
                        }
                    }
                    let copy = recordedCopy(in: folder, of: source, record: record, verifyHeader: retry != nil,
                                            inspection: &inspection) { file in
                        let result = fingerprint(of: file)
                        verified.updateValue(result, forKey: file)
                        return result
                    }
                    checked = true
                    allMissing = allMissing && copy == .missing
                    switch copy {
                    case .present:
                        found = true
                        pending.remove(index)
                        inspection.matches[index] = .inRoll(importedAt: record.importedAt)
                    case .isSource:
                        break
                    case .missing, .unreachable, .unreadable:
                        if copy == .unreachable { inspection.unreached.insert(index) }
                        if copy == .unreadable { inspection.unreadable.insert(index) }
                        if record.removedAt != nil {
                            inspection.matches[index] = .removed(record.importedAt)
                        } else if copy == .unreachable {
                            inspection.matches[index] = .notConnected(record.importedAt)
                        }
                    }
                }
                if record.removedAt != nil {
                    if found { restored.append(record) }
                } else if checked, allMissing {
                    stale[roll.id, default: []].append(record)
                }
            }
        }

        for roll in rolls {
            try Task.checkCancellation()
            if let known = updated[roll.id] {
                for (index, fact) in known.matches where fact.state == .inRoll { pending.remove(index) }
            }
            if pending.isEmpty { break }
            var needed = pending
            if let known = updated[roll.id] { needed.subtract(known.inspected) }
            if needed.isEmpty { continue }
            if let count = roll.frameCount {
                let known = records[roll.id]?.values.count(where: { $0.removedAt == nil }) ?? 0
                if count == known - (stale[roll.id]?.count ?? 0) {
                    updated[roll.id]?.inspected.formUnion(needed)
                    continue
                }
            }
            guard let folder = try folder(for: roll) else {
                updated[roll.id]?.unreached.formUnion(needed)
                continue
            }
            let accessing = folder.startAccessingSecurityScopedResource()
            defer { if accessing { folder.stopAccessingSecurityScopedResource() } }

            guard var inspection = updated.removeValue(forKey: roll.id) else { continue }
            inspection.folder = folder
            let inspecting = needed
            let complete = try RollScanner.visitRawFiles(in: folder, while: {
                try Task.checkCancellation()
                return !needed.isEmpty
            }) { raw, _ in
                guard let indices = sourcesByName[raw.lastPathComponent.lowercased()] else { return }
                let relevant = indices.filter(needed.contains)
                guard !relevant.isEmpty else { return }
                guard let stamp = SourceStamp.of(raw) else {
                    inspection.unreadable.formUnion(IndexSet(relevant))
                    return
                }
                let file = ObservedFile(url: raw, stamp: stamp)
                inspection.dependents[file, default: []].formUnion(IndexSet(relevant))
                let candidates = relevant.compactMap { index -> SourceFrame? in
                    let source = sources[index]
                    guard source.stamp.size == stamp.size,
                          !source.isSameFile(device: stamp.device, inode: stamp.inode) else { return nil }
                    guard currentSource(index) != nil else {
                        inspection.unavailableSources.insert(index)
                        return nil
                    }
                    return source
                }
                guard !candidates.isEmpty else { return }
                guard let fingerprint = fingerprint(of: file) else {
                    inspection.unreadable.formUnion(IndexSet(candidates.map(\.index)))
                    return
                }
                for source in candidates where source.fingerprint.matches(fingerprint) {
                    pending.remove(source.index)
                    needed.remove(source.index)
                    inspection.matches[source.index] = .inRoll(importedAt: nil)
                }
            }
            if complete {
                inspection.inspected.formUnion(inspecting)
            } else {
                inspection.unreached.formUnion(needed)
            }
            updated[roll.id] = inspection
        }

        try Task.checkCancellation()
        checkedRolls = updated
        history.reconcile(stale: stale.values.flatMap { $0 }, restored: restored)
    }

    private func recordedCopy(in folder: URL?, of source: SourceFrame, record: ImportHistoryStore.Record,
                              verifyHeader: Bool, inspection: inout CheckedRoll,
                              fingerprint: (ObservedFile) -> ImportedFrameFingerprint?) -> RecordedCopy {
        guard let folder else { return .unreachable }
        let url = folder.appendingPathComponent(source.url.lastPathComponent, isDirectory: false)
        var copy = stat()
        if stat(url.path, &copy) != 0 {
            let error = errno
            // A drive may go away after its bookmark resolved. Leave its records alone.
            guard access(folder.path, R_OK | X_OK) == 0 else { return .unreachable }
            guard error == ENOENT || error == ENOTDIR else { return .unreadable }
            inspection.dependents[ObservedFile(url: url, stamp: nil), default: []].insert(source.index)
            return .missing
        }
        guard copy.st_mode & S_IFMT == S_IFREG else { return .missing }
        guard let stamp = SourceStamp(copy, path: url.path) else { return .unreadable }
        let file = ObservedFile(url: url, stamp: stamp)
        inspection.dependents[file, default: []].insert(source.index)
        guard stamp.size == source.stamp.size else { return .missing }
        if source.isSameFile(device: stamp.device, inode: stamp.inode) { return .isSource }
        if record.removedAt != nil || verifyHeader {
            guard let fingerprint = fingerprint(file) else { return .unreadable }
            guard record.fingerprint.matches(fingerprint) else { return .missing }
        }
        return .present
    }
}

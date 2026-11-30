import Foundation

/// A frame's files, moved together: its raw, and beside it its recipe (`DSC00601.argent`), the seeds of the masks that
/// recipe names (`DSC00601.argentmasks`) and the patches of its removals (`DSC00601.argentpatches`). A roll is a folder, so a frame leaves a roll when its raw leaves the folder, and
/// joins another when its raw arrives there; its recipe goes with it, so the frame arrives as it was left
/// (`RecipeWriter.read` finds a moved raw's record by its bytes). A folder that already holds a file under the raw's
/// or a companion's name keeps it, and the frame stays where it was.
public enum FrameFiles {
    public struct CompanionFailure: Sendable, Equatable {
        public let file: URL
        public let message: String

        public init(file: URL, message: String) {
            self.file = file
            self.message = message
        }
    }

    /// What came of moving one frame.
    public enum Outcome: Sendable, Equatable {
        /// The raw is here now, its recipe, masks and patches beside it.
        case moved(URL)
        /// The raw moved here, but these companions stayed behind, with the reason each could not move.
        case partiallyMoved(URL, failures: [CompanionFailure])
        /// The folder already holds a file under the raw's name, or its recipe's, masks' or patches': nothing of the frame moved.
        case nameTaken
        /// The raw could not be moved, and why: nothing of the frame moved.
        case failed(String)

        /// Whether the raw left its source roll, even if a companion stayed behind.
        public var isMoved: Bool {
            switch self {
            case .moved, .partiallyMoved: true
            case .nameTaken, .failed: false
            }
        }
    }

    /// The recipe, the masks' seeds and the removals' patches beside `raw`, whether or not they are there.
    public static func companions(of raw: URL) -> [URL] {
        [RecipeStore.besideRaw(raw), RecipeStore.masksBesideRaw(raw), RecipeStore.patchesBesideRaw(raw)]
    }

    /// Moves each of `raws` into `folder` with its companions, one frame after another, and says what came of each, in
    /// their order. The hidden arrival record is in place when the raw takes its destination name, before its recipe,
    /// masks and patches move. Across volumes the raw is copied under a hidden name, checked for its length, given
    /// its name, and only then removed from where it was.
    public static func move(_ raws: [URL], into folder: URL) -> [Outcome] {
        guard !raws.isEmpty else { return [] }
        // A new roll takes its first arrivals' choices until it has choices saved here.
        let prefix = RollScanner.rawFiles(in: folder).isEmpty ? firstArrivalPrefix : ""
        let arrival = prefix + UUID().uuidString
        return raws.map { move($0, into: folder, arrival: arrival) }
    }

    private static func move(_ raw: URL, into folder: URL, arrival: String) -> Outcome {
        let manager = FileManager.default
        guard manager.fileExists(atPath: raw.path) else { return .failed("The file is no longer there") }
        let files = [raw] + companions(of: raw)
        let targets = files.map { folder.appendingPathComponent($0.lastPathComponent) }
        guard targets.allSatisfy({ !manager.fileExists(atPath: $0.path) }) else { return .nameTaken }
        let verified: SourceDigests.Verified
        do {
            verified = try SourceDigests.shared.digest(of: raw)
            try relocate(raw, to: targets[0], arrival: (arrival, verified.sha256))
        } catch {
            return .failed(error.localizedDescription)
        }
        try? removeArrival(beside: raw, verified: verified)
        var failures: [CompanionFailure] = []
        for (companion, target) in zip(files, targets).dropFirst() where manager.fileExists(atPath: companion.path) {
            do {
                try relocate(companion, to: target)
            } catch {
                failures.append(CompanionFailure(file: companion, message: companionMessage(error)))
            }
        }
        return failures.isEmpty ? .moved(targets[0]) : .partiallyMoved(targets[0], failures: failures)
    }

    /// Moves each of `raws` to the Trash with its companions, where Finder's Put Back returns them, and says what came
    /// of each, in their order. The arrival record stays in the roll so Put Back recovers the same arrival.
    /// `.moved` carries where the raw is in the Trash. `trashing` returns the file's place in the Trash.
    public static func trash(_ raws: [URL], trashing: (URL) throws -> URL = systemTrash) -> [Outcome] {
        raws.map { raw in
            let manager = FileManager.default
            guard manager.fileExists(atPath: raw.path) else { return .failed("The file is no longer there") }
            let trashed: URL
            do {
                trashed = try trashing(raw)
            } catch {
                return .failed(error.localizedDescription)
            }
            var failures: [CompanionFailure] = []
            for companion in companions(of: raw) where manager.fileExists(atPath: companion.path) {
                do {
                    _ = try trashing(companion)
                } catch {
                    failures.append(CompanionFailure(file: companion, message: companionMessage(error)))
                }
            }
            return failures.isEmpty ? .moved(trashed) : .partiallyMoved(trashed, failures: failures)
        }
    }

    private static func companionMessage(_ error: any Error) -> String {
        let error = error as NSError
        if let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError, underlying.domain == NSPOSIXErrorDomain {
            return underlying.localizedFailureReason ?? underlying.localizedDescription
        }
        return error.localizedFailureReason ?? error.localizedDescription
    }

    static let firstArrivalPrefix = "first-"
    private static let arrivalFilePrefix = ".argent-arrival-"

    struct Arrival: Codable, Equatable {
        let identifier: String
        let inode: UInt64
        /// The volume the inode was read on (`SourceDigests.volumeName`); absent where the volume has no name.
        let volume: String?
        let name: String
        let arrivedAt: Date
    }

    /// One digest record can describe several raws with identical bytes. The inode follows a raw through a rename
    /// on the volume it was read on, and its name still identifies it if the roll is copied. A recipe without a
    /// digest searches the roll's records.
    static func arrival(of raw: URL, sha256: String?) -> String? {
        if let sha256 {
            guard sha256.count == 64, sha256.allSatisfy("0123456789abcdef".contains) else { return nil }
            guard let entries = try? arrivals(at: arrivalFile(beside: raw, sha256: sha256)), !entries.isEmpty else { return nil }
            return matchingArrival(in: entries, inode: SourceStamp.of(raw)?.inode, volume: SourceDigests.volumeName(of: raw.deletingLastPathComponent()),
                                   name: raw.lastPathComponent)?.identifier
        }
        let folder = raw.deletingLastPathComponent()
        guard let files = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) else { return nil }
        let entries = files.filter { $0.lastPathComponent.hasPrefix(arrivalFilePrefix) }.flatMap { (try? arrivals(at: $0)) ?? [] }
        return matchingArrival(in: entries, inode: SourceStamp.of(raw)?.inode, volume: SourceDigests.volumeName(of: folder), name: raw.lastPathComponent)?.identifier
    }

    /// The entry of the raw with `inode` on `volume`, now called `name`. An inode names a file only on the volume it was
    /// read on, so it decides first only where that volume is known to be this one, and there it follows the raw through
    /// a rename, whatever another raw with the same bytes is now called. Another volume can give the same number to
    /// another file, and a volume with no name cannot be told from another: there, as after the roll is copied to
    /// another disk, the name decides, and the inode only for a raw whose name no entry has.
    static func matchingArrival(in entries: [Arrival], inode: UInt64?, volume: String?, name: String) -> Arrival? {
        // A departed raw can leave the same name in an older record. Use the entry's date since other arrivals
        // with the same bytes can change the record file's modification date.
        func newest(_ matches: (Arrival) -> Bool) -> Arrival? { entries.lazy.filter(matches).max { $0.arrivedAt < $1.arrivedAt } }
        let here = volume == nil ? nil : newest { $0.inode == inode && $0.volume == volume }
        return here ?? newest { $0.name == name } ?? newest { $0.inode == inode }
    }

    private static func arrivals(at file: URL) throws -> [Arrival] {
        do {
            return try JSONDecoder().decode([Arrival].self, from: Data(contentsOf: file))
        } catch CocoaError.fileReadNoSuchFile {
            return []
        }
    }

    private static func writeArrivals(_ entries: [Arrival], to file: URL) throws {
        if entries.isEmpty {
            try FileManager.default.removeItem(at: file)
        } else {
            let encoder = JSONEncoder()
            encoder.outputFormatting = .sortedKeys
            try encoder.encode(entries).write(to: file, options: .atomic)
        }
    }

    /// A recipe saved before this move is the frame's record, but its roll snapshot belongs to the source.
    public static func isIncoming(_ recipe: Recipe, for frame: Frame) -> Bool {
        arrival(of: frame.url, sha256: recipe.raw.sha256).map { $0 != recipe.rollArrival } ?? false
    }

    private static func arrivalFile(beside raw: URL, sha256: String) -> URL {
        raw.deletingLastPathComponent().appendingPathComponent(arrivalFilePrefix + sha256)
    }

    /// The name is free, so replace any entry left under it, and keep entries for the other copies.
    private static func prepareArrival(_ arrival: (identifier: String, sha256: String), from raw: URL, to target: URL) throws -> () -> Void {
        guard let inode = SourceStamp.of(raw)?.inode else { throw CocoaError(.fileReadUnknown) }
        let name = target.lastPathComponent, volume = SourceDigests.volumeName(of: target.deletingLastPathComponent())
        let file = arrivalFile(beside: target, sha256: arrival.sha256)
        let previous = try arrivals(at: file)
        var entries = previous.filter { !(volume != nil && $0.inode == inode && $0.volume == volume) && $0.name != name }
        entries.append(Arrival(identifier: arrival.identifier, inode: inode, volume: volume, name: name, arrivedAt: Date()))
        try writeArrivals(entries, to: file)
        // If the raw cannot move, restore even the entries it would have replaced.
        return { try? writeArrivals(previous, to: file) }
    }

    private static func removeArrival(beside raw: URL, verified: SourceDigests.Verified) throws {
        let file = arrivalFile(beside: raw, sha256: verified.sha256)
        let entries = try arrivals(at: file)
        guard let departing = matchingArrival(in: entries, inode: verified.source.inode, volume: SourceDigests.volumeName(of: raw.deletingLastPathComponent()),
                                              name: raw.lastPathComponent) else { return }
        try writeArrivals(entries.filter { $0 != departing }, to: file)
    }

    /// The user's Trash. A test may not use it, as it may not use Application Support: it gives its own.
    public static func systemTrash(_ file: URL) throws -> URL {
        if ProcessInfo.isRunningTests { fatalError("A test moved \(file.lastPathComponent) to the Trash: give FrameFiles.trash a folder of its own") }
        var trashed: NSURL?
        try FileManager.default.trashItem(at: file, resultingItemURL: &trashed)
        return (trashed as URL?) ?? file
    }

    /// Moves `file` to `target`, which must not be there: a rename on one volume; across volumes a copy under a hidden
    /// name, never read as a raw (`RollScanner.rawFiles`), that takes the file's name once it is whole, after which the
    /// file is removed from where it was. A copy that cannot be finished is removed, and the file stays.
    private static func relocate(_ file: URL, to target: URL, arrival: (identifier: String, sha256: String)? = nil) throws {
        let manager = FileManager.default
        let folder = target.deletingLastPathComponent()
        if let from = device(file), let to = device(folder), from == to {
            // The inode of a same-volume rename is already known at the source name.
            let undoArrival = try arrival.map { try prepareArrival($0, from: file, to: target) }
            do {
                try manager.moveItem(at: file, to: target)
            } catch {
                undoArrival?()
                throw error
            }
            return
        }
        let partial = folder.appendingPathComponent(".argent-moving-\(UUID().uuidString)-\(target.lastPathComponent)")
        var undoArrival: (() -> Void)?
        do {
            try manager.copyItem(at: file, to: partial)
            guard byteCount(partial) == byteCount(file) else { throw CocoaError(.fileWriteUnknown) }
            // The hidden copy now has the inode it will keep when published in this folder.
            undoArrival = try arrival.map { try prepareArrival($0, from: partial, to: target) }
            try manager.moveItem(at: partial, to: target)
        } catch {
            undoArrival?()
            try? manager.removeItem(at: partial)
            throw error
        }
        do {
            try manager.removeItem(at: file)
        } catch {
            // The frame would be in both folders: it stays in the one it was in.
            try? manager.removeItem(at: target)
            undoArrival?()
            throw error
        }
    }

    private static func device(_ url: URL) -> dev_t? {
        var info = stat()
        return stat(url.path, &info) == 0 ? info.st_dev : nil
    }

    private static func byteCount(_ url: URL) -> Int64? {
        var info = stat()
        return stat(url.path, &info) == 0 ? Int64(info.st_size) : nil
    }
}

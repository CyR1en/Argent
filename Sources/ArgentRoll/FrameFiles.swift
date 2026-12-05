import Foundation

/// A frame's files, moved together: its raw, and beside it its recipe (`DSC00601.argent`), the seeds of the masks that
/// recipe names (`DSC00601.argentmasks`) and the patches of its removals (`DSC00601.argentpatches`). A roll is a folder, so a frame leaves a roll when its raw leaves the folder, and
/// joins another when its raw arrives there; its recipe goes with it, so the frame arrives as it was left
/// (`RecipeWriter.read` finds a moved raw's record by its bytes). A folder that already holds a file under the raw's
/// or a companion's name keeps it, and the frame stays where it was.
///
/// A merged frame's file is its merge document (`MergeDocument`), whose recipe, masks and patches are beside it under its
/// name, `DSC04101-merged.argent`; its files are those, and after them each member raw with its own recipe, masks and
/// patches (docs/bracket-merge-plan.md, section 3.5). The document goes first: once it has gone the frame has left its
/// roll, and a member that cannot follow is told as a companion that stayed behind, a frame of its own where it stayed.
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
        /// The raw is here now, its recipe, masks and patches beside it; a merged frame's document, with its members.
        case moved(URL)
        /// The raw moved here, but these companions stayed behind, with the reason each could not move: for a merged
        /// frame, a member raw among them.
        case partiallyMoved(URL, failures: [CompanionFailure])
        /// The folder already holds a file under the raw's name, or its recipe's, masks' or patches', or one of a merged
        /// frame's members' or theirs: nothing of the frame moved.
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

        /// The companions that stayed behind; none unless partly moved.
        public var failures: [CompanionFailure] {
            if case .partiallyMoved(_, let failures) = self { return failures }
            return []
        }
    }

    /// The recipe, the masks' seeds and the removals' patches beside `raw`, whether or not they are there. For a merge
    /// document, the merged frame's own.
    public static func companions(of raw: URL) -> [URL] {
        [RecipeStore.besideRaw(raw), RecipeStore.masksBesideRaw(raw), RecipeStore.patchesBesideRaw(raw)]
    }

    /// The member raws of the merged frame whose file is `file`, as its document names them beside it; none for a raw.
    /// Throws when the document cannot be read, so nothing of a merged frame moves without its members.
    public static func members(of file: URL) throws -> [URL] {
        guard MergeDocument.isDocument(file) else { return [] }
        let named = try MergeDocument.read(file).memberURLs(beside: file)
        // Each as the folder spells it, as the roll finds it in any case: a member moves under its own name, never renamed.
        let folder = file.deletingLastPathComponent()
        let present = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        let exact = Set(present)
        let spelled = Dictionary(present.map { ($0.lowercased(), $0) }, uniquingKeysWith: { a, _ in a })
        return named.map { url in
            let name = url.lastPathComponent
            guard !exact.contains(name), let own = spelled[name.lowercased()] else { return url }
            return folder.appendingPathComponent(own)
        }
    }

    /// Every file of the frame whose file is `file`, whether or not each is there: the file and its companions, and for a
    /// merged frame each member and its companions after them.
    public static func files(of file: URL) throws -> [URL] {
        try ([file] + companions(of: file)) + members(of: file).flatMap { [$0] + companions(of: $0) }
    }

    /// Moves each of `raws` into `folder` with its companions, one frame after another, and says what came of each, in
    /// their order. The hidden arrival record is in place when the raw takes its destination name, before its recipe,
    /// masks and patches move. Across volumes the raw is copied under a hidden name, checked for its length, given
    /// its name, and only then removed from where it was. A merge document moves with its members, each recorded as a raw is.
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
        let members: [URL]
        do {
            members = try self.members(of: raw)
        } catch {
            return .failed(error.localizedDescription)
        }
        if let missing = members.first(where: { !manager.fileExists(atPath: $0.path) }) {
            return .failed("\(raw.deletingPathExtension().lastPathComponent) needs \(missing.lastPathComponent), which is no longer there")
        }
        let files = [raw] + companions(of: raw)
        let all = files + members.flatMap { [$0] + companions(of: $0) }
        let target = { (file: URL) in folder.appendingPathComponent(file.lastPathComponent) }
        guard all.allSatisfy({ !manager.fileExists(atPath: target($0).path) }),
              ([raw] + members).allSatisfy({ sameStemCounterpart(of: $0, in: folder) == nil })
        else { return .nameTaken }
        let ownsOwnCompanions = ownsCompanions(of: raw)
        let memberOwnership = Dictionary(uniqueKeysWithValues: members.map { ($0, ownsCompanions(of: $0)) })
        do {
            try relocateRecorded(raw, to: target(raw), arrival: arrival)
        } catch {
            return .failed(error.localizedDescription)
        }
        var failures: [CompanionFailure] = []
        if ownsOwnCompanions {
            for companion in files.dropFirst() where manager.fileExists(atPath: companion.path) {
                do {
                    try relocate(companion, to: target(companion))
                } catch {
                    failures.append(CompanionFailure(file: companion, message: companionMessage(error)))
                }
            }
        }
        for member in members {
            do {
                try relocateRecorded(member, to: target(member), arrival: arrival)
            } catch {
                // Its recipe, masks and patches stay with it.
                failures.append(CompanionFailure(file: member, message: companionMessage(error)))
                continue
            }
            guard memberOwnership[member] == true else { continue }
            for companion in companions(of: member) where manager.fileExists(atPath: companion.path) {
                do {
                    try relocate(companion, to: target(companion))
                } catch {
                    failures.append(CompanionFailure(file: companion, message: companionMessage(error)))
                }
            }
        }
        return failures.isEmpty ? .moved(target(raw)) : .partiallyMoved(target(raw), failures: failures)
    }

    /// Moves the raw, or the merge document, `file` to `target` with its arrival record, and takes the record of it from
    /// where it was.
    private static func relocateRecorded(_ file: URL, to target: URL, arrival: String) throws {
        let verified = try SourceDigests.shared.digest(of: file)
        try relocate(file, to: target, arrival: (arrival, verified.sha256))
        try? removeArrival(beside: file, verified: verified)
    }

    /// Moves each of `raws` to the Trash with its companions, where Finder's Put Back returns them, and says what came
    /// of each, in their order. The arrival record stays in the roll so Put Back recovers the same arrival.
    /// `.moved` carries where the raw is in the Trash. `trashing` returns the file's place in the Trash. A merge document
    /// goes with its members, each with its own companions, which are told as companions when they stay.
    public static func trash(_ raws: [URL], trashing: (URL) throws -> URL = systemTrash) -> [Outcome] {
        raws.map { raw in
            let manager = FileManager.default
            guard manager.fileExists(atPath: raw.path) else { return .failed("The file is no longer there") }
            let members: [URL]
            do {
                members = try self.members(of: raw)
            } catch {
                return .failed(error.localizedDescription)
            }
            let ownsOwnCompanions = ownsCompanions(of: raw)
            let memberOwnership = Dictionary(uniqueKeysWithValues: members.map { ($0, ownsCompanions(of: $0)) })
            let trashed: URL
            do {
                trashed = try trashing(raw)
            } catch {
                return .failed(error.localizedDescription)
            }
            var failures: [CompanionFailure] = []
            if ownsOwnCompanions {
                for companion in companions(of: raw) where manager.fileExists(atPath: companion.path) {
                    do {
                        _ = try trashing(companion)
                    } catch {
                        failures.append(CompanionFailure(file: companion, message: companionMessage(error)))
                    }
                }
            }
            for member in members where manager.fileExists(atPath: member.path) {
                do {
                    _ = try trashing(member)
                } catch {
                    // Its recipe, masks and patches stay with it.
                    failures.append(CompanionFailure(file: member, message: companionMessage(error)))
                    continue
                }
                guard memberOwnership[member] == true else { continue }
                for companion in companions(of: member) where manager.fileExists(atPath: companion.path) {
                    do {
                        _ = try trashing(companion)
                    } catch {
                        failures.append(CompanionFailure(file: companion, message: companionMessage(error)))
                    }
                }
            }
            return failures.isEmpty ? .moved(trashed) : .partiallyMoved(trashed, failures: failures)
        }
    }

    /// Separate Frames as a file operation (docs/bracket-merge-plan.md, section 3.5): the merge document `document` and the
    /// merged frame's own recipe, masks and patches beside it go to the Trash, where Finder's Put Back returns them, and
    /// every member raw stays where it is with its own. `.moved` carries where the document is in the Trash; a companion
    /// that stays is told as one. Anything but a merge document is refused, and nothing moves.
    public static func separate(_ document: URL, trashing: (URL) throws -> URL = systemTrash) -> Outcome {
        guard MergeDocument.isDocument(document) else { return .failed("\(document.lastPathComponent) is not a merged frame") }
        guard FileManager.default.fileExists(atPath: document.path) else { return .failed("The file is no longer there") }
        let ownsOwnCompanions = ownsCompanions(of: document)
        let trashed: URL
        do {
            trashed = try trashing(document)
        } catch {
            return .failed(error.localizedDescription)
        }
        var failures: [CompanionFailure] = []
        if ownsOwnCompanions {
            for companion in companions(of: document) where FileManager.default.fileExists(atPath: companion.path) {
                do {
                    _ = try trashing(companion)
                } catch {
                    failures.append(CompanionFailure(file: companion, message: companionMessage(error)))
                }
            }
        }
        return failures.isEmpty ? .moved(trashed) : .partiallyMoved(trashed, failures: failures)
    }

    /// A file in `folder` that shares `file`'s stem with the counterpart source extension (`.arw` for a merge document,
    /// `.argentmerge` for a raw), which would otherwise resolve to the same sidecar paths.
    static func sameStemCounterpart(of file: URL, in folder: URL) -> URL? {
        let stem = file.deletingPathExtension().lastPathComponent.lowercased()
        let counterpartExtension = MergeDocument.isDocument(file) ? "arw" : MergeDocument.fileExtension
        let entries = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        guard let name = entries.first(where: {
            let entry = URL(fileURLWithPath: $0)
            return entry.pathExtension.lowercased() == counterpartExtension
                && entry.deletingPathExtension().lastPathComponent.lowercased() == stem
        }) else { return nil }
        return folder.appendingPathComponent(name)
    }

    /// Whether `file` exclusively owns the `.argent`/`.argentmasks`/`.argentpatches` paths beside it. When no same-stem
    /// counterpart source exists in the same folder, ownership is uncontested; when one does, only a readable `.argent`
    /// sidecar whose `raw.fileName` names `file` establishes ownership, so separating, moving or trashing one never
    /// touches the other's sidecars.
    static func ownsCompanions(of file: URL) -> Bool {
        guard sameStemCounterpart(of: file, in: file.deletingLastPathComponent()) != nil else { return true }
        let sidecar = RecipeStore.besideRaw(file)
        guard let data = try? Data(contentsOf: sidecar), let recipe = try? Recipe.decodeStrict(data) else { return false }
        return recipe.raw.fileName.lowercased() == file.lastPathComponent.lowercased()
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

    /// Records `identifier` for `file` at its current inode under digest `sha256`, returning an undo closure that restores
    /// the arrival file as it was before. Used when rewriting a merge document so a moved frame keeps its arrival identity.
    static func recordArrival(identifier: String, sha256: String, for file: URL) throws -> () -> Void {
        try prepareArrival((identifier, sha256), from: file, to: file)
    }

    static func removeArrival(beside raw: URL, verified: SourceDigests.Verified) throws {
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

import Foundation

public enum FrameFiles {
    public struct CompanionFailure: Sendable, Equatable {
        public let file: URL
        public let message: String

        public init(file: URL, message: String) {
            self.file = file
            self.message = message
        }
    }

    public enum Outcome: Sendable, Equatable {
        case moved(URL)
        case partiallyMoved(URL, failures: [CompanionFailure])
        case nameTaken
        case failed(String)

        public var isMoved: Bool {
            switch self {
            case .moved, .partiallyMoved: true
            case .nameTaken, .failed: false
            }
        }

        public var failures: [CompanionFailure] {
            if case .partiallyMoved(_, let failures) = self { return failures }
            return []
        }
    }

    public static func companions(of raw: URL) -> [URL] {
        [RecipeStore.besideRaw(raw), RecipeStore.masksBesideRaw(raw), RecipeStore.patchesBesideRaw(raw)]
    }

    public static func members(of file: URL) throws -> [URL] {
        guard MergeDocument.isDocument(file) else { return [] }
        let named = try MergeDocument.read(file).memberURLs(beside: file)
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

    public static func files(of file: URL) throws -> [URL] {
        try ([file] + companions(of: file)) + members(of: file).flatMap { [$0] + companions(of: $0) }
    }

    public static func move(_ raws: [URL], into folder: URL) -> [Outcome] {
        guard !raws.isEmpty else { return [] }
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

    private static func relocateRecorded(_ file: URL, to target: URL, arrival: String) throws {
        let verified = try SourceDigests.shared.digest(of: file)
        try relocate(file, to: target, arrival: (arrival, verified.sha256))
        try? removeArrival(beside: file, verified: verified)
    }

    /// Moves each of `raws` to the Trash with its companions, where Finder's Put Back returns them, and says what came
    /// of each, in their order. The arrival record stays in the roll so Put Back recovers the same arrival.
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
        let volume: String?
        let name: String
        let arrivedAt: Date
    }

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

    public static func isIncoming(_ recipe: Recipe, for frame: Frame) -> Bool {
        arrival(of: frame.url, sha256: recipe.raw.sha256).map { $0 != recipe.rollArrival } ?? false
    }

    private static func arrivalFile(beside raw: URL, sha256: String) -> URL {
        raw.deletingLastPathComponent().appendingPathComponent(arrivalFilePrefix + sha256)
    }

    private static func prepareArrival(_ arrival: (identifier: String, sha256: String), from raw: URL, to target: URL) throws -> () -> Void {
        guard let inode = SourceStamp.of(raw)?.inode else { throw CocoaError(.fileReadUnknown) }
        let name = target.lastPathComponent, volume = SourceDigests.volumeName(of: target.deletingLastPathComponent())
        let file = arrivalFile(beside: target, sha256: arrival.sha256)
        let previous = try arrivals(at: file)
        var entries = previous.filter { !(volume != nil && $0.inode == inode && $0.volume == volume) && $0.name != name }
        entries.append(Arrival(identifier: arrival.identifier, inode: inode, volume: volume, name: name, arrivedAt: Date()))
        try writeArrivals(entries, to: file)
        return { try? writeArrivals(previous, to: file) }
    }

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

    public static func systemTrash(_ file: URL) throws -> URL {
        if ProcessInfo.isRunningTests { fatalError("A test moved \(file.lastPathComponent) to the Trash: give FrameFiles.trash a folder of its own") }
        var trashed: NSURL?
        try FileManager.default.trashItem(at: file, resultingItemURL: &trashed)
        return (trashed as URL?) ?? file
    }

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

import ArgentCore
import Foundation

/// One frame of a roll, with what its header says: a raw file, or a merged frame, a bracket's raws merged into one
/// (`MergeDocument`, docs/bracket-merge-plan.md, section 3.5). A merged frame's file is its merge document, its header is
/// its base's, and it takes its base's place in capture order.
public struct Frame: Sendable, Identifiable, Equatable {
    /// Position in capture order, from 0.
    public let id: Int
    /// The frame's file: its raw, or a merged frame's merge document. What is kept of a frame by its file is kept by this:
    /// its recipe beside it, its source stamp and SHA-256, its flag, its develops.
    public let url: URL
    /// The raw's header; a merged frame's base's.
    public let info: ARWFrameInfo
    /// A merged frame's document and members; `nil` for a raw.
    public let merge: Merge?

    /// A merged frame's document and the raws it names, each with its header, in the document's order: every member,
    /// those left out of the merge too, which are hidden from the roll with the others.
    public struct Merge: Sendable, Equatable {
        public struct Member: Sendable, Equatable {
            public let url: URL
            public let info: ARWFrameInfo

            public init(url: URL, info: ARWFrameInfo) {
                self.url = url
                self.info = info
            }
        }

        public let document: MergeDocument
        public let members: [Member]

        public init(document: MergeDocument, members: [Member]) {
            precondition(members.count == document.members.count, "a member for each of the document's")
            self.document = document
            self.members = members
        }

        public var base: Member { members[document.base] }
    }

    public init(id: Int, url: URL, info: ARWFrameInfo, merge: Merge? = nil) {
        self.id = id
        self.url = url
        self.info = info
        self.merge = merge
    }

    /// The same frame at `id`, as when the frames before it leave the roll.
    public func renumbered(_ id: Int) -> Frame { Frame(id: id, url: url, info: info, merge: merge) }

    /// The same frame with `info` read again from its raw, or its base's.
    public func reading(_ info: ARWFrameInfo) -> Frame { Frame(id: id, url: url, info: info, merge: merge) }

    public var isMerged: Bool { merge != nil }

    /// The frame's raws: its own, or every member of a merged frame, in the document's order. What leaves the roll with
    /// it, what Show RAW in Finder shows, what the import record counts.
    public var rawURLs: [URL] { merge.map { $0.members.map(\.url) } ?? [url] }

    /// The raw whose header `info` is, and whose embedded previews stand for the frame until its pixels are made: its own,
    /// or a merged frame's base.
    public var baseURL: URL { merge?.base.url ?? url }

    /// Every file the frame is made from: its own, or a merged frame's document and then its members. A change to any of
    /// them is a change to the frame (`RollModel.watchSources`).
    public var sourceURLs: [URL] { merge.map { [url] + $0.members.map(\.url) } ?? [url] }

    /// The file name without its extension: the camera's for a raw, `DSC04101-merged` for a merged frame, which is also
    /// its developed file's name.
    public var name: String { url.deletingPathExtension().lastPathComponent }

    /// The frame's own grain, the same on every render of it: a merged frame's from its own name and its base's capture
    /// time (docs/bracket-merge-plan.md, section 3.4).
    public var grainSeed: UInt32 { GrainModel.seed(name: url.lastPathComponent, captureDate: info.captureDate) }
}

/// A merge document of a roll that cannot be one frame, and why. Its members that are there show as frames of their own.
public struct BrokenMerge: Sendable, Equatable {
    public enum Problem: Sendable, Equatable {
        /// The member is not in the document's folder, or its header cannot be read.
        case missing
        /// The member is there, but another size, capture time or SHA-256 than the document records.
        case changed
        /// The member belongs to the merged frame of `document`, whose name sorts first: a raw is in one merged frame.
        case claimed(by: URL)
        /// The document is not one this version can read: a later version's, or damaged. It is left as it is.
        case unreadable(MergeDocument.ReadFailure)
    }

    public let document: URL
    /// The member's file name as the document gives it; `nil` when the document itself cannot be read.
    public let member: String?
    public let problem: Problem

    public init(document: URL, member: String?, problem: Problem) {
        self.document = document
        self.member = member
        self.problem = problem
    }

    /// The merged frame's name, `DSC04101-merged`.
    public var name: String { document.deletingPathExtension().lastPathComponent }

    /// What a notice says of it (docs/bracket-merge-plan.md, section 4.4).
    public var line: String {
        let member = (self.member as NSString?)?.deletingPathExtension ?? ""
        switch problem {
        case .missing: return "\(name) needs \(member), which is not in the roll"
        case .changed: return "\(name) needs \(member) as it was merged, and it has changed"
        case .claimed(let other): return "\(name) needs \(member), which is in \(other.deletingPathExtension().lastPathComponent)"
        case .unreadable(.newerVersion): return "\(name) was made by a newer Argent"
        case .unreadable: return "\(name) could not be read"
        }
    }
}

/// A folder or card of ARW files, in capture order.
public struct Roll: Sendable {
    public let folder: URL
    public let frames: [Frame]
    /// ARW files whose headers could not be read; they are left out of `frames`.
    public let unreadable: [URL]
    /// Merge documents that are not frames, each with a member that keeps it from being one, in the documents' name order.
    public let brokenMerges: [BrokenMerge]

    public init(folder: URL, frames: [Frame], unreadable: [URL] = [], brokenMerges: [BrokenMerge] = []) {
        self.folder = folder
        self.frames = frames
        self.unreadable = unreadable
        self.brokenMerges = brokenMerges
    }

    /// The same roll with `frames` in place of its own, as when frames leave it or a header is read again.
    public func replacing(frames: [Frame]) -> Roll {
        Roll(folder: folder, frames: frames, unreadable: unreadable, brokenMerges: brokenMerges)
    }

    /// The folder's name, or the volume's for a card.
    public var name: String { folder.lastPathComponent }

    /// The raws the roll's frames are made of, a merged frame's members each: what the import record counts
    /// (`LibraryRoll.frameCount`), where `frames.count` counts what the roll shows.
    public var rawCount: Int { frames.reduce(0) { $0 + $1.rawURLs.count } }
}

public enum RollScanner {
    /// Deep enough for a card, whose raws sit in DCIM/100MSDCF.
    public static let maximumDepth = 4

    /// The ARW files under `folder`, any case of the extension, skipping hidden files and
    /// AppleDouble companions, no deeper than `maximumDepth`. A roll folder that is itself a
    /// symbolic link is followed (the enumerator would list nothing under it); links inside
    /// the roll are not. A merged frame's members are among them: these are the roll's raws, not its frames.
    public static func rawFiles(in folder: URL) -> [URL] {
        var files: [URL] = []
        visitRawFiles(in: folder, while: { true }) { url, _ in files.append(url) }
        return files
    }

    /// The merge documents under `folder` (`MergeDocument`), by the raws' rules of depth and of hidden files.
    public static func mergeDocuments(in folder: URL) -> [URL] {
        var files: [URL] = []
        visitFiles(in: folder, extensions: [MergeDocument.fileExtension], while: { true }) { url, _ in files.append(url) }
        return files
    }

    /// Shares the roll's depth and file rules with callers that also need prefetched metadata.
    @discardableResult
    static func visitRawFiles(in folder: URL, including properties: Set<URLResourceKey> = [],
                              while shouldContinue: () throws -> Bool,
                              _ visit: (URL, URLResourceValues) -> Void) rethrows -> Bool {
        try visitFiles(in: folder, including: properties, extensions: ["arw"], while: shouldContinue, visit)
    }

    /// The regular files under `folder` whose extension, in lower case, is one of `extensions`, by the roll's rules.
    @discardableResult
    private static func visitFiles(in folder: URL, including properties: Set<URLResourceKey> = [], extensions: Set<String>,
                                   while shouldContinue: () throws -> Bool,
                                   _ visit: (URL, URLResourceValues) -> Void) rethrows -> Bool {
        let keys = properties.union([.isRegularFileKey])
        var complete = true
        guard let enumerator = FileManager.default.enumerator(
            at: folder.resolvingSymlinksInPath(), includingPropertiesForKeys: Array(keys),
            options: [.skipsHiddenFiles, .skipsPackageDescendants],
            errorHandler: { _, _ in
                complete = false
                return true
            })
        else { return false }
        for case let url as URL in enumerator {
            guard try shouldContinue() else { break }
            if enumerator.level > maximumDepth {
                enumerator.skipDescendants()
                continue
            }
            guard extensions.contains(url.pathExtension.lowercased()), !url.lastPathComponent.hasPrefix("._") else { continue }
            guard let values = try? url.resourceValues(forKeys: keys), let regular = values.isRegularFile else {
                complete = false
                continue
            }
            guard regular else { continue }
            visit(url, values)
        }
        return complete
    }

    /// Reads every raw file's header under `folder` and orders the frames by capture time,
    /// to the millisecond the a7 IV writes in SubSecTimeOriginal, then by path within the roll
    /// for frames taken in the same millisecond or with no time: the DCF folder before the file
    /// name, since a camera that numbers past DSC09999 starts again at DSC00001 in the next folder.
    /// Cancelling the task stops the reading between files; the roll then has only the frames read before.
    ///
    /// The merge documents under `folder` are read too (`mergeFrames`): a document whose members are all there and
    /// unchanged is one frame in their place, and one that is not is in `brokenMerges`. A folder with no document scans as
    /// it did before merged frames.
    public static func scan(_ folder: URL, digests: SourceDigests = .shared) async -> Roll {
        var files: [URL] = [], documents: [URL] = []
        visitFiles(in: folder, extensions: ["arw", MergeDocument.fileExtension], while: { true }) { url, _ in
            if MergeDocument.isDocument(url) { documents.append(url) } else { files.append(url) }
        }
        // Headers are a few small reads each; read them in parallel in a handful of chunks.
        let chunkSize = max(1, (files.count + 2 * ProcessInfo.processInfo.activeProcessorCount - 1)
                                / (2 * ProcessInfo.processInfo.activeProcessorCount))
        let chunks = stride(from: 0, to: files.count, by: chunkSize).map { Array(files[$0..<min(files.count, $0 + chunkSize)]) }
        let results = await withTaskGroup(of: [(URL, ARWFrameInfo?)].self) { group in
            for chunk in chunks {
                group.addTask {
                    var read: [(URL, ARWFrameInfo?)] = []
                    for url in chunk where !Task.isCancelled { read.append((url, try? ARWFrameInfo.read(from: url))) }
                    return read
                }
            }
            var all: [(URL, ARWFrameInfo?)] = []
            for await part in group { all += part }
            return all
        }
        let readable = results.compactMap { url, info in info.map { (url, $0) } }
        let (frames, broken) = mergeFrames(readable, documents: Task.isCancelled ? [] : documents, digests: digests)
        let ordered = frames.sorted { capturedBefore($0.baseURL, at: $0.info.captureDate, $1.baseURL, at: $1.info.captureDate) }
        return Roll(folder: folder,
                    frames: ordered.enumerated().map { $0.element.renumbered($0.offset) },
                    unreadable: results.filter { $0.1 == nil }.map(\.0).sorted { $0.path < $1.path },
                    brokenMerges: broken)
    }

    /// The roll's frames from its readable raws and its merge documents, in no particular order, and the documents that
    /// are not frames. Documents are taken in their names' order (`localizedStandardCompare`, as Finder sorts them), so
    /// when two claim one raw the one whose name sorts first stands. A document stands when it can be read and each of its
    /// members is a raw beside it, read, whole as far as can be told without reading it (`isUnchanged`), and in no
    /// merged frame that stood before it; it is then one frame, at its base's header, and its members, those left out of
    /// the merge too, are not frames of their own. One that does not stand claims nothing, and its members are frames.
    static func mergeFrames(_ raws: [(URL, ARWFrameInfo)], documents: [URL],
                            digests: SourceDigests) -> (frames: [Frame], broken: [BrokenMerge]) {
        guard !documents.isEmpty else { return (raws.map { Frame(id: 0, url: $0.0, info: $0.1) }, []) }
        // A member is found beside its document by name, in any case, as a Mac's volumes find a file.
        func key(_ url: URL) -> String { url.deletingLastPathComponent().path + "/" + url.lastPathComponent.lowercased() }
        let byKey = Dictionary(raws.map { (key($0.0), $0) }, uniquingKeysWith: { a, _ in a })
        let sorted = documents.sorted {
            switch $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) {
            case .orderedAscending: true
            case .orderedDescending: false
            case .orderedSame: $0.path < $1.path
            }
        }
        var claimed: [String: URL] = [:]
        var merged: [Frame] = []
        var broken: [BrokenMerge] = []
        for url in sorted {
            let document: MergeDocument
            do {
                document = try MergeDocument.read(url)
            } catch {
                broken.append(BrokenMerge(document: url, member: nil,
                                          problem: .unreadable(error as? MergeDocument.ReadFailure ?? .invalid(error.localizedDescription))))
                continue
            }
            var members: [Frame.Merge.Member] = [], problems: [BrokenMerge] = []
            for (member, place) in zip(document.members, document.memberURLs(beside: url)) {
                let found = byKey[key(place)]
                if let found, let owner = claimed[key(found.0)] {
                    problems.append(BrokenMerge(document: url, member: member.fileName, problem: .claimed(by: owner)))
                } else if let found, let stamp = SourceStamp.of(found.0) {
                    if member.isUnchanged(found.0, info: found.1, stamp: stamp, digests: digests) {
                        members.append(Frame.Merge.Member(url: found.0, info: found.1))
                    } else {
                        problems.append(BrokenMerge(document: url, member: member.fileName, problem: .changed))
                    }
                } else {
                    problems.append(BrokenMerge(document: url, member: member.fileName, problem: .missing))
                }
            }
            guard problems.isEmpty else {
                broken += problems
                continue
            }
            for member in members { claimed[key(member.url)] = url }
            let merge = Frame.Merge(document: document, members: members)
            merged.append(Frame(id: 0, url: url, info: merge.base.info, merge: merge))
        }
        let ordinary = raws.filter { claimed[key($0.0)] == nil }.map { Frame(id: 0, url: $0.0, info: $0.1) }
        return (ordinary + merged, broken)
    }

    /// Whether the raw at `a`, taken at `aDate`, comes before the one at `b`, taken at `bDate`, in a roll's order:
    /// the earlier capture first, frames with no time after those with one, then by path, as `scan` describes.
    static func capturedBefore(_ a: URL, at aDate: Date?, _ b: URL, at bDate: Date?) -> Bool {
        switch (aDate, bDate) {
        case let (x?, y?) where x != y: return x < y
        case (.some, nil): return true
        case (nil, .some): return false
        default: return a.path.localizedStandardCompare(b.path) == .orderedAscending
        }
    }
}

extension URL {
    /// The path with symbolic links resolved, so two spellings of one folder compare equal:
    /// a folder reached through a bookmark comes back as /private/tmp/x where the recipe that
    /// named it says /tmp/x. Components that do not exist are kept as they are.
    public var canonicalPath: String { standardizedFileURL.resolvingSymlinksInPath().path }
}

extension String {
    /// `canonicalPath` of the file path this string is.
    public var canonicalPath: String { URL(fileURLWithPath: self).canonicalPath }
}

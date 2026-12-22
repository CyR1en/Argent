import ArgentCore
import Foundation

public struct Frame: Sendable, Identifiable, Equatable {
    public let id: Int
    public let url: URL
    public let info: ARWFrameInfo
    public let merge: Merge?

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

    public func renumbered(_ id: Int) -> Frame { Frame(id: id, url: url, info: info, merge: merge) }

    public func reading(_ info: ARWFrameInfo) -> Frame { Frame(id: id, url: url, info: info, merge: merge) }

    public var isMerged: Bool { merge != nil }

    public var rawURLs: [URL] { merge.map { $0.members.map(\.url) } ?? [url] }

    public var baseURL: URL { merge?.base.url ?? url }

    public var sourceURLs: [URL] { merge.map { [url] + $0.members.map(\.url) } ?? [url] }

    public var name: String { url.deletingPathExtension().lastPathComponent }

    public var grainSeed: UInt32 { GrainModel.seed(name: url.lastPathComponent, captureDate: info.captureDate) }
}

public struct BrokenMerge: Sendable, Equatable {
    public enum Problem: Sendable, Equatable {
        case missing
        case changed
        case claimed(by: URL)
        case unreadable(MergeDocument.ReadFailure)
    }

    public let document: URL
    public let member: String?
    public let problem: Problem

    public init(document: URL, member: String?, problem: Problem) {
        self.document = document
        self.member = member
        self.problem = problem
    }

    public var name: String { document.deletingPathExtension().lastPathComponent }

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

public struct Roll: Sendable {
    public let folder: URL
    public let frames: [Frame]
    public let unreadable: [URL]
    public let brokenMerges: [BrokenMerge]

    public init(folder: URL, frames: [Frame], unreadable: [URL] = [], brokenMerges: [BrokenMerge] = []) {
        self.folder = folder
        self.frames = frames
        self.unreadable = unreadable
        self.brokenMerges = brokenMerges
    }

    public func replacing(frames: [Frame]) -> Roll {
        Roll(folder: folder, frames: frames, unreadable: unreadable, brokenMerges: brokenMerges)
    }

    public var name: String { folder.lastPathComponent }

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

    public static func mergeDocuments(in folder: URL) -> [URL] {
        var files: [URL] = []
        visitFiles(in: folder, extensions: [MergeDocument.fileExtension], while: { true }) { url, _ in files.append(url) }
        return files
    }

    @discardableResult
    static func visitRawFiles(in folder: URL, including properties: Set<URLResourceKey> = [],
                              while shouldContinue: () throws -> Bool,
                              _ visit: (URL, URLResourceValues) -> Void) rethrows -> Bool {
        try visitFiles(in: folder, including: properties, extensions: ["arw"], while: shouldContinue, visit)
    }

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
    public static func scan(_ folder: URL, digests: SourceDigests = .shared) async -> Roll {
        var files: [URL] = [], documents: [URL] = []
        visitFiles(in: folder, extensions: ["arw", MergeDocument.fileExtension], while: { true }) { url, _ in
            if MergeDocument.isDocument(url) { documents.append(url) } else { files.append(url) }
        }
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

    static func mergeFrames(_ raws: [(URL, ARWFrameInfo)], documents: [URL],
                            digests: SourceDigests) -> (frames: [Frame], broken: [BrokenMerge]) {
        guard !documents.isEmpty else { return (raws.map { Frame(id: 0, url: $0.0, info: $0.1) }, []) }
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
    public var canonicalPath: String { standardizedFileURL.resolvingSymlinksInPath().path }

    /// Inside a Trash: `.Trash` in the home folder and in iCloud Drive, `.Trashes` on every other volume.
    public var isInTrash: Bool {
        !Set(URL(fileURLWithPath: canonicalPath).pathComponents).isDisjoint(with: [".Trash", ".Trashes"])
    }
}

extension String {
    public var canonicalPath: String { URL(fileURLWithPath: self).canonicalPath }
}

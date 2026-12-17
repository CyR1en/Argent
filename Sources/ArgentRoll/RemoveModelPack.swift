import ArgentCore
import Foundation

public struct RemoveModelPack: ModelPack {
    public struct Part: Sendable, Equatable {
        public var url: URL
        public var bytes: Int64
        public var sha256: String

        public init(url: URL, bytes: Int64, sha256: String) {
            self.url = url
            self.bytes = bytes
            self.sha256 = sha256
        }
    }

    public typealias Failure = MaskModelPack.Failure
    public typealias Step = MaskModelPack.Step

    public var version: Int
    public var parts: [Part]
    public var installedBytes: Int64
    var textStatesSHA256 = ObjectClearFolder.textStatesSHA256

    public var bytes: Int64 { parts.reduce(0) { $0 + $1.bytes } }

    public static let licencesFolder = "Remove Licences"
    static let stagingFolder = ".remove-model-download"
    /// The largest part `scripts/build-remove-model.zsh` cuts: under the 2 GiB a GitHub release takes for one file.
    public static let partLimit: Int64 = 1_900_000_000

    public static let current = RemoveModelPack(
        version: 1,
        parts: RemoveModelPackPins.parts.enumerated().map { index, pin in
            Part(url: URL(string: "https://github.com/CyR1en/Argent/releases/download/remove-model-1/argent-remove-model-1.aar.part\(index + 1)")!,
                 bytes: pin.bytes, sha256: pin.sha256)
        },
        installedBytes: RemoveModelPackPins.installedBytes)

    public static var installedFolder: URL { MaskModelPack.installedFolder }

    public static let names: [String] = ObjectClearFolder.names + [licencesFolder]

    public init(version: Int, parts: [Part], installedBytes: Int64) {
        self.version = version
        self.parts = parts
        self.installedBytes = installedBytes
    }

    public func install(into folder: URL, step: @escaping @Sendable (Step) -> Void = { _ in }) async throws {
        let manager = FileManager.default
        do { try manager.createDirectory(at: folder, withIntermediateDirectories: true) } catch {
            throw Failure.install("the Models folder could not be created: \(error.localizedDescription)")
        }
        let work = folder.appendingPathComponent(Self.stagingFolder, isDirectory: true)
        Self.keepOnlyParts(in: work, count: parts.count)
        do { try manager.createDirectory(at: work, withIntermediateDirectories: true) } catch {
            throw Failure.install("a temporary folder could not be created: \(error.localizedDescription)")
        }
        do {
            try await fetchAndPlace(into: folder, work: work, step: step)
            Self.clear(work)
        } catch let failure as Failure {
            Self.keepOnlyParts(in: work, count: parts.count)
            throw failure
        } catch {
            Self.clear(work)
            throw error
        }
    }

    private func fetchAndPlace(into folder: URL, work: URL, step: @escaping @Sendable (Step) -> Void) async throws {
        let manager = FileManager.default
        let total = bytes
        guard !parts.isEmpty, total > 0 else { throw Failure.download("this build names no file to download") }

        var whole = Set<Int>()
        for (index, part) in parts.enumerated() {
            let file = Self.partFile(index, in: work)
            guard (try? manager.attributesOfItem(atPath: file.path)) != nil else { continue }
            let size = (try? manager.attributesOfItem(atPath: file.path)[.size] as? Int64) ?? -1
            if size == part.bytes, (try? MaskModelPack.sha256(of: file)) == part.sha256 {
                whole.insert(index)
                Self.discardResume(index, in: work)
            } else {
                try Task.checkCancellation()
                try? manager.removeItem(at: file)
            }
        }
        try Task.checkCancellation()

        let have = whole.reduce(Int64(0)) { $0 + parts[$1].bytes }
        let free = (try? folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage) ?? .max
        let needed = total - have + installedBytes
        if free < needed { throw Failure.noRoom(needed: needed, free: free) }

        var done = have
        step(.downloading(Double(done) / Double(total)))
        for (index, part) in parts.enumerated() where !whole.contains(index) {
            let arriving = work.appendingPathComponent("\(Self.partPrefix)\(index + 1).download")
            try? manager.removeItem(at: arriving)
            let before = done
            let progress: @Sendable (Double) -> Void = { fraction in
                step(.downloading((Double(before) + fraction * Double(part.bytes)) / Double(total)))
            }
            let kept = Self.resumeFile(index, in: work)
            let resume = DownloadResume(try? Data(contentsOf: kept))
            let takesUp = !resume.isEmpty
            do {
                do {
                    try await MaskModelPack.fetch(part.url, to: arriving, resume: resume, progress: progress)
                } catch is Failure where takesUp && resume.isEmpty {
                    try Task.checkCancellation()
                    try? manager.removeItem(at: arriving)
                    try await MaskModelPack.fetch(part.url, to: arriving, resume: resume, progress: progress)
                }
                try? manager.removeItem(at: kept)
            } catch {
                if let partial = resume.take() {
                    do { try partial.write(to: kept, options: .atomic) } catch { DownloadResume.discard(partial) }
                } else {
                    try? manager.removeItem(at: kept)
                }
                throw error
            }
            try Task.checkCancellation()
            let size = (try? manager.attributesOfItem(atPath: arriving.path)[.size] as? Int64) ?? -1
            guard size == part.bytes else {
                try? manager.removeItem(at: arriving)
                throw Failure.notThePinnedFile("part \(index + 1) of \(parts.count) is \(size) bytes, not \(part.bytes)")
            }
            let digest: String
            do { digest = try MaskModelPack.sha256(of: arriving) } catch is CancellationError { throw CancellationError() } catch {
                throw Failure.notThePinnedFile("part \(index + 1) of \(parts.count) could not be read: \(error.localizedDescription)")
            }
            guard digest == part.sha256 else {
                try? manager.removeItem(at: arriving)
                throw Failure.notThePinnedFile("part \(index + 1) of \(parts.count) has SHA-256 \(digest.prefix(12))…, not \(part.sha256.prefix(12))…")
            }
            do { try manager.moveItem(at: arriving, to: Self.partFile(index, in: work)) } catch {
                throw Failure.install("a downloaded part could not be kept: \(error.localizedDescription)")
            }
            done += part.bytes
            step(.downloading(Double(done) / Double(total)))
        }
        try Task.checkCancellation()

        step(.checking)
        let archive = work.appendingPathComponent("pack.aar")
        try Self.join(parts.indices.map { Self.partFile($0, in: work) }, into: archive, isCancelled: { Task.isCancelled })
        try Task.checkCancellation()

        step(.unpacking)
        let unpacked = work.appendingPathComponent("unpacked", isDirectory: true)
        try MaskModelPack.extract(archive, into: unpacked, isCancelled: { Task.isCancelled })
        try? manager.removeItem(at: archive)
        try Task.checkCancellation()

        do {
            try ObjectClearFolder(directory: unpacked).verify(textStatesSHA256: textStatesSHA256, isCancelled: { Task.isCancelled })
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw Failure.notThePinnedModel(String(describing: error))
        }
        var isLicencesDirectory: ObjCBool = false
        let stagedLicences = unpacked.appendingPathComponent(Self.licencesFolder)
        guard manager.fileExists(atPath: stagedLicences.path, isDirectory: &isLicencesDirectory), isLicencesDirectory.boolValue else {
            throw Failure.notThePinnedModel("the licence texts (\(Self.licencesFolder)) are missing")
        }
        try Task.checkCancellation()

        let names = [Self.licencesFolder] + ObjectClearFolder.names
        let previous = work.appendingPathComponent("previous", isDirectory: true)
        var placed: [String] = [], setAside: [String] = []
        do {
            try manager.createDirectory(at: previous, withIntermediateDirectories: true)
            for name in names {
                let target = folder.appendingPathComponent(name)
                // Not `fileExists`, which follows a symbolic link and misses a broken one.
                if (try? manager.attributesOfItem(atPath: target.path)) != nil {
                    try manager.moveItem(at: target, to: previous.appendingPathComponent(name))
                    setAside.append(name)
                }
                try manager.moveItem(at: unpacked.appendingPathComponent(name), to: target)
                placed.append(name)
            }
        } catch {
            for name in placed { try? manager.removeItem(at: folder.appendingPathComponent(name)) }
            for name in setAside { try? manager.moveItem(at: previous.appendingPathComponent(name), to: folder.appendingPathComponent(name)) }
            throw Failure.install("could not put the model in place: \(error.localizedDescription)")
        }
        step(.done)
    }

    public static func sweepStaging(in folder: URL) {
        clear(folder.appendingPathComponent(stagingFolder, isDirectory: true))
    }

    public static func remove(from folder: URL) throws {
        let manager = FileManager.default
        for name in names {
            let target = folder.appendingPathComponent(name)
            if (try? manager.attributesOfItem(atPath: target.path)) != nil { try manager.removeItem(at: target) }
        }
        sweepStaging(in: folder)
    }

    private static let partPrefix = "part-"

    static func partFile(_ index: Int, in work: URL) -> URL {
        work.appendingPathComponent("\(partPrefix)\(index + 1)")
    }

    static func resumeFile(_ index: Int, in work: URL) -> URL {
        work.appendingPathComponent("\(partPrefix)\(index + 1).resume")
    }

    static func discardResume(_ index: Int, in work: URL) {
        let file = resumeFile(index, in: work)
        guard let data = try? Data(contentsOf: file) else { return }
        DownloadResume.discard(data)
        try? FileManager.default.removeItem(at: file)
    }

    static func keepOnlyParts(in work: URL, count: Int) {
        let manager = FileManager.default
        guard let entries = try? manager.contentsOfDirectory(atPath: work.path) else { return }
        let kept = Set((0..<count).flatMap { [partFile($0, in: work).lastPathComponent, resumeFile($0, in: work).lastPathComponent] })
        var left = 0
        for name in entries {
            if kept.contains(name) { left += 1 } else { try? manager.removeItem(at: work.appendingPathComponent(name)) }
        }
        if left == 0 { try? manager.removeItem(at: work) }
    }

    static func clear(_ work: URL) {
        let manager = FileManager.default
        for name in (try? manager.contentsOfDirectory(atPath: work.path)) ?? [] where name.hasSuffix(".resume") {
            if let data = try? Data(contentsOf: work.appendingPathComponent(name)) { DownloadResume.discard(data) }
        }
        try? manager.removeItem(at: work)
    }

    static func join(_ files: [URL], into archive: URL, isCancelled: () -> Bool) throws {
        let manager = FileManager.default
        guard let first = files.first else { throw Failure.unpack("there is nothing to join") }
        do {
            try? manager.removeItem(at: archive)
            try manager.moveItem(at: first, to: archive)
            let out = try FileHandle(forWritingTo: archive)
            defer { try? out.close() }
            try out.seekToEnd()
            for file in files.dropFirst() {
                let part = try FileHandle(forReadingFrom: file)
                defer { try? part.close() }
                while true {
                    if isCancelled() { throw CancellationError() }
                    let ended: Bool = try autoreleasepool {
                        guard let chunk = try part.read(upToCount: 8 << 20), !chunk.isEmpty else { return true }
                        try out.write(contentsOf: chunk)
                        return false
                    }
                    if ended { break }
                }
                try manager.removeItem(at: file)
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw Failure.unpack("the parts could not be joined: \(error.localizedDescription)")
        }
    }
}

public enum RemoveModelInstallState: Equatable, Sendable {
    case bundled
    case downloaded
    case notInstalled(hasDownloadedFiles: Bool)

    public static let notInstalled = Self.notInstalled(hasDownloadedFiles: false)

    public var isInstalled: Bool {
        switch self {
        case .bundled, .downloaded: true
        case .notInstalled: false
        }
    }

    public var canDownload: Bool { !isInstalled }

    public var canRemove: Bool {
        switch self {
        case .downloaded: true
        case .bundled: false
        case .notInstalled(let hasFiles): hasFiles
        }
    }
}

public struct RemoveModelFolders: Sendable, Equatable {
    public var bundled: URL?
    public var downloaded: URL

    public init(bundled: URL?, downloaded: URL) {
        self.bundled = bundled
        self.downloaded = downloaded
    }

    public var model: URL? {
        ([bundled, downloaded] as [URL?]).compactMap(\.self).first { ObjectClearFolder(directory: $0).isWhole }
    }

    public var state: RemoveModelInstallState {
        if let bundled, ObjectClearFolder(directory: bundled).isWhole { return .bundled }
        if ObjectClearFolder(directory: downloaded).isWhole { return .downloaded }
        let manager = FileManager.default
        let hasFiles = RemoveModelPack.names.contains { (try? manager.attributesOfItem(atPath: downloaded.appendingPathComponent($0).path)) != nil }
        return .notInstalled(hasDownloadedFiles: hasFiles)
    }
}

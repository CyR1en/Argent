import ArgentCore
import Foundation

/// Remove's model as one optional download: ObjectClear's four graphs and the prompt's fixed states (`ObjectClearFolder`), with
/// their licence texts. The public app carries none of it; the Remove tab offers this pack until the model is installed, after
/// the user has read its licence screen (`RemoveModelSheet`), as Sky, Subject and Background offer the mask models
/// (`MaskModelPack`).
///
/// The pack is one Apple Archive that `scripts/build-remove-model.zsh` makes from `build/models`, 5.5 GB of it one file, the
/// UNet's. A GitHub release takes no file of 2 GiB or more, so the archive is uploaded cut into parts, each pinned here by URL,
/// size and SHA-256; joined end to end they are the archive again, and every graph in it is read and held against the pins
/// (`ObjectClearFolder.verify`) before anything is put in place. Installed in Application Support's `Models` folder, beside the
/// mask models, where the app looks after its own (`RemoveModelFolders`).
///
/// A download that fails keeps the parts it finished and what had arrived of the part it was on, so trying again goes on from
/// where it stopped; one that is stopped, or whose app quits, leaves nothing.
public struct RemoveModelPack: ModelPack {
    /// One file of the download: a release asset.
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
    /// The archive's parts, in order.
    public var parts: [Part]
    /// What it takes on disk once unpacked.
    public var installedBytes: Int64
    /// The SHA-256 the unpacked text states must have: the recipe's, and a suite's own for a pack of made-up files.
    var textStatesSHA256 = ObjectClearFolder.textStatesSHA256

    /// Every part's size together: what is downloaded.
    public var bytes: Int64 { parts.reduce(0) { $0 + $1.bytes } }

    /// The licence texts' folder inside the pack and the installed folder. Its own, not the mask models' `Licences`: each pack
    /// replaces and removes its own texts and never the other's.
    public static let licencesFolder = "Remove Licences"
    /// The folder a download works in, beside the installed models. Not `.install-…`, which the mask models' download sweeps as its own.
    static let stagingFolder = ".remove-model-download"
    /// The largest part `scripts/build-remove-model.zsh` cuts: under the 2 GiB a GitHub release takes for one file.
    public static let partLimit: Int64 = 1_900_000_000

    /// The pack this build of Argent installs: `scripts/build-remove-model.zsh` made it from the model these pins name (version 1
    /// on 2026-11-30), and its parts are the assets of the release `remove-model-<version>`.
    public static let current = RemoveModelPack(
        version: 1,
        parts: RemoveModelPackPins.parts.enumerated().map { index, pin in
            Part(url: URL(string: "https://github.com/CyR1en/Argent/releases/download/remove-model-1/argent-remove-model-1.aar.part\(index + 1)")!,
                 bytes: pin.bytes, sha256: pin.sha256)
        },
        installedBytes: RemoveModelPackPins.installedBytes)

    /// Where the downloaded model goes: `Models` in the app's Application Support, the mask models' folder.
    public static var installedFolder: URL { MaskModelPack.installedFolder }

    /// Everything the pack puts into the folder, by name: the model's files, then its licences.
    public static let names: [String] = ObjectClearFolder.names + [licencesFolder]

    public init(version: Int, parts: [Part], installedBytes: Int64) {
        self.version = version
        self.parts = parts
        self.installedBytes = installedBytes
    }

    /// Downloads the parts, each checked against its size and SHA-256 as it arrives, joins them, unpacks the archive beside
    /// `folder`, reads every graph against the pins, then puts the licences and the model into `folder`, replacing what was
    /// there. Nothing in `folder` changes unless every check passes. Cancelling the calling task stops the download and clears
    /// its work; a failure keeps the parts that had arrived whole, and what had arrived of the part it was cut in, for the
    /// next try.
    public func install(into folder: URL, step: @escaping @Sendable (Step) -> Void = { _ in }) async throws {
        let manager = FileManager.default
        do { try manager.createDirectory(at: folder, withIntermediateDirectories: true) } catch {
            throw Failure.install("the Models folder could not be created: \(error.localizedDescription)")
        }
        let work = folder.appendingPathComponent(Self.stagingFolder, isDirectory: true)
        // What an earlier try left: its whole parts stay, to be checked below, and everything else of it goes.
        Self.keepOnlyParts(in: work, count: parts.count)
        do { try manager.createDirectory(at: work, withIntermediateDirectories: true) } catch {
            throw Failure.install("a temporary folder could not be created: \(error.localizedDescription)")
        }
        do {
            try await fetchAndPlace(into: folder, work: work, step: step)
            Self.clear(work)
        } catch let failure as Failure {
            // The parts that arrived whole are kept for Try Again. Once they are joined there are none, and nothing stays.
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

        // The parts an earlier try finished are read again: a part is kept on its bytes, never on its name.
        var whole = Set<Int>()
        for (index, part) in parts.enumerated() {
            let file = Self.partFile(index, in: work)
            guard (try? manager.attributesOfItem(atPath: file.path)) != nil else { continue }
            let size = (try? manager.attributesOfItem(atPath: file.path)[.size] as? Int64) ?? -1
            if size == part.bytes, (try? MaskModelPack.sha256(of: file)) == part.sha256 {
                whole.insert(index)
                // A whole part has nothing left to take up.
                Self.discardResume(index, in: work)
            } else {
                try Task.checkCancellation()
                try? manager.removeItem(at: file)
            }
        }
        try Task.checkCancellation()

        // Room for what is still to come and for the model unpacked beside its archive, which is the most the disk holds at once.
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
            // What an earlier try had of this part when it was cut, if it was: the download goes on from there. Its file stays
            // until the part is here or is cut again, so a launch after a crash still finds what to let go of.
            let kept = Self.resumeFile(index, in: work)
            let resume = DownloadResume(try? Data(contentsOf: kept))
            let takesUp = !resume.isEmpty
            do {
                do {
                    try await MaskModelPack.fetch(part.url, to: arriving, resume: resume, progress: progress)
                } catch is Failure where takesUp && resume.isEmpty {
                    // It could not be taken up, and nothing more arrived: the system's file of it gone, or the server's another.
                    // Once more, from the part's start.
                    try Task.checkCancellation()
                    try? manager.removeItem(at: arriving)
                    try await MaskModelPack.fetch(part.url, to: arriving, resume: resume, progress: progress)
                }
                try? manager.removeItem(at: kept)
            } catch {
                // Cut, again or for the first time: what arrived is kept for the next try. A stop keeps nothing (`fetch`), and
                // what was kept before it is used up.
                if let partial = resume.take() {
                    do { try partial.write(to: kept, options: .atomic) } catch { DownloadResume.discard(partial) }
                } else {
                    try? manager.removeItem(at: kept)
                }
                throw error
            }
            try Task.checkCancellation()
            // Checked as it arrives: a part that is not the pinned one is known before the next gigabytes are fetched.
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

        // Every check passed: the licences go in first, then the model. Each old copy moves aside into the work folder (the same
        // volume, so every move is a rename) before its new one goes in; if any move fails, the new ones come out and the old ones
        // go back.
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

    /// Removes what a download left beside the installed models: after a quit or a crash, at launch.
    public static func sweepStaging(in folder: URL) {
        clear(folder.appendingPathComponent(stagingFolder, isDirectory: true))
    }

    /// Deletes the downloaded model, its licences and whatever a download left from `folder`.
    public static func remove(from folder: URL) throws {
        let manager = FileManager.default
        for name in names {
            let target = folder.appendingPathComponent(name)
            if (try? manager.attributesOfItem(atPath: target.path)) != nil { try manager.removeItem(at: target) }
        }
        sweepStaging(in: folder)
    }

    // MARK: Parts

    private static let partPrefix = "part-"

    /// Where part `index`, whole and checked, waits for the others.
    static func partFile(_ index: Int, in work: URL) -> URL {
        work.appendingPathComponent("\(partPrefix)\(index + 1)")
    }

    /// Where what `URLSession` needs to take part `index` up again waits, after a try in which the part was cut.
    static func resumeFile(_ index: Int, in work: URL) -> URL {
        work.appendingPathComponent("\(partPrefix)\(index + 1).resume")
    }

    /// Lets go of what was kept of part `index` to take it up again, and of the system's file that holds what had arrived.
    static func discardResume(_ index: Int, in work: URL) {
        let file = resumeFile(index, in: work)
        guard let data = try? Data(contentsOf: file) else { return }
        DownloadResume.discard(data)
        try? FileManager.default.removeItem(at: file)
    }

    /// Clears `work` of everything but what the next try can use: the files named as whole parts are, and what was kept of a
    /// part that was cut. A part half moved, an archive half joined and a model half unpacked go. An empty folder goes too.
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

    /// Removes `work` and all in it, and with each part that was cut the system's file of what had arrived of it.
    static func clear(_ work: URL) {
        let manager = FileManager.default
        for name in (try? manager.contentsOfDirectory(atPath: work.path)) ?? [] where name.hasSuffix(".resume") {
            if let data = try? Data(contentsOf: work.appendingPathComponent(name)) { DownloadResume.discard(data) }
        }
        try? manager.removeItem(at: work)
    }

    /// `files` end to end as `archive`: the first is renamed, and each of the others is added to it and removed, so the disk
    /// never holds more than one part twice.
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

/// Where Remove's model stands on disk, whatever a download is doing.
public enum RemoveModelInstallState: Equatable, Sendable {
    /// Whole in the app itself (`Contents/Resources/Models`): a build made with the model.
    case bundled
    /// Whole in the downloads' folder, from where it can be removed.
    case downloaded
    /// Whole nowhere: the download installs it. `hasDownloadedFiles` when the downloads' folder holds some of its files all the
    /// same, an older or a broken copy, which can be removed without downloading.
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

/// Where Remove's model is looked for: the app's own `Models` first, then the downloads' (`RemoveModelPack`). The model is the
/// first folder that holds all of it (`ObjectClearFolder.isWhole`): a folder with some of its files is not one.
public struct RemoveModelFolders: Sendable, Equatable {
    public var bundled: URL?
    public var downloaded: URL

    public init(bundled: URL?, downloaded: URL) {
        self.bundled = bundled
        self.downloaded = downloaded
    }

    /// The folder the helper is started on, `nil` when the model is nowhere whole.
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

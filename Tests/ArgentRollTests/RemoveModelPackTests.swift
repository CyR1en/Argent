import AppleArchive
import ArgentCore
import CryptoKit
import Foundation
import System
import Testing
@testable import ArgentRoll

/// Remove's model's download (`RemoveModelPack`): an archive in parts, each held against its pin as it arrives; a failure keeps
/// the parts that came whole and a stop keeps nothing; a model that is not the pinned one changes nothing; and the installed
/// model is found after the app's own folder (`RemoveModelFolders`) and removed without touching the mask models beside it.
@Suite(.serialized)
struct RemoveModelPackTests {
    static func folder(_ name: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("argent-remove-pack-\(name)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    // MARK: A made-up pack

    /// A pack of made-up files with the real names and the manifests the pins ask for, archived and cut into `partCount` parts.
    struct Synthetic {
        var pack: RemoveModelPack
        /// The parts' files, in order: what the pack's URLs name.
        var files: [URL]
    }

    enum Fault {
        /// A graph whose `main.mlirb` is not its `main.hash`.
        case tamperedGraph(ObjectClearGraph)
        /// A manifest naming another recipe.
        case otherRecipe(ObjectClearGraph)
        case noLicences
        case noTextStates
    }

    static func makeSynthetic(in work: URL, name: String, partCount: Int = 3, fault: Fault? = nil, salt: String = "",
                              payload: Int = 4096) throws -> Synthetic {
        let manager = FileManager.default
        let stage = work.appendingPathComponent("stage-\(name)", isDirectory: true)
        try manager.createDirectory(at: stage, withIntermediateDirectories: true)
        for graph in ObjectClearGraph.allCases {
            let folder = stage.appendingPathComponent(graph.fileName, isDirectory: true)
            try manager.createDirectory(at: folder, withIntermediateDirectories: true)
            // Bytes that do not compress to nothing, so the archive is long enough to cut into parts.
            var noise = [UInt8](repeating: 0, count: payload)
            arc4random_buf(&noise, payload)
            var bytes = Data("synthetic-\(graph.rawValue)-\(salt)".utf8) + Data(noise)
            try Data(SHA256.hash(data: bytes)).write(to: folder.appendingPathComponent("main.hash"))
            if case .tamperedGraph(graph)? = fault { bytes.append(0xff) }
            try bytes.write(to: folder.appendingPathComponent("main.mlirb"))
            try Data("{}".utf8).write(to: folder.appendingPathComponent("metadata.json"))
            var recipe = graph.recipeID
            if case .otherRecipe(graph)? = fault { recipe = "some-other-recipe" }
            var manifest: [String: String] = [
                "recipe id": recipe,
                "canary output sha256": graph.canarySHA256,
                "canary input sha256": graph.canaryInputSHA256,
            ]
            if graph == .unet { manifest["weights sha256"] = ObjectClearFolder.weightsSHA256 }
            try JSONSerialization.data(withJSONObject: manifest).write(to: stage.appendingPathComponent(graph.manifestName))
        }
        let states = Data("made-up text states \(salt)".utf8)
        if case .noTextStates? = fault {} else {
            try states.write(to: stage.appendingPathComponent(ObjectClearFolder.textStatesFile))
        }
        try Data("{}".utf8).write(to: stage.appendingPathComponent(ObjectClearFolder.textStatesNotes))
        if case .noLicences? = fault {} else {
            let licences = stage.appendingPathComponent(RemoveModelPack.licencesFolder, isDirectory: true)
            try manager.createDirectory(at: licences, withIntermediateDirectories: true)
            try Data("Remove's model \(salt)\n".utf8).write(to: licences.appendingPathComponent("NOTICE.txt"))
        }

        let archive = work.appendingPathComponent("\(name).aar")
        try archiveDirectory(stage, to: archive)
        let whole = try Data(contentsOf: archive)
        #expect(whole.count > partCount * 16, "the made-up archive is long enough to cut")
        let size = (whole.count + partCount - 1) / partCount
        var files: [URL] = [], parts: [RemoveModelPack.Part] = []
        for index in 0..<partCount {
            let piece = whole.subdata(in: (index * size)..<min(whole.count, (index + 1) * size))
            let file = work.appendingPathComponent("\(name).aar.part\(index + 1)")
            try piece.write(to: file)
            files.append(file)
            parts.append(.init(url: file, bytes: Int64(piece.count), sha256: SHA256.hash(data: piece).map { String(format: "%02x", $0) }.joined()))
        }
        var pack = RemoveModelPack(version: 1, parts: parts, installedBytes: 1024)
        pack.textStatesSHA256 = SHA256.hash(data: states).map { String(format: "%02x", $0) }.joined()
        return Synthetic(pack: pack, files: files)
    }

    private static func archiveDirectory(_ directory: URL, to archive: URL) throws {
        guard let file = ArchiveByteStream.fileStream(path: FilePath(archive.path), mode: .writeOnly, options: [.create, .truncate],
                                                      permissions: FilePermissions(rawValue: 0o644)),
              let compressed = ArchiveByteStream.compressionStream(using: .lzfse, writingTo: file),
              let encoded = ArchiveStream.encodeStream(writingTo: compressed),
              let keys = ArchiveHeader.FieldKeySet("TYP,PAT,MOD,DAT") else {
            throw RemoveModelPack.Failure.unpack("could not open the made-up archive's streams")
        }
        try encoded.writeDirectoryContents(archiveFrom: FilePath(directory.path), keySet: keys)
        try encoded.close()
        try compressed.close()
        try file.close()
    }

    private static func entries(of folder: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted()
    }

    private static func staging(in installed: URL) -> URL {
        installed.appendingPathComponent(RemoveModelPack.stagingFolder, isDirectory: true)
    }

    // MARK: Installing

    @Test func aPackInPartsInstallsIsFoundAndIsRemovedAlone() async throws {
        let work = try Self.folder("whole")
        defer { try? FileManager.default.removeItem(at: work) }
        let installed = work.appendingPathComponent("Models", isDirectory: true)
        try FileManager.default.createDirectory(at: installed, withIntermediateDirectories: true)
        // The mask models' own things beside it: their licences, a model of theirs, and a download of theirs under way.
        let maskLicences = installed.appendingPathComponent(MaskModelPack.licencesFolder, isDirectory: true)
        try FileManager.default.createDirectory(at: maskLicences, withIntermediateDirectories: true)
        try Data("masks".utf8).write(to: maskLicences.appendingPathComponent("NOTICE.txt"))
        let maskStaging = installed.appendingPathComponent(".install-theirs", isDirectory: true)
        try FileManager.default.createDirectory(at: maskStaging, withIntermediateDirectories: true)
        let before = Self.entries(of: installed)

        let folders = RemoveModelFolders(bundled: work.appendingPathComponent("app-has-none"), downloaded: installed)
        #expect(folders.state == .notInstalled(hasDownloadedFiles: false) && folders.model == nil)

        let synthetic = try Self.makeSynthetic(in: work, name: "v1")
        #expect(synthetic.pack.parts.count == 3 && synthetic.pack.bytes == synthetic.pack.parts.reduce(0) { $0 + $1.bytes })
        let steps = StepLog()
        try await synthetic.pack.install(into: installed) { steps.add($0) }

        #expect(steps.all.first == .downloading(0) && steps.all.last == .done)
        #expect(steps.all.contains(.checking) && steps.all.contains(.unpacking))
        let fractions = steps.all.compactMap { step -> Double? in if case .downloading(let fraction) = step { fraction } else { nil } }
        #expect(fractions == fractions.sorted() && fractions.last == 1, "the parts' progress is one rising fraction: \(fractions)")
        // Every step in its order: nothing is downloaded after the check began.
        let ranks = steps.all.map { step -> Int in
            switch step {
            case .downloading: 0
            case .checking: 1
            case .unpacking: 2
            case .done: 3
            }
        }
        #expect(ranks == ranks.sorted())

        #expect(ObjectClearFolder(directory: installed).isWhole)
        #expect(folders.state == .downloaded && folders.model == installed)
        #expect(FileManager.default.fileExists(atPath: installed.appendingPathComponent(RemoveModelPack.licencesFolder).appendingPathComponent("NOTICE.txt").path))
        #expect(Self.entries(of: installed) == (before + RemoveModelPack.names).sorted(), "the model and its licences, and no work folder: \(Self.entries(of: installed))")
        #expect(try String(contentsOf: maskLicences.appendingPathComponent("NOTICE.txt"), encoding: .utf8) == "masks")

        // The mask models' sweep and removal are of their own things.
        MaskModelPack.sweepStaging(in: installed)
        try MaskModelPack.remove(from: installed)
        #expect(ObjectClearFolder(directory: installed).isWhole && Self.entries(of: installed) == RemoveModelPack.names.sorted())

        // Half of it is not the model, and can be cleared.
        try FileManager.default.removeItem(at: installed.appendingPathComponent(ObjectClearGraph.unet.manifestName))
        #expect(folders.state == .notInstalled(hasDownloadedFiles: true) && folders.model == nil)
        try RemoveModelPack.remove(from: installed)
        #expect(Self.entries(of: installed).isEmpty)
        #expect(folders.state == .notInstalled(hasDownloadedFiles: false))
    }

    @Test func theAppsOwnModelComesBeforeADownloadedOne() async throws {
        let work = try Self.folder("order")
        defer { try? FileManager.default.removeItem(at: work) }
        let app = work.appendingPathComponent("App Models", isDirectory: true), downloaded = work.appendingPathComponent("Models", isDirectory: true)
        let synthetic = try Self.makeSynthetic(in: work, name: "both")
        try await synthetic.pack.install(into: downloaded)
        try await synthetic.pack.install(into: app)
        let folders = RemoveModelFolders(bundled: app, downloaded: downloaded)
        #expect(folders.state == .bundled && folders.model == app)
        #expect(!folders.state.canRemove && !folders.state.canDownload)
        // An app with no model of its own, or with half of one, uses the downloaded one.
        try FileManager.default.removeItem(at: app.appendingPathComponent(ObjectClearFolder.textStatesFile))
        #expect(folders.state == .downloaded && folders.model == downloaded)
        #expect(RemoveModelFolders(bundled: nil, downloaded: downloaded).model == downloaded)
    }

    @Test func installingAgainReplacesTheModel() async throws {
        let work = try Self.folder("again")
        defer { try? FileManager.default.removeItem(at: work) }
        let installed = work.appendingPathComponent("Models", isDirectory: true)
        let first = try Self.makeSynthetic(in: work, name: "first", salt: "one")
        let second = try Self.makeSynthetic(in: work, name: "second", partCount: 2, salt: "two")
        try await first.pack.install(into: installed)
        let notice = installed.appendingPathComponent(RemoveModelPack.licencesFolder).appendingPathComponent("NOTICE.txt")
        #expect(try String(contentsOf: notice, encoding: .utf8).contains("one"))
        try await second.pack.install(into: installed)
        #expect(try String(contentsOf: notice, encoding: .utf8).contains("two"))
        #expect(Self.entries(of: installed) == RemoveModelPack.names.sorted())
        #expect(throws: Never.self) { try ObjectClearFolder(directory: installed).verify(textStatesSHA256: second.pack.textStatesSHA256) }
    }

    // MARK: Parts that are not the pinned ones

    @Test func aPartThatIsNotThePinnedOneChangesNothing() async throws {
        let work = try Self.folder("wrong")
        defer { try? FileManager.default.removeItem(at: work) }
        let installed = work.appendingPathComponent("Models", isDirectory: true)
        try FileManager.default.createDirectory(at: installed, withIntermediateDirectories: true)
        try Data("keep".utf8).write(to: installed.appendingPathComponent("marker"))
        let synthetic = try Self.makeSynthetic(in: work, name: "wrong")

        // The second part's digest is wrong, then its size.
        var wrongDigest = synthetic.pack
        wrongDigest.parts[1].sha256 = String(repeating: "0", count: 64)
        await #expect {
            try await wrongDigest.install(into: installed)
        } throws: { error in
            if case .notThePinnedFile(let why) = error as? RemoveModelPack.Failure { why.contains("part 2 of 3") } else { false }
        }
        // The first part came whole and is kept for the next try; the wrong one is not.
        #expect(Self.entries(of: Self.staging(in: installed)) == ["part-1"])
        #expect(Self.entries(of: installed) == [RemoveModelPack.stagingFolder, "marker"].sorted())

        var wrongSize = synthetic.pack
        wrongSize.parts[1].bytes += 1
        await #expect(throws: RemoveModelPack.Failure.self) { try await wrongSize.install(into: installed) }
        #expect(Self.entries(of: Self.staging(in: installed)) == ["part-1"])

        // The right pins then take up where those left off.
        try await synthetic.pack.install(into: installed)
        #expect(Self.entries(of: installed) == (RemoveModelPack.names + ["marker"]).sorted())
    }

    @Test func aFailedDownloadKeepsItsWholePartsAndTheNextTryFetchesOnlyTheRest() async throws {
        let work = try Self.folder("resume")
        defer { try? FileManager.default.removeItem(at: work) }
        let installed = work.appendingPathComponent("Models", isDirectory: true)
        let synthetic = try Self.makeSynthetic(in: work, name: "resume")

        // The third part is not there to be fetched.
        let hidden = work.appendingPathComponent("hidden")
        try FileManager.default.moveItem(at: synthetic.files[2], to: hidden)
        await #expect {
            try await synthetic.pack.install(into: installed)
        } throws: { error in
            if case .download = error as? RemoveModelPack.Failure { true } else { false }
        }
        #expect(Self.entries(of: Self.staging(in: installed)) == ["part-1", "part-2"])
        #expect(!ObjectClearFolder(directory: installed).isWhole)

        // It is back, and the first two are gone from where they were fetched: a try that fetched them again would fail.
        try FileManager.default.moveItem(at: hidden, to: synthetic.files[2])
        try FileManager.default.removeItem(at: synthetic.files[0])
        try FileManager.default.removeItem(at: synthetic.files[1])
        let steps = StepLog()
        try await synthetic.pack.install(into: installed) { steps.add($0) }
        let kept = Double(synthetic.pack.parts[0].bytes + synthetic.pack.parts[1].bytes) / Double(synthetic.pack.bytes)
        #expect(steps.all.first == .downloading(kept), "the bar starts where the kept parts end: \(steps.all.first as Any)")
        #expect(ObjectClearFolder(directory: installed).isWhole)
        #expect(Self.entries(of: installed) == RemoveModelPack.names.sorted())
    }

    @Test func aKeptPartThatIsNotItsPinIsFetchedAgain() async throws {
        let work = try Self.folder("kept")
        defer { try? FileManager.default.removeItem(at: work) }
        let installed = work.appendingPathComponent("Models", isDirectory: true)
        let synthetic = try Self.makeSynthetic(in: work, name: "kept")
        // What a try left: a first part that is not the part, a half-arrived second, and something else.
        let staging = Self.staging(in: installed)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        try Data("not the part".utf8).write(to: staging.appendingPathComponent("part-1"))
        try Data("half".utf8).write(to: staging.appendingPathComponent("part-2.download"))
        try FileManager.default.createDirectory(at: staging.appendingPathComponent("unpacked"), withIntermediateDirectories: true)
        let steps = StepLog()
        try await synthetic.pack.install(into: installed) { steps.add($0) }
        #expect(steps.all.first == .downloading(0))
        #expect(ObjectClearFolder(directory: installed).isWhole)
        #expect(Self.entries(of: installed) == RemoveModelPack.names.sorted())
    }

    @Test func aStoppedDownloadLeavesNothing() async throws {
        let work = try Self.folder("stopped")
        defer { try? FileManager.default.removeItem(at: work) }
        let installed = work.appendingPathComponent("Models", isDirectory: true)
        let synthetic = try Self.makeSynthetic(in: work, name: "stopped")
        // Parts a failed try kept.
        let hidden = work.appendingPathComponent("hidden")
        try FileManager.default.moveItem(at: synthetic.files[2], to: hidden)
        await #expect(throws: RemoveModelPack.Failure.self) { try await synthetic.pack.install(into: installed) }
        #expect(Self.entries(of: Self.staging(in: installed)) == ["part-1", "part-2"])

        // A try that is stopped clears them too.
        let pack = synthetic.pack
        let stopped = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await pack.install(into: installed)
        }
        await #expect(throws: CancellationError.self) { try await stopped.value }
        #expect(Self.entries(of: installed).isEmpty, "\(Self.entries(of: installed))")

        // And the launch's sweep clears what a quit or a crash left.
        try FileManager.default.createDirectory(at: Self.staging(in: installed), withIntermediateDirectories: true)
        try Data("left".utf8).write(to: Self.staging(in: installed).appendingPathComponent("part-1"))
        // What was kept of a cut part and can no longer be read is nothing to let go of, and does not stop the sweep.
        try Data("not resume data".utf8).write(to: Self.staging(in: installed).appendingPathComponent("part-2.resume"))
        RemoveModelPack.sweepStaging(in: installed)
        #expect(Self.entries(of: installed).isEmpty)
    }

    @Test func noRoomIsSaidBeforeAnythingDownloads() async throws {
        let work = try Self.folder("room")
        defer { try? FileManager.default.removeItem(at: work) }
        let huge = RemoveModelPack(version: 1, parts: [.init(url: work.appendingPathComponent("absent.part1"), bytes: 1 << 60, sha256: "")],
                                   installedBytes: 1 << 60)
        await #expect {
            try await huge.install(into: work)
        } throws: { error in
            if case .noRoom = error as? RemoveModelPack.Failure { true } else { false }
        }
        #expect(Self.entries(of: work).isEmpty)
        let none = RemoveModelPack(version: 1, parts: [], installedBytes: 0)
        await #expect(throws: RemoveModelPack.Failure.self) { try await none.install(into: work) }
    }

    // MARK: Over the network, cut

    /// The files `URLSession` keeps of downloads it was cut in, in this process's temporary folder.
    private static func partials() -> Set<String> {
        Set(((try? FileManager.default.contentsOfDirectory(atPath: NSTemporaryDirectory())) ?? []).filter { $0.hasPrefix("CFNetworkDownload") })
    }

    /// Returns once `condition` holds, or after three seconds.
    private static func eventually(_ condition: () -> Bool) async -> Bool {
        for _ in 0..<150 {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return condition()
    }

    /// A pack of parts large enough for a download to be cut in one, served on this Mac.
    private static func served(in work: URL, name: String) throws -> (pack: RemoveModelPack, server: RangeServer, names: [String]) {
        let synthetic = try makeSynthetic(in: work, name: name, payload: 3 << 20)
        var files: [String: Data] = [:]
        for file in synthetic.files { files[file.lastPathComponent] = try Data(contentsOf: file) }
        let server = try RangeServer(files: files)
        var pack = synthetic.pack
        for index in pack.parts.indices { pack.parts[index].url = server.url(synthetic.files[index].lastPathComponent) }
        return (pack, server, synthetic.files.map(\.lastPathComponent))
    }

    @Test func aPartCutMidwayIsTakenUpAgainFromWhereItStopped() async throws {
        let work = try Self.folder("cut")
        defer { try? FileManager.default.removeItem(at: work) }
        let installed = work.appendingPathComponent("Models", isDirectory: true)
        let (pack, server, names) = try Self.served(in: work, name: "cut")
        defer { server.stop() }
        let before = Self.partials()
        try #require(pack.parts[1].bytes > 3 << 20)

        // The network drops a megabyte into the second part.
        server.cut(names[1], after: 1 << 20)
        await #expect {
            try await pack.install(into: installed)
        } throws: { error in
            if case .download = error as? RemoveModelPack.Failure { true } else { false }
        }
        #expect(server.requests == [.init(name: names[0], from: 0), .init(name: names[1], from: 0)])
        // The first part is whole, and what arrived of the second is kept to go on from: the system's file of it is still there.
        #expect(Self.entries(of: Self.staging(in: installed)) == ["part-1", "part-2.resume"])
        #expect(Self.partials().subtracting(before).count == 1)

        // The next try asks for the rest of the second part and for the third, and for nothing it has.
        let steps = StepLog()
        try await pack.install(into: installed) { steps.add($0) }
        let asked = server.requests
        try #require(asked.count == 4)
        #expect(asked[2].name == names[1] && asked[2].from > 0 && asked[2].from <= 1 << 20, "the rest of the second part: from \(asked[2].from)")
        #expect(asked[3] == .init(name: names[2], from: 0))
        #expect(steps.all.first == .downloading(Double(pack.parts[0].bytes) / Double(pack.bytes)) && steps.all.last == .done)
        #expect(throws: Never.self) { try ObjectClearFolder(directory: installed).verify(textStatesSHA256: pack.textStatesSHA256) }
        #expect(Self.entries(of: installed) == RemoveModelPack.names.sorted())
        #expect(await Self.eventually { Self.partials().subtracting(before).isEmpty }, "nothing of the system's is left: \(Self.partials().subtracting(before))")
    }

    @Test func aCutPartThatIsNotTakenUpAgainLeavesNoFileBehind() async throws {
        let work = try Self.folder("let-go")
        defer { try? FileManager.default.removeItem(at: work) }
        let installed = work.appendingPathComponent("Models", isDirectory: true)
        let (pack, server, names) = try Self.served(in: work, name: "let-go")
        defer { server.stop() }
        let before = Self.partials()

        // Stopped after a cut: the work folder goes, and with it the system's file of what had arrived.
        server.cut(names[1], after: 1 << 20)
        await #expect(throws: RemoveModelPack.Failure.self) { try await pack.install(into: installed) }
        try #require(Self.entries(of: Self.staging(in: installed)) == ["part-1", "part-2.resume"])
        let stopped = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await pack.install(into: installed)
        }
        await #expect(throws: CancellationError.self) { try await stopped.value }
        #expect(Self.entries(of: installed).isEmpty)
        #expect(await Self.eventually { Self.partials().subtracting(before).isEmpty }, "\(Self.partials().subtracting(before))")

        // Swept at the next launch after a cut, likewise.
        server.cut(names[0], after: 1 << 20)
        await #expect(throws: RemoveModelPack.Failure.self) { try await pack.install(into: installed) }
        #expect(Self.entries(of: Self.staging(in: installed)) == ["part-1.resume"])
        RemoveModelPack.sweepStaging(in: installed)
        #expect(Self.entries(of: installed).isEmpty)
        #expect(await Self.eventually { Self.partials().subtracting(before).isEmpty }, "\(Self.partials().subtracting(before))")

        // The mask models' download takes nothing up again, so a cut leaves none of it either.
        server.cut(names[0], after: 1 << 20)
        let whole = work.appendingPathComponent("whole")
        await #expect(throws: MaskModelPack.Failure.self) { try await MaskModelPack.fetch(server.url(names[0]), to: whole) { _ in } }
        #expect(!FileManager.default.fileExists(atPath: whole.path))
        #expect(await Self.eventually { Self.partials().subtracting(before).isEmpty }, "\(Self.partials().subtracting(before))")
    }

    /// What was kept of a part is no use when the server's file has changed: the part is fetched from its start, and is still held to its pin.
    @Test func whatWasKeptOfAPartIsNotTrustedOverItsPin() async throws {
        let work = try Self.folder("stale")
        defer { try? FileManager.default.removeItem(at: work) }
        let installed = work.appendingPathComponent("Models", isDirectory: true)
        let (pack, server, names) = try Self.served(in: work, name: "stale")
        defer { server.stop() }
        let before = Self.partials()
        server.cut(names[0], after: 1 << 20)
        await #expect(throws: RemoveModelPack.Failure.self) { try await pack.install(into: installed) }
        try #require(Self.entries(of: Self.staging(in: installed)) == ["part-1.resume"])

        // The same name now serves other bytes of the same length: taken up or not, they are not the pinned part.
        let other = Data(repeating: 9, count: Int(pack.parts[0].bytes))
        server.set(names[0], to: other)
        await #expect {
            try await pack.install(into: installed)
        } throws: { error in
            if case .notThePinnedFile(let why) = error as? RemoveModelPack.Failure { why.contains("part 1 of 3") } else { false }
        }
        #expect(Self.entries(of: installed).isEmpty, "nothing is kept of a part that was not the pinned one: \(Self.entries(of: installed))")
        #expect(await Self.eventually { Self.partials().subtracting(before).isEmpty })
    }

    // MARK: A model that is not the pinned one

    @Test(arguments: ["tampered", "recipe", "licences", "states", "pinned states"])
    func aModelThatIsNotThePinnedOneChangesNothing(_ what: String) async throws {
        let work = try Self.folder("model-\(what.replacingOccurrences(of: " ", with: "-"))")
        defer { try? FileManager.default.removeItem(at: work) }
        let installed = work.appendingPathComponent("Models", isDirectory: true)
        try FileManager.default.createDirectory(at: installed, withIntermediateDirectories: true)
        try Data("keep".utf8).write(to: installed.appendingPathComponent("marker"))
        let fault: Fault? = switch what {
        case "tampered": .tamperedGraph(.unet)
        case "recipe": .otherRecipe(.vaeDecoder)
        case "licences": .noLicences
        case "states": .noTextStates
        default: nil
        }
        var pack = try Self.makeSynthetic(in: work, name: "bad", fault: fault).pack
        // Made-up text states are not the recipe's: with the real pin, the pack is refused.
        if what == "pinned states" { pack.textStatesSHA256 = ObjectClearFolder.textStatesSHA256 }
        await #expect {
            try await pack.install(into: installed)
        } throws: { error in
            if case .notThePinnedModel = error as? RemoveModelPack.Failure { true } else { false }
        }
        // Its parts were joined, so none is kept: the next try starts again.
        #expect(Self.entries(of: installed) == ["marker"], "nothing installed and no work folder: \(Self.entries(of: installed))")
    }

    // MARK: The pinned pack

    /// The parts `scripts/build-remove-model.zsh` made, if this checkout has them: in `ARGENT_REMOVE_PACK`, or in `build/`.
    static var partsFolder: URL {
        ProcessInfo.processInfo.environment["ARGENT_REMOVE_PACK"].map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? MaskCanary.root.appendingPathComponent("build", isDirectory: true)
    }

    static var partFiles: [URL] {
        RemoveModelPack.current.parts.map { partsFolder.appendingPathComponent($0.url.lastPathComponent) }
    }

    static var hasParts: Bool { partFiles.allSatisfy { FileManager.default.fileExists(atPath: $0.path) } }
    /// The whole install is twelve gigabytes of disk and a minute: only when asked for.
    static var installsThePinnedPack: Bool { hasParts && ProcessInfo.processInfo.environment["ARGENT_REMOVE_PACK"] != nil }

    @Test func thePinsNameAPackAReleaseCanHold() {
        let pack = RemoveModelPack.current
        #expect(!pack.parts.isEmpty && pack.installedBytes > 0)
        for (index, part) in pack.parts.enumerated() {
            #expect(part.bytes > 0 && part.bytes <= RemoveModelPack.partLimit, "part \(index + 1) is \(part.bytes) bytes")
            #expect(part.sha256.count == 64)
            #expect(part.url.absoluteString == "https://github.com/CyR1en/Argent/releases/download/remove-model-\(pack.version)/argent-remove-model-\(pack.version).aar.part\(index + 1)")
        }
        // Only the last part may be short of the limit.
        #expect(pack.parts.dropLast().allSatisfy { $0.bytes == RemoveModelPack.partLimit })
        #expect(Set(pack.parts.map(\.sha256)).count == pack.parts.count)
    }

    /// The parts on disk are the ones this build pins: what the owner uploads.
    @Test(.enabled(if: RemoveModelPackTests.hasParts)) func thePartsOnDiskAreTheOnesThisBuildPins() throws {
        for (part, file) in zip(RemoveModelPack.current.parts, Self.partFiles) {
            let size = try FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int64
            #expect(size == part.bytes, "\(file.lastPathComponent)")
            #expect(try MaskModelPack.sha256(of: file) == part.sha256, "\(file.lastPathComponent)")
        }
    }

    /// The real pack, from its files: the model the pins name is installed whole, with its licences, and is found.
    @Test(.enabled(if: RemoveModelPackTests.installsThePinnedPack)) func thePinnedPackInstallsAndIsTheModel() async throws {
        let work = try Self.folder("real")
        defer { try? FileManager.default.removeItem(at: work) }
        var pack = RemoveModelPack.current
        for index in pack.parts.indices { pack.parts[index].url = Self.partFiles[index] }
        let installed = work.appendingPathComponent("Models", isDirectory: true)
        try await pack.install(into: installed)
        #expect(RemoveModelFolders(bundled: nil, downloaded: installed).state == .downloaded)
        #expect(throws: Never.self) { try ObjectClearFolder(directory: installed).verify() }
        let licences = installed.appendingPathComponent(RemoveModelPack.licencesFolder)
        for name in ["Remove-NOTICE.txt", "ObjectClear-LICENSE-S-Lab-1.0.txt", "SDXL-LICENSE.md", "CLIP-LICENSE-MIT.txt", "SDXL-inpainting-0.1-model-card.md"] {
            #expect(FileManager.default.fileExists(atPath: licences.appendingPathComponent(name).path), "\(name)")
        }
        #expect(!FileManager.default.fileExists(atPath: licences.appendingPathComponent("README.md").path))
        #expect(!FileManager.default.fileExists(atPath: licences.appendingPathComponent("NOTICE.txt").path), "the mask models' notice is not Remove's")
        #expect(Self.entries(of: installed) == RemoveModelPack.names.sorted())
        let unpacked = try FileManager.default.subpathsOfDirectory(atPath: installed.path).reduce(Int64(0)) { sum, path in
            sum + ((try? FileManager.default.attributesOfItem(atPath: installed.appendingPathComponent(path).path)[.size] as? Int64) ?? 0)
        }
        #expect(abs(unpacked - pack.installedBytes) < 64 << 20, "the screen's size is the model's: \(unpacked) against \(pack.installedBytes)")
    }
}

private final class StepLog: @unchecked Sendable {
    private let lock = NSLock()
    private var steps: [MaskModelPack.Step] = []
    func add(_ step: MaskModelPack.Step) { lock.withLock { steps.append(step) } }
    var all: [MaskModelPack.Step] { lock.withLock { steps } }
}

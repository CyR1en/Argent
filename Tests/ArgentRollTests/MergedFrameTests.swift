import ArgentCore
import CoreGraphics
import Foundation
import ImageIO
import Testing
@testable import ArgentRoll

/// A minimal ARW-shaped file, as `RollTests` writes one: IFD0 with an embedded JPEG and an Exif IFD holding the capture time
/// to the millisecond, then `tail`, so each raw's bytes and size are its own.
func writeMergeTestRaw(_ url: URL, captured: String, subseconds: String, tail: Data = Data()) throws {
    let context = CGContext(data: nil, width: 48, height: 32, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    context.setFillColor(red: 0.6, green: 0.4, blue: 0.2, alpha: 1)
    context.fill(CGRect(x: 0, y: 0, width: 48, height: 32))
    let jpegData = NSMutableData()
    let destination = CGImageDestinationCreateWithData(jpegData, "public.jpeg" as CFString, 1, nil)!
    CGImageDestinationAddImage(destination, context.makeImage()!, nil)
    CGImageDestinationFinalize(destination)
    let jpeg = [UInt8](jpegData as Data)
    func u16(_ v: Int) -> [UInt8] { [UInt8(v & 0xFF), UInt8(v >> 8 & 0xFF)] }
    func u32(_ v: Int) -> [UInt8] { (0..<4).map { UInt8(v >> (8 * $0) & 0xFF) } }
    func entry(_ tag: Int, _ type: Int, _ count: Int, _ value: [UInt8]) -> [UInt8] {
        u16(tag) + u16(type) + u32(count) + value + [UInt8](repeating: 0, count: 4 - value.count)
    }
    let ifd0 = 8, ifd0Size = 2 + 4 * 12 + 4
    let exif = ifd0 + ifd0Size, exifSize = 2 + 2 * 12 + 4
    let dateText = Array(captured.utf8) + [0]
    let dateOffset = exif + exifSize
    let jpegOffset = dateOffset + dateText.count + dateText.count % 2
    var out: [UInt8] = [0x49, 0x49] + u16(42) + u32(ifd0)
    out += u16(4) + entry(0x0112, 3, 1, u16(1)) + entry(0x0201, 4, 1, u32(jpegOffset))
        + entry(0x0202, 4, 1, u32(jpeg.count)) + entry(0x8769, 4, 1, u32(exif)) + u32(0)
    let sub = Array(subseconds.utf8) + [0]
    out += u16(2) + entry(0x9003, 2, dateText.count, u32(dateOffset)) + entry(0x9291, 2, sub.count, sub) + u32(0)
    out += dateText + (dateText.count % 2 == 1 ? [0] : [])
    out += jpeg
    try (Data(out) + tail).write(to: url, options: .atomic)
}

/// A roll folder with raws and merge documents written as a merge would write them.
struct MergeRollFixture {
    let root: URL
    let folder: URL
    let trash: URL

    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("argent-merged-\(UUID().uuidString)")
        folder = root.appendingPathComponent("Kyoto", isDirectory: true)
        trash = root.appendingPathComponent("Trash", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: true)
    }

    func remove() { try? FileManager.default.removeItem(at: root) }

    /// `DSC0410<n>.ARW` taken at 10:00:0<n>.<milliseconds>, with bytes of its own.
    @discardableResult
    func raw(_ n: Int, milliseconds: Int = 0, tail: String? = nil, in folder: URL? = nil) throws -> URL {
        let url = (folder ?? self.folder).appendingPathComponent("DSC0410\(n).ARW")
        try writeMergeTestRaw(url, captured: "2026:12:04 10:00:0\(n)", subseconds: String(format: "%03d", milliseconds),
                              tail: Data((tail ?? "frame \(n)").utf8))
        return url
    }

    /// The document of `raws`, its base at `base`, with each raw's size, capture time and SHA-256 as they are now.
    func document(_ raws: [URL], base: Int, leftOut: Set<Int> = [], named name: String? = nil) throws -> (url: URL, document: MergeDocument) {
        let members = try raws.enumerated().map { index, raw in
            let info = try ARWFrameInfo.read(from: raw)
            return MergeDocument.Member(fileName: raw.lastPathComponent, byteCount: Int64(RecipeStore.byteCount(of: raw)),
                                        captureDate: info.captureDate, sha256: try SourceDigests.read(raw).sha256,
                                        exposureStops: Double(index - base), isIncluded: !leftOut.contains(index))
        }
        let document = MergeDocument(law: 1, registration: 1, base: base, members: members)
        let url = name.map { raws[0].deletingLastPathComponent().appendingPathComponent($0).appendingPathExtension("argentmerge") }
            ?? MergeDocument.url(firstMember: raws[0])
        try document.write(to: url)
        return (url, document)
    }

    /// A Trash of the fixture's own (`FrameFiles.systemTrash` may not be used by a test).
    func trashing(_ file: URL) throws -> URL {
        let destination = trash.appendingPathComponent(file.lastPathComponent)
        try FileManager.default.moveItem(at: file, to: destination)
        return destination
    }

    /// Writes a recipe-shaped sidecar beside `file` (`.argent`, `.argentmasks`, `.argentpatches`), its text its own name.
    func sidecars(of file: URL) throws {
        for companion in FrameFiles.companions(of: file) { try Data(companion.lastPathComponent.utf8).write(to: companion) }
    }
}

/// The merged frame in the roll (docs/bracket-merge-plan.md, section 3.5): how a folder with merge documents scans, what a
/// merged frame's header and files are, and how its files leave a roll.
@Suite struct MergedFrameTests {
    // MARK: Scanning

    /// Three raws merged, between two ordinary ones, the base the second: one frame at the base's place, its file the
    /// document, its header the base's; a raw taken between the first member and the base comes before it.
    @Test func aDocumentAndItsMembersScanToOneMergedFrameAtTheBasesPlace() async throws {
        let roll = try MergeRollFixture()
        defer { roll.remove() }
        let before = try roll.raw(0)
        let members = [try roll.raw(1), try roll.raw(3), try roll.raw(4)]
        let between = try roll.raw(2, milliseconds: 500)
        let after = try roll.raw(5)
        let (url, document) = try roll.document(members, base: 1)
        let scanned = await RollScanner.scan(roll.folder)
        #expect(scanned.frames.map(\.name) == ["DSC04100", "DSC04102", "DSC04101-merged", "DSC04105"])
        #expect(scanned.frames.map(\.id) == [0, 1, 2, 3])
        #expect(scanned.brokenMerges.isEmpty && scanned.unreadable.isEmpty)
        let merged = scanned.frames[2]
        #expect(merged.isMerged && !scanned.frames[0].isMerged)
        #expect(merged.url.lastPathComponent == url.lastPathComponent)
        #expect(merged.info == (try ARWFrameInfo.read(from: members[1])))
        #expect(merged.merge?.document == document)
        #expect(merged.merge?.members.map(\.url.lastPathComponent) == members.map(\.lastPathComponent))
        #expect(merged.rawURLs.map(\.lastPathComponent) == ["DSC04101.ARW", "DSC04103.ARW", "DSC04104.ARW"])
        #expect(merged.baseURL.lastPathComponent == "DSC04103.ARW")
        #expect(merged.sourceURLs.map(\.lastPathComponent) == ["DSC04101-merged.argentmerge", "DSC04101.ARW", "DSC04103.ARW", "DSC04104.ARW"])
        #expect(scanned.rawCount == 6 && scanned.frames.count == 4)
        // The grain is the merged frame's own: its name and its base's capture time.
        #expect(merged.grainSeed == GrainModel.seed(name: "DSC04101-merged.argentmerge", captureDate: merged.info.captureDate))
        _ = (before, between, after)
    }

    @Test func aMemberLeftOutOfTheMergeIsHiddenWithTheOthers() async throws {
        let roll = try MergeRollFixture()
        defer { roll.remove() }
        let members = [try roll.raw(1), try roll.raw(2), try roll.raw(3)]
        try roll.document(members, base: 1, leftOut: [2])
        let scanned = await RollScanner.scan(roll.folder)
        #expect(scanned.frames.map(\.name) == ["DSC04101-merged"])
        #expect(scanned.frames[0].rawURLs.count == 3)
    }

    /// A member gone: the document is reported, naming it, and the members there show as frames; with it back, the merged
    /// frame is too. Deleting the document brings its members back as frames.
    @Test func aMissingMemberIsReportedAndTheOthersShow() async throws {
        let roll = try MergeRollFixture()
        defer { roll.remove() }
        let members = [try roll.raw(1), try roll.raw(2), try roll.raw(3)]
        let (url, _) = try roll.document(members, base: 1)
        let kept = try Data(contentsOf: members[2])
        try FileManager.default.removeItem(at: members[2])
        var scanned = await RollScanner.scan(roll.folder)
        #expect(scanned.frames.map(\.name) == ["DSC04101", "DSC04102"])
        #expect(scanned.brokenMerges == [BrokenMerge(document: scanned.brokenMerges.first?.document ?? url, member: "DSC04103.ARW", problem: .missing)])
        #expect(scanned.brokenMerges.first?.document.lastPathComponent == url.lastPathComponent)
        #expect(scanned.brokenMerges.first?.line == "DSC04101-merged needs DSC04103, which is not in the roll")

        try kept.write(to: members[2])
        scanned = await RollScanner.scan(roll.folder)
        #expect(scanned.frames.map(\.name) == ["DSC04101-merged"] && scanned.brokenMerges.isEmpty)

        try FileManager.default.removeItem(at: url)
        scanned = await RollScanner.scan(roll.folder)
        #expect(scanned.frames.map(\.name) == ["DSC04101", "DSC04102", "DSC04103"] && scanned.brokenMerges.isEmpty)
    }

    /// A member of another size, or another capture time, or whose SHA-256 for its version now is known to differ, is not
    /// the raw that was merged.
    @Test(arguments: ["size", "capture time", "SHA-256"])
    func aChangedMemberIsReportedAndTheOthersShow(_ change: String) async throws {
        let roll = try MergeRollFixture()
        defer { roll.remove() }
        let members = [try roll.raw(1), try roll.raw(2), try roll.raw(3)]
        try roll.document(members, base: 0)
        let digests = SourceDigests(settle: 0)
        switch change {
        case "size": try roll.raw(2, tail: "another frame 2")
        case "capture time": try roll.raw(2, milliseconds: 1)
        default:
            // The same size and capture time, other bytes: told only by a SHA-256 the digests know for this version.
            try roll.raw(2, tail: "frame X")
            _ = try digests.digest(of: members[1])
        }
        let scanned = await RollScanner.scan(roll.folder, digests: digests)
        #expect(scanned.frames.map(\.name) == ["DSC04101", "DSC04102", "DSC04103"], "\(change)")
        #expect(scanned.brokenMerges.map(\.problem) == [.changed], "\(change)")
        #expect(scanned.brokenMerges.map(\.member) == ["DSC04102.ARW"], "\(change)")
    }

    /// Without the SHA-256 of a member's version now, the scan takes it on its size and capture time: a roll opens
    /// without reading its raws whole. Once read, the digest is the member's, and the merge stands as it did.
    @Test func aScanReadsNoMemberWhole() async throws {
        let roll = try MergeRollFixture()
        defer { roll.remove() }
        let members = [try roll.raw(1), try roll.raw(2)]
        try roll.document(members, base: 0)
        let digests = SourceDigests(settle: 0)
        var scanned = await RollScanner.scan(roll.folder, digests: digests)
        #expect(scanned.frames.map(\.isMerged) == [true] && digests.readCount == 0)
        for member in members { _ = try digests.digest(of: member) }
        scanned = await RollScanner.scan(roll.folder, digests: digests)
        #expect(scanned.frames.map(\.isMerged) == [true] && digests.readCount == 2)
        // What a merge asks before it uses a member: read whole.
        let document = try #require(scanned.frames[0].merge?.document)
        #expect(try document.members[0].isSame(members[0], digests: digests))
        try roll.raw(1, tail: "frame X")
        #expect(try !document.members[0].isSame(members[0], digests: digests))
    }

    /// A URL that is not a file URL is never a member, even with the path of a raw of the member's size and capture time:
    /// `SourceDigests` knows no SHA-256 for it, so the size and capture time alone would take it for the member, and here the
    /// raw at its path has other bytes, which the digest kept for that raw tells.
    @Test func aMemberAtAURLThatIsNotAFileURLIsNotUnchanged() throws {
        let roll = try MergeRollFixture()
        defer { roll.remove() }
        let member = try roll.raw(1)
        let document = try roll.document([member, try roll.raw(2)], base: 0).document
        let info = try ARWFrameInfo.read(from: member)
        let original = try #require(SourceStamp.of(member))
        #expect(document.members[0].isUnchanged(member, info: info, stamp: original, digests: SourceDigests(settle: 0)))
        var components = URLComponents()
        components.scheme = "https"
        components.host = "example.invalid"
        components.path = member.path
        let remote = try #require(components.url)
        try #require(remote.path == member.path && !remote.isFileURL)
        #expect(!document.members[0].isUnchanged(remote, info: info, stamp: original, digests: SourceDigests(settle: 0)))

        // The same size and capture time, other bytes, the digest of this version kept: the file is changed, and so is
        // the other scheme's URL of its path.
        try roll.raw(1, tail: "frame X")
        let digests = SourceDigests(settle: 0)
        _ = try digests.digest(of: member)
        let stamp = try #require(SourceStamp.of(member))
        #expect(!document.members[0].isUnchanged(member, info: info, stamp: stamp, digests: digests))
        #expect(!document.members[0].isUnchanged(remote, info: info, stamp: stamp, digests: digests))
    }

    /// Two documents claim one raw: the one whose name sorts first stands, and the other is reported, its raws not in the
    /// first showing as frames.
    @Test func aRawIsInOneMergedFrame() async throws {
        let roll = try MergeRollFixture()
        defer { roll.remove() }
        let a = try roll.raw(1), b = try roll.raw(2), c = try roll.raw(3)
        let first = try roll.document([a, b], base: 0)
        let second = try roll.document([b, c], base: 1)
        let scanned = await RollScanner.scan(roll.folder)
        #expect(scanned.frames.map(\.name) == ["DSC04101-merged", "DSC04103"])
        let broken = try #require(scanned.brokenMerges.first)
        #expect(scanned.brokenMerges.count == 1)
        #expect(broken.document.lastPathComponent == second.url.lastPathComponent && broken.member == "DSC04102.ARW")
        #expect(broken.problem == .claimed(by: scanned.frames[0].url))
        #expect(broken.line == "DSC04102-merged needs DSC04102, which is in DSC04101-merged")
        _ = first
    }

    /// A document a later version wrote is refused whole and left as it is; its raws are frames.
    @Test func aLaterVersionsDocumentIsRefusedAndLeftAsItIs() async throws {
        let roll = try MergeRollFixture()
        defer { roll.remove() }
        let members = [try roll.raw(1), try roll.raw(2)]
        let (url, _) = try roll.document(members, base: 0)
        let later = Data(String(decoding: try Data(contentsOf: url), as: UTF8.self)
            .replacingOccurrences(of: "\"version\": 1", with: "\"version\": 2").utf8)
        try later.write(to: url)
        let scanned = await RollScanner.scan(roll.folder)
        #expect(scanned.frames.map(\.name) == ["DSC04101", "DSC04102"])
        #expect(scanned.brokenMerges.map(\.problem) == [.unreadable(.newerVersion(2))])
        #expect(scanned.brokenMerges.first?.member == nil && scanned.brokenMerges.first?.line == "DSC04101-merged was made by a newer Argent")
        #expect(try Data(contentsOf: url) == later)
    }

    /// The document names its members as the merge wrote them; a volume that tells no case apart finds them in any.
    @Test func aMemberIsFoundInAnyCase() async throws {
        let roll = try MergeRollFixture()
        defer { roll.remove() }
        let members = [try roll.raw(1), try roll.raw(2)]
        let (url, document) = try roll.document(members, base: 0)
        var renamed = document
        renamed.members[1].fileName = "dsc04102.arw"
        try renamed.write(to: url)
        let scanned = await RollScanner.scan(roll.folder)
        #expect(scanned.frames.map(\.name) == ["DSC04101-merged"])
        #expect(scanned.frames[0].rawURLs.map(\.lastPathComponent) == ["DSC04101.ARW", "DSC04102.ARW"])
    }

    /// G7's part here: a folder with no document scans as it did, raw for raw and in the same order, and resolving merges
    /// with no document gives the raws back untouched.
    @Test func aFolderWithNoDocumentScansAsItDid() async throws {
        let roll = try MergeRollFixture()
        defer { roll.remove() }
        for n in [3, 1, 4, 0, 2] { try roll.raw(n, milliseconds: 7 * n) }
        try Data("not a raw".utf8).write(to: roll.folder.appendingPathComponent("DSC04109.ARW"))
        let scanned = await RollScanner.scan(roll.folder)
        let raws = RollScanner.rawFiles(in: roll.folder).compactMap { url in (try? ARWFrameInfo.read(from: url)).map { (url, $0) } }
        let asBefore = raws.sorted { RollScanner.capturedBefore($0.0, at: $0.1.captureDate, $1.0, at: $1.1.captureDate) }
            .enumerated().map { Frame(id: $0.offset, url: $0.element.0, info: $0.element.1) }
        #expect(scanned.frames == asBefore)
        #expect(scanned.frames.allSatisfy { $0.merge == nil && $0.rawURLs == [$0.url] && $0.baseURL == $0.url && $0.sourceURLs == [$0.url] })
        #expect(scanned.brokenMerges.isEmpty && scanned.unreadable.map(\.lastPathComponent) == ["DSC04109.ARW"])
        let resolved = RollScanner.mergeFrames(raws, documents: [], digests: SourceDigests())
        #expect(resolved.frames.map(\.url) == raws.map(\.0) && resolved.broken.isEmpty)
    }

    // MARK: Headers

    /// The header of a merged frame is its base's, at its document's version, while every member is the raw it names;
    /// once one changes or goes, it has none, as a raw that can no longer be read.
    @Test func aMergedFramesHeaderHoldsWhileItsMembersDo() async throws {
        let roll = try MergeRollFixture()
        defer { roll.remove() }
        let members = [try roll.raw(1), try roll.raw(2), try roll.raw(3)]
        let (url, _) = try roll.document(members, base: 1)
        let frame = try #require(await RollScanner.scan(roll.folder).frames.first)
        let headers = FrameHeaders()
        let snapshot = try #require(headers.current(frame))
        #expect(snapshot.source == SourceStamp.of(url))
        #expect(snapshot.frame == frame)
        #expect(headers.current(frame, matching: SourceStamp.of(members[1])) == nil)
        // A member written again with other bytes.
        try roll.raw(3, tail: "another frame 3")
        #expect(headers.current(frame) == nil)
        try roll.raw(3)
        #expect(headers.current(frame)?.frame == frame)
        try FileManager.default.removeItem(at: members[0])
        #expect(headers.current(frame) == nil)
    }

    /// The sheet's picture of a merged frame, until its own is made, is its base's embedded preview.
    @Test func aMergedFramesThumbnailIsItsBases() async throws {
        let roll = try MergeRollFixture()
        defer { roll.remove() }
        let members = [try roll.raw(1), try roll.raw(2)]
        try roll.document(members, base: 1)
        let frame = try #require(await RollScanner.scan(roll.folder).frames.first)
        let image = await ThumbnailLoader().thumbnail(for: frame, maxPixelSize: 32)
        #expect(image?.width == 32)
    }

    // MARK: Identity

    /// What is kept of a frame by its file is kept by the document: its stamp and SHA-256, its recipe's binding, its flag
    /// and its decision's identity, the base's capture time with the document's name and size.
    @Test func aMergedFramesIdentityIsItsDocuments() async throws {
        let roll = try MergeRollFixture()
        defer { roll.remove() }
        let members = [try roll.raw(1), try roll.raw(2)]
        let (url, _) = try roll.document(members, base: 1)
        let frame = try #require(await RollScanner.scan(roll.folder).frames.first)
        let stamp = try #require(SourceStamp.of(frame.url))
        #expect(stamp.size == Int64(RecipeStore.byteCount(of: url)))
        let digests = SourceDigests(settle: 0)
        #expect(try digests.digest(of: frame.url).sha256 == SourceDigests.read(url).sha256)
        let identity = AutoDecisions.Identity(frame, stamp: stamp, digests: digests)
        #expect(identity.fileName == "DSC04101-merged.argentmerge" && identity.byteCount == Int(stamp.size))
        #expect(identity.captureDate == (try ARWFrameInfo.read(from: members[1])).captureDate)
        #expect(identity.sha256 == (try SourceDigests.read(url).sha256))

        // Flagged as the document, it stays flagged on the next scan; a member flagged before the merge does not flag it.
        let store = FlagStore(library: roll.root.appendingPathComponent("Library"))
        let entry = FlagRecord.Entry(frame, byteCount: Int(stamp.size))
        let memberEntry = FlagRecord.Entry(fileName: "DSC04102.ARW", byteCount: RecipeStore.byteCount(of: members[1]),
                                           captureDate: frame.info.captureDate)
        try store.save(FlagRecord(frames: [entry, memberEntry]), for: roll.folder)
        let again = try #require(await RollScanner.scan(roll.folder).frames.first)
        let identities = [again.url: FlagRecord.Entry(again, byteCount: Int(try #require(SourceStamp.of(again.url)).size))]
        let matched = try #require(store.record(for: roll.folder)).matched(to: identities)
        #expect(matched.flagged[again.url] == entry)
        #expect(matched.unmatched == [memberEntry])
    }

    // MARK: Files

    @Test func aMergedFramesFilesAreItsDocumentsAndEveryMembersWithTheirCompanions() throws {
        let roll = try MergeRollFixture()
        defer { roll.remove() }
        let members = [try roll.raw(1), try roll.raw(2)]
        let (url, _) = try roll.document(members, base: 1)
        #expect(try FrameFiles.members(of: url).map(\.lastPathComponent) == ["DSC04101.ARW", "DSC04102.ARW"])
        #expect(try FrameFiles.members(of: members[0]).isEmpty)
        #expect(try FrameFiles.files(of: url).map(\.lastPathComponent) == [
            "DSC04101-merged.argentmerge", "DSC04101-merged.argent", "DSC04101-merged.argentmasks", "DSC04101-merged.argentpatches",
            "DSC04101.ARW", "DSC04101.argent", "DSC04101.argentmasks", "DSC04101.argentpatches",
            "DSC04102.ARW", "DSC04102.argent", "DSC04102.argentmasks", "DSC04102.argentpatches",
        ])
        #expect(try FrameFiles.files(of: members[0]).map(\.lastPathComponent)
                == ["DSC04101.ARW", "DSC04101.argent", "DSC04101.argentmasks", "DSC04101.argentpatches"])
        #expect(MergeDocument.baseURL(of: url) == members[1] && MergeDocument.baseURL(of: members[0]) == members[0])
    }

    /// Move to Roll takes the document, the merged frame's sidecars and every member with its own, each raw recorded as it
    /// arrives; the frame arrives as one merged frame, its members' bytes untouched.
    @Test func aMergedFrameMovesWithEveryMember() async throws {
        let roll = try MergeRollFixture()
        defer { roll.remove() }
        let members = [try roll.raw(1), try roll.raw(2), try roll.raw(3)]
        let other = try roll.raw(4)
        let (url, _) = try roll.document(members, base: 1)
        for file in [url] + members { try roll.sidecars(of: file) }
        let bytes = try members.map { try Data(contentsOf: $0) }
        let tokyo = roll.root.appendingPathComponent("Tokyo", isDirectory: true)
        try FileManager.default.createDirectory(at: tokyo, withIntermediateDirectories: true)
        let outcomes = FrameFiles.move([url], into: tokyo)
        #expect(outcomes == [.moved(tokyo.appendingPathComponent(url.lastPathComponent))])
        let left = try FileManager.default.contentsOfDirectory(atPath: roll.folder.path).filter { !$0.hasPrefix(".") }
        #expect(left == [other.lastPathComponent])
        let arrived = await RollScanner.scan(tokyo)
        #expect(arrived.frames.map(\.name) == ["DSC04101-merged"] && arrived.brokenMerges.isEmpty)
        #expect(try arrived.frames[0].rawURLs.map { try Data(contentsOf: $0) } == bytes)
        for file in [url] + members {
            for companion in FrameFiles.companions(of: file) {
                let moved = tokyo.appendingPathComponent(companion.lastPathComponent)
                #expect(try String(contentsOf: moved, encoding: .utf8) == companion.lastPathComponent)
            }
        }
        // Each raw, and the document, has its arrival recorded, as a raw moved alone does.
        let digest = { (file: URL) in try SourceDigests.read(tokyo.appendingPathComponent(file.lastPathComponent)).sha256 }
        for file in [url] + members {
            #expect(FrameFiles.arrival(of: tokyo.appendingPathComponent(file.lastPathComponent), sha256: try digest(file)) != nil)
        }
    }

    /// A member the document names in another case moves under the name it has: a move never renames a raw.
    @Test func aMemberMovesUnderItsOwnName() throws {
        let roll = try MergeRollFixture()
        defer { roll.remove() }
        let members = [try roll.raw(1), try roll.raw(2)]
        let (url, document) = try roll.document(members, base: 1)
        var renamed = document
        renamed.members[1].fileName = "dsc04102.arw"
        try renamed.write(to: url)
        #expect(try FrameFiles.members(of: url).map(\.lastPathComponent) == ["DSC04101.ARW", "DSC04102.ARW"])
        let tokyo = roll.root.appendingPathComponent("Tokyo", isDirectory: true)
        try FileManager.default.createDirectory(at: tokyo, withIntermediateDirectories: true)
        #expect(FrameFiles.move([url], into: tokyo).map(\.isMoved) == [true])
        #expect(try FileManager.default.contentsOfDirectory(atPath: tokyo.path).filter { $0.hasSuffix(".ARW") || $0.hasSuffix(".arw") }.sorted()
                == ["DSC04101.ARW", "DSC04102.ARW"])
    }

    /// A folder that holds a file of a member's name, or of a member's recipe's, keeps it, and nothing of the frame moves.
    @Test func aMemberNameTakenKeepsTheWholeFrame() throws {
        let roll = try MergeRollFixture()
        defer { roll.remove() }
        let members = [try roll.raw(1), try roll.raw(2)]
        let (url, _) = try roll.document(members, base: 1)
        let tokyo = roll.root.appendingPathComponent("Tokyo", isDirectory: true)
        try FileManager.default.createDirectory(at: tokyo, withIntermediateDirectories: true)
        try Data("theirs".utf8).write(to: tokyo.appendingPathComponent("DSC04102.argent"))
        #expect(FrameFiles.move([url], into: tokyo) == [.nameTaken])
        #expect(([url] + members).allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
    }

    /// A missing member stops Move to Roll before anything moves, leaving the document and remaining members untouched.
    @Test func aMissingMemberStopsTheMoveWithoutTouchingTheRoll() throws {
        let roll = try MergeRollFixture()
        defer { roll.remove() }
        let members = [try roll.raw(1), try roll.raw(2), try roll.raw(3)]
        let (url, _) = try roll.document(members, base: 1)
        for file in [url] + members { try roll.sidecars(of: file) }
        try FileManager.default.removeItem(at: members[1])
        let tokyo = roll.root.appendingPathComponent("Tokyo", isDirectory: true)
        try FileManager.default.createDirectory(at: tokyo, withIntermediateDirectories: true)

        let outcomes = FrameFiles.move([url], into: tokyo)
        #expect(outcomes == [.failed("DSC04101-merged needs DSC04102.ARW, which is no longer there")])
        for file in [url, members[0], members[2]] {
            #expect(FileManager.default.fileExists(atPath: file.path))
            for companion in FrameFiles.companions(of: file) {
                #expect(FileManager.default.fileExists(atPath: companion.path))
            }
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: tokyo.path).isEmpty)
    }

    /// Remove from Roll's files: the document, its sidecars, and every member with its own, to the Trash.
    @Test func aMergedFrameGoesToTheTrashWithEveryMember() throws {
        let roll = try MergeRollFixture()
        defer { roll.remove() }
        let members = [try roll.raw(1), try roll.raw(2)]
        let (url, _) = try roll.document(members, base: 1)
        for file in [url] + members { try roll.sidecars(of: file) }
        let outcomes = FrameFiles.trash([url], trashing: roll.trashing)
        #expect(outcomes == [.moved(roll.trash.appendingPathComponent(url.lastPathComponent))])
        #expect(try FileManager.default.contentsOfDirectory(atPath: roll.folder.path).filter { !$0.hasPrefix(".") }.isEmpty)
        #expect(try Set(FileManager.default.contentsOfDirectory(atPath: roll.trash.path))
                == Set(try FrameFiles.files(of: roll.trash.appendingPathComponent(url.lastPathComponent)).map(\.lastPathComponent)))
    }

    /// A member that cannot follow its document is told as a companion left behind, and keeps its own sidecars with it.
    @Test func aMemberThatStaysIsToldAsLeftBehind() throws {
        let roll = try MergeRollFixture()
        defer { roll.remove() }
        let members = [try roll.raw(1), try roll.raw(2)]
        let (url, _) = try roll.document(members, base: 1)
        for file in [url] + members { try roll.sidecars(of: file) }
        let outcomes = FrameFiles.trash([url]) { file in
            if file == members[1] { throw CocoaError(.fileWriteNoPermission) }
            return try roll.trashing(file)
        }
        guard case .partiallyMoved(_, let failures)? = outcomes.first else {
            Issue.record("expected a partial move, got \(outcomes)")
            return
        }
        #expect(failures.map(\.file) == [members[1]] && outcomes[0].isMoved && outcomes[0].failures == failures)
        let kept = [members[1]] + FrameFiles.companions(of: members[1])
        for file in kept {
            #expect(FileManager.default.fileExists(atPath: file.path))
            #expect(!FileManager.default.fileExists(atPath: roll.trash.appendingPathComponent(file.lastPathComponent).path))
        }
        let trashed = [url] + FrameFiles.companions(of: url) + [members[0]] + FrameFiles.companions(of: members[0])
        for file in trashed {
            #expect(!FileManager.default.fileExists(atPath: file.path))
            #expect(FileManager.default.fileExists(atPath: roll.trash.appendingPathComponent(file.lastPathComponent).path))
        }
    }

    /// Separate Frames' files: the document and the merged frame's sidecars to the Trash; every member stays with its own
    /// recipe, bytes untouched, and is a frame again on the next scan. Nothing but a document is separated.
    @Test func separatingTrashesOnlyTheDocumentAndItsSidecars() async throws {
        let roll = try MergeRollFixture()
        defer { roll.remove() }
        let members = [try roll.raw(1), try roll.raw(2)]
        let (url, _) = try roll.document(members, base: 1)
        for file in [url] + members { try roll.sidecars(of: file) }
        let before = try members.map { (try Data(contentsOf: $0), SourceStamp.of($0)) }
        let outcome = FrameFiles.separate(url, trashing: roll.trashing)
        #expect(outcome == .moved(roll.trash.appendingPathComponent(url.lastPathComponent)))
        #expect(try Set(FileManager.default.contentsOfDirectory(atPath: roll.trash.path))
                == ["DSC04101-merged.argentmerge", "DSC04101-merged.argent", "DSC04101-merged.argentmasks", "DSC04101-merged.argentpatches"])
        for (member, (bytes, stamp)) in zip(members, before) {
            #expect(try Data(contentsOf: member) == bytes && SourceStamp.of(member) == stamp)
            for companion in FrameFiles.companions(of: member) {
                #expect(try String(contentsOf: companion, encoding: .utf8) == companion.lastPathComponent)
            }
        }
        let scanned = await RollScanner.scan(roll.folder)
        #expect(scanned.frames.map(\.name) == ["DSC04101", "DSC04102"])
        #expect(FrameFiles.separate(members[0], trashing: roll.trashing) == .failed("DSC04101.ARW is not a merged frame"))
        #expect(FileManager.default.fileExists(atPath: members[0].path))
    }

    /// A merge document and a RAW sharing the same stem never share sidecars: `move` refuses a destination holding a
    /// same-stem counterpart, and `separate` / `trash` leave sidecars owned by the RAW untouched.
    @Test func sameStemRawSidecarsAreNeverClobberedOrTrashed() throws {
        let roll = try MergeRollFixture()
        defer { roll.remove() }
        let members = [try roll.raw(1), try roll.raw(2)]
        let (docURL, _) = try roll.document(members, base: 1)

        // Relocation: destination holding an unedited same-stem RAW refuses the merge document, and vice versa.
        let tokyo = roll.root.appendingPathComponent("Tokyo", isDirectory: true)
        try FileManager.default.createDirectory(at: tokyo, withIntermediateDirectories: true)
        let sameStemRawInDest = tokyo.appendingPathComponent("DSC04101-merged.ARW")
        try Data(contentsOf: members[0]).write(to: sameStemRawInDest)
        #expect(FrameFiles.move([docURL], into: tokyo) == [.nameTaken])
        #expect(FileManager.default.fileExists(atPath: docURL.path))

        // Separating a merge document placed beside an adjusted same-stem RAW trashes only the document, not the RAW's sidecars.
        let sameStemRaw = roll.folder.appendingPathComponent("DSC04101-merged.ARW")
        try Data(contentsOf: members[0]).write(to: sameStemRaw)
        let stock = Stock(id: "toy", displayName: "Toy", status: "synthetic", boxSpeed: 400, densityRange: 2.5,
                          exposurePerUnit: SIMD3(0.8, 0.85, 0.8), negative: LUT3D.identity(size: 5), print: LUT3D.identity(size: 5))
        let rawFrame = Frame(id: 0, url: sameStemRaw, info: ARWFrameInfo())
        let rawRecipe = Recipe(frame: rawFrame, byteCount: RecipeStore.byteCount(of: sameStemRaw), stock: stock,
                               stockDigest: stock.digest, roll: RollControls(), own: FrameControls())
        try rawRecipe.encoded().write(to: RecipeStore.besideRaw(sameStemRaw))
        try Data("masks-for-raw".utf8).write(to: RecipeStore.masksBesideRaw(sameStemRaw))
        try Data("patches-for-raw".utf8).write(to: RecipeStore.patchesBesideRaw(sameStemRaw))

        let outcome = FrameFiles.separate(docURL, trashing: roll.trashing)
        #expect(outcome == .moved(roll.trash.appendingPathComponent(docURL.lastPathComponent)))
        #expect(!FileManager.default.fileExists(atPath: docURL.path))
        #expect(FileManager.default.fileExists(atPath: sameStemRaw.path))
        #expect(try Data(contentsOf: RecipeStore.besideRaw(sameStemRaw)) == rawRecipe.encoded())
        #expect(try String(contentsOf: RecipeStore.masksBesideRaw(sameStemRaw), encoding: .utf8) == "masks-for-raw")
        #expect(try String(contentsOf: RecipeStore.patchesBesideRaw(sameStemRaw), encoding: .utf8) == "patches-for-raw")
        #expect(try FileManager.default.contentsOfDirectory(atPath: roll.trash.path) == [docURL.lastPathComponent])
    }

    /// Scanning reads the raws' headers and the documents and writes nothing: no raw is written, moved or renamed.
    @Test func scanningAMergeLeavesItsRawsAsTheyAre() async throws {
        let roll = try MergeRollFixture()
        defer { roll.remove() }
        let members = [try roll.raw(1), try roll.raw(2)]
        let (url, _) = try roll.document(members, base: 1)
        let before = try ([url] + members).map { (try Data(contentsOf: $0), SourceStamp.of($0)) }
        _ = await RollScanner.scan(roll.folder)
        _ = RollCoverStore.read(roll.folder)
        let after = try ([url] + members).map { (try Data(contentsOf: $0), SourceStamp.of($0)) }
        #expect(before.map(\.0) == after.map(\.0) && before.map(\.1) == after.map(\.1))
        #expect(try FileManager.default.contentsOfDirectory(atPath: roll.folder.path).sorted()
                == ["DSC04101-merged.argentmerge", "DSC04101.ARW", "DSC04102.ARW"])
    }

    // MARK: The library

    /// The library counts a roll's raws for the import record and its frames for the page.
    @Test func aRollsCoversCountItsRawsAndTheFramesItShows() throws {
        let roll = try MergeRollFixture()
        defer { roll.remove() }
        let members = [try roll.raw(1), try roll.raw(2), try roll.raw(3)]
        try roll.raw(4)
        try roll.document(members, base: 1)
        let read = try #require(RollCoverStore.read(roll.folder))
        #expect(read.frameCount == 4 && read.shownFrameCount == 2 && read.covers.count == 2)
        var entry = BookmarkStore.LibraryRoll(id: UUID(), path: roll.folder.path, name: "Kyoto", bookmark: Data(), origin: .inPlace,
                                              added: Date())
        entry.count(raws: read.frameCount, shown: read.shownFrameCount)
        #expect(entry.frameCount == 4 && entry.framesShown == 2)
        entry.count(raws: 3, shown: 3)
        #expect(entry.frameCount == 3 && entry.shownFrameCount == nil && entry.framesShown == 3)
        entry.count(raws: nil, shown: 2)
        #expect(entry.frameCount == nil && entry.framesShown == nil)
        // A roll with no document reads as before.
        try FileManager.default.removeItem(at: MergeDocument.url(firstMember: members[0]))
        let plain = try #require(RollCoverStore.read(roll.folder))
        #expect(plain.frameCount == 4 && plain.shownFrameCount == 4 && plain.covers.count == 4)
    }

    // MARK: Pixels

    /// Until the merge can make them, asking a decoder for a merged frame's pixels fails cleanly, by its file's name.
    @Test func aDecoderRefusesAMergedFramesFile() throws {
        let roll = try MergeRollFixture()
        defer { roll.remove() }
        let members = [try roll.raw(1), try roll.raw(2)]
        let (url, _) = try roll.document(members, base: 1)
        let gpu = try GPU()
        let refused = MergedFrameNeedsMerge(document: url)
        #expect(throws: refused) { try AppleRawDecoder(gpu: gpu).decode(url, options: DecodeOptions()) }
        for route in [DecoderRoute.raw9, .inHouse, .apple] {
            let decoder = ChosenDecoder(gpu: gpu, choices: DecoderChoices(route: route))
            #expect(throws: refused) { try decoder.decode(url, options: DecodeOptions()) }
        }
        #expect(throws: refused) { try InHouseDecoder(gpu: gpu).decode(url, options: DecodeOptions()) }
        #expect(refused.errorDescription == "DSC04101-merged is a merged frame, made from its RAW files by a merge")
    }
}

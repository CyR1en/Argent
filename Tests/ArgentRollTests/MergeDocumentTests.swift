import ArgentCore
import CryptoKit
import Foundation
import Testing
@testable import ArgentRoll

/// The merge document (docs/bracket-merge-plan.md, sections 3.5 and 5.3): one merge is one set of bytes, whatever writes it
/// and however often; a later version's file is refused whole and never written over; what is read is checked.
@Suite struct MergeDocumentTests {
    static let fixedID = UUID(uuidString: "6F0D3C1A-2B4E-4F5A-8C7D-9E0F1A2B3C4D")!

    static func member(_ name: String, stops: Double = 0, homography: [Double] = MergeDocument.identity,
                       included: Bool = true, capture: Double? = 1_796_000_000.5) -> MergeDocument.Member {
        MergeDocument.Member(fileName: name, byteCount: 4096, captureDate: capture.map { Date(timeIntervalSince1970: $0) },
                             sha256: String(repeating: "0f", count: 32), exposureStops: stops, homography: homography,
                             isIncluded: included)
    }

    static func document(base: Int = 1, members: [MergeDocument.Member]? = nil) -> MergeDocument {
        MergeDocument(id: fixedID, law: 1, registration: 1, base: base, members: members ?? [
            member("DSC04101.ARW", stops: 2.0, homography: [1, 0, 0.001, 0, 1, -0.0005, 0, 0, 1]),
            member("DSC04102.ARW"),
            member("DSC04103.ARW", stops: -1.9871, included: false),
        ])
    }

    private func folder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("argent-merge-document-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test func aDocumentIsNamedForItsFirstFrame() {
        #expect(MergeDocument.name(firstMember: "DSC04101") == "DSC04101-merged")
        #expect(MergeDocument.name(firstMember: "DSC04101.ARW") == "DSC04101-merged")
        #expect(MergeDocument.url(firstMember: URL(fileURLWithPath: "/Rolls/Kyoto/DSC04101.ARW")).path
                == "/Rolls/Kyoto/DSC04101-merged.argentmerge")
        #expect(MergeDocument.format == "camera.argent.merge" && MergeDocument.currentVersion == 1)
        #expect(MergeDocument.fileExtension == "argentmerge")
    }

    /// The bytes, key by key: the layout, the sorted keys, each number as Swift writes it and the dates to the millisecond.
    @Test func theSameMergeIsTheSameBytes() throws {
        let expected = """
        {
          "base": 1,
          "format": "camera.argent.merge",
          "id": "6F0D3C1A-2B4E-4F5A-8C7D-9E0F1A2B3C4D",
          "law": 1,
          "members": [
            {
              "byteCount": 4096,
              "captureDate": "2026-11-30T00:53:20.500Z",
              "exposureStops": 2.0,
              "fileName": "DSC04101.ARW",
              "homography": [1.0, 0.0, 0.001, 0.0, 1.0, -0.0005, 0.0, 0.0, 1.0],
              "isIncluded": true,
              "sha256": "0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f"
            },
            {
              "byteCount": 4096,
              "captureDate": "2026-11-30T00:53:20.500Z",
              "exposureStops": 0.0,
              "fileName": "DSC04102.ARW",
              "homography": [1.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 1.0],
              "isIncluded": true,
              "sha256": "0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f"
            },
            {
              "byteCount": 4096,
              "captureDate": "2026-11-30T00:53:20.500Z",
              "exposureStops": -1.9871,
              "fileName": "DSC04103.ARW",
              "homography": [1.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 1.0],
              "isIncluded": false,
              "sha256": "0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f"
            }
          ],
          "registration": 1,
          "version": 1
        }

        """
        let document = Self.document()
        let bytes = try document.encoded()
        #expect(String(decoding: bytes, as: UTF8.self) == expected)
        // Read and written again, and written twice: the same bytes.
        #expect(try MergeDocument.decode(bytes) == document)
        #expect(try MergeDocument.decode(bytes).encoded() == bytes)
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let a = root.appendingPathComponent("A-merged.argentmerge"), b = root.appendingPathComponent("B-merged.argentmerge")
        try document.write(to: a)
        try MergeDocument.read(a).write(to: b)
        #expect(try Data(contentsOf: a) == bytes && Data(contentsOf: b) == bytes)
        // So its SHA-256, the merged frame's identity, is too.
        #expect(try SourceDigests.read(a).sha256 == SourceDigests.read(b).sha256)
        #expect(try SourceDigests.read(a).sha256 == SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined())
    }

    @Test(arguments: [(0.1, "0.1"), (-0.0, "0.0"), (0.0, "0.0"), (1e-5, "1e-05"), (1.0 / 3, "0.3333333333333333"), (-2.5, "-2.5"),
                      (1e21, "1e+21")])
    func numbersAreWrittenAsSwiftsShortestText(_ value: Double, _ text: String) throws {
        #expect(MergeDocument.number(value) == text)
        // JSON reads it back as the same number.
        let read = try JSONDecoder().decode([Double].self, from: Data("[\(text)]".utf8))
        #expect(read == [value == 0 ? 0 : value])
    }

    @Test func aDateOutsideMillisecondsAndStringsWithQuotesKeepTheirMeaning() throws {
        #expect(MergeDocument.quoted("a \"b\" \\ c\u{1}") == "\"a \\\"b\\\" \\\\ c\\u0001\"")
        // A capture time is kept to the millisecond, as a recipe keeps one.
        var document = Self.document()
        document.members[0].captureDate = Date(timeIntervalSince1970: 1_796_000_000.123_456)
        let read = try MergeDocument.decode(document.encoded())
        let kept = try #require(read.members[0].captureDate)
        #expect(abs(kept.timeIntervalSince1970 - 1_796_000_000.123) < 1e-6)
        #expect(MergeDocument.sameCapture(read.members[0].captureDate, document.members[0].captureDate))
        #expect(!MergeDocument.sameCapture(read.members[0].captureDate, nil))
        // No capture time at all is written as such.
        document.members[1].captureDate = nil
        #expect(try MergeDocument.decode(document.encoded()).members[1].captureDate == nil)
    }

    /// A later version's file is refused before anything in it is read, and stays as it is: never written over.
    @Test func aLaterVersionIsRefusedWholeAndNeverWrittenOver() throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("DSC04101-merged.argentmerge")
        let later = String(decoding: try Self.document().encoded(), as: UTF8.self)
            .replacingOccurrences(of: "\"version\": 1", with: "\"version\": 2, \"weights\": {\"sky\": 0.5}")
        try Data(later.utf8).write(to: url)
        #expect(throws: MergeDocument.ReadFailure.newerVersion(2)) { try MergeDocument.read(url) }
        #expect(MergeDocument.ReadFailure.newerVersion(2).errorDescription?.contains("made by a newer Argent") == true)
        #expect(throws: MergeDocument.ReadFailure.newerVersion(2)) { try Self.document().write(to: url) }
        #expect(try Data(contentsOf: url) == Data(later.utf8))
        // Even one this version could not otherwise read: the version decides first.
        try Data(#"{"format": "camera.argent.merge", "version": 3, "members": "not yet known"}"#.utf8).write(to: url)
        #expect(throws: MergeDocument.ReadFailure.newerVersion(3)) { try MergeDocument.read(url) }
    }

    /// A document whose merge law or registration version is newer than this build's is refused as a newer version
    /// and never written over, and `FrameDecoder` refuses an in-memory document with a newer law too.
    @Test func aLaterLawOrRegistrationIsRefusedAndNeverWrittenOver() throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("DSC04101-merged.argentmerge")
        let baseJSON = String(decoding: try Self.document().encoded(), as: UTF8.self)
        for (key, version) in [("law", BracketMerge.lawVersion + 1), ("registration", BracketRegistration.version + 1)] {
            let later = Data(baseJSON.replacingOccurrences(of: "\"\(key)\": 1", with: "\"\(key)\": \(version)").utf8)
            try later.write(to: url)
            #expect(throws: MergeDocument.ReadFailure.newerVersion(version)) { try MergeDocument.read(url) }
            #expect(throws: MergeDocument.ReadFailure.newerVersion(version)) { try Self.document().write(to: url) }
            #expect(try Data(contentsOf: url) == later)
        }

        // An in-memory document with a higher law version is refused by `FrameDecoder`.
        var newer = Self.document()
        newer.law = BracketMerge.lawVersion + 1
        let members = newer.memberURLs(beside: url).map { Frame.Merge.Member(url: $0, info: ARWFrameInfo()) }
        let frame = Frame(id: 0, url: url, info: ARWFrameInfo(), merge: Frame.Merge(document: newer, members: members))
        let decoder = FrameDecoder(gpu: try GPU())
        #expect(throws: MergeDocument.ReadFailure.newerVersion(newer.law)) {
            _ = try decoder.decode(frame) { _ in Issue.record("must not decode"); throw MergeDocument.ReadFailure.wrongFormat }
        }
    }

    /// `RollDeveloper.sourceUnchanged` checks verified member stamps in addition to the document's own stamp, and
    /// `changedWhileDeveloping` names a merged frame as a merge while keeping an ordinary raw's wording.
    @Test func sourceUnchangedChecksVerifiedMembersAndReportsMerge() throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let docURL = root.appendingPathComponent("DSC04101-merged.argentmerge")
        let baseURL = root.appendingPathComponent("DSC04102.ARW")
        try Self.document().write(to: docURL)
        try Data("raw-v1".utf8).write(to: baseURL)
        let docStamp = try #require(SourceStamp.of(docURL))
        let baseStamp = try #require(SourceStamp.of(baseURL))

        let members = Self.document().memberURLs(beside: docURL).map { Frame.Merge.Member(url: $0, info: ARWFrameInfo()) }
        let merged = Frame(id: 0, url: docURL, info: ARWFrameInfo(), merge: Frame.Merge(document: Self.document(), members: members))
        let raw = Frame(id: 1, url: baseURL, info: ARWFrameInfo())
        let stock = Stock(id: "test", displayName: "Test", status: "synthetic", boxSpeed: 400, densityRange: 2.5,
                          exposurePerUnit: SIMD3(0.8, 0.85, 0.8), negative: LUT3D.identity(size: 5), print: LUT3D.identity(size: 5))
        let recipe = Recipe(frame: merged, byteCount: Int(docStamp.size), stock: stock, stockDigest: stock.digest,
                            roll: RollControls(), own: FrameControls(), previous: nil)
        var job = RollDeveloper.Job(frame: merged, recipe: recipe)
        job.verifiedMembers = [baseURL: baseStamp]

        #expect(RollDeveloper.sourceUnchanged(job, source: docStamp))
        try Data("raw-v2-different-size".utf8).write(to: baseURL)
        #expect(!RollDeveloper.sourceUnchanged(job, source: docStamp))
        #expect(RollDeveloper.changedWhileDeveloping(merged) == "DSC04101-merged: the merge changed while it was developed")
        #expect(RollDeveloper.changedWhileDeveloping(raw) == "DSC04102: the raw changed while it was developed")
    }

    @Test func whatIsNotAMergeIsSaidSo() throws {
        #expect(throws: MergeDocument.ReadFailure.wrongFormat) { try MergeDocument.decode(Data("not json".utf8)) }
        #expect(throws: MergeDocument.ReadFailure.wrongFormat) {
            try MergeDocument.decode(Data(#"{"format": "camera.argent.recipe", "version": 1}"#.utf8))
        }
        let missingBase = String(decoding: try Self.document().encoded(), as: UTF8.self).replacingOccurrences(of: "\"base\": 1,", with: "")
        #expect(throws: MergeDocument.ReadFailure.self) { try MergeDocument.decode(Data(missingBase.utf8)) }
    }

    /// Each rule a document is held to, read or written.
    static func breaking(_ rule: String, _ d: inout MergeDocument) {
        switch rule {
        case "one frame": d.members = [d.members[1]]; d.base = 0
        case "ten frames": d.members = (1...10).map { member("DSC0\($0).ARW") }
        case "a base outside them": d.base = 3
        case "a base left out": d.members[1].isIncluded = false
        case "a homography of eight": d.members[0].homography.removeLast()
        case "a homography not finite": d.members[0].homography[2] = .nan
        case "an exposure not finite": d.members[0].exposureStops = .infinity
        case "a name twice": d.members[2].fileName = "dsc04101.arw"
        case "a path": d.members[0].fileName = "../Tokyo/DSC04101.ARW"
        case "a folder's file": d.members[0].fileName = "100MSDCF/DSC04101.ARW"
        case "a hidden file": d.members[0].fileName = ".DSC04101.ARW"
        case "not a RAW file": d.members[0].fileName = "DSC04101.JPG"
        case "no SHA-256": d.members[0].sha256 = "ABC"
        case "no size": d.members[0].byteCount = 0
        case "no law": d.law = 0
        default: Issue.record("no rule \(rule)")
        }
    }

    @Test(arguments: ["one frame", "ten frames", "a base outside them", "a base left out", "a homography of eight",
                      "a homography not finite", "an exposure not finite", "a name twice", "a path", "a folder's file",
                      "a hidden file", "not a RAW file", "no SHA-256", "no size", "no law"])
    func aDocumentThatBreaksARuleIsNeitherWrittenNorRead(_ rule: String) throws {
        var document = Self.document()
        try document.validate()
        Self.breaking(rule, &document)
        #expect(throws: MergeDocument.ReadFailure.self, "\(rule)") { try document.encoded() }
        // The same document as JSON another writer made, read.
        let encoder = JSONEncoder()
        encoder.nonConformingFloatEncodingStrategy = .convertToString(positiveInfinity: "inf", negativeInfinity: "-inf", nan: "nan")
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(document)
        #expect(throws: (any Error).self, "\(rule)") { try MergeDocument.decode(data) }
    }

    @Test func nineFramesAndTwoAreBrackets() throws {
        var document = Self.document(base: 0, members: (1...9).map { Self.member("DSC0\($0).ARW") })
        try document.validate()
        document.members = Array(document.members.prefix(2))
        try document.validate()
        #expect(document.memberURLs(beside: URL(fileURLWithPath: "/R/x-merged.argentmerge")).map(\.path) == ["/R/DSC01.ARW", "/R/DSC02.ARW"])
    }
}

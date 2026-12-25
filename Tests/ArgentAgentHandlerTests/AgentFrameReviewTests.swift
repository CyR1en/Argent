@testable import ArgentAgent
@testable import ArgentApp
@testable import ArgentCore
import ArgentRoll
import ArgentTestSupport
import CoreGraphics
import Foundation
import ImageIO
import Testing

@MainActor
@Suite(.serialized, .timeLimit(.minutes(3)))
struct AgentFrameReviewTests {
    private typealias Review = AgentFrameReview

    @Test func pagesEndBetweenGroups() async throws {
        // Runs of two, five, one, three and one.
        let fixture = try await Fixture(prints: [0, 0, 5, 5, 5, 5, 5, 9, 12, 12, 12, 15])
        defer { fixture.remove() }
        fixture.model.setFlag(true, for: fixture.frames[2])
        fixture.model.flagFilter = .flagged
        let whole = try await fixture.review(["page_size": .integer(48)])
        #expect(whole.frames.map { $0["name"] } == (0..<12).map { .string(Fixture.name($0)) })
        #expect(whole.frames.map { $0["flagged"] == .bool(true) } == (0..<12).map { $0 == 2 })
        #expect(whole.frames.map { $0["group"] } == ["g1", "g1", "g3", "g3", "g3", "g3", "g3", nil, "g9", "g9", "g9", nil].map { $0.map(AgentValue.string) ?? .null })
        #expect(whole.groups.map { $0["id"] } == [.string("g1"), .string("g3"), .string("g9")])
        #expect(whole.groups.allSatisfy { $0["continues"] == .bool(false) } && whole.cursor == .null)

        var pages: [Fixture.Page] = []
        var cursor = AgentValue.null
        repeat {
            var arguments: AgentObject = ["page_size": .integer(4)]
            if cursor != .null { arguments["cursor"] = cursor }
            pages.append(try await fixture.review(arguments))
            cursor = pages.last!.cursor
        } while cursor != .null
        #expect(pages.map(\.frames.count) == [2, 5, 4, 1])
        #expect(withoutRevisions(pages.flatMap(\.frames)) == withoutRevisions(whole.frames))
        #expect(withoutRevisions(pages.flatMap(\.groups)) == withoutRevisions(whole.groups))
        let reads = await fixture.reads.frames
        #expect(Set(reads).count == 12 && reads.count == 12)
    }

    @Test func onlyTheFramesKeptAreReadAndGrouped() async throws {
        // Runs of two, three and two, of which the middle one's middle frame and a frame alone are not flagged.
        let fixture = try await Fixture(prints: [0, 0, 5, 5, 5, 9, 12, 12])
        defer { fixture.remove() }
        for index in [0, 1, 2, 4, 6, 7] { fixture.model.setFlag(true, for: fixture.frames[index]) }
        let whole = try await fixture.review(["only": .string("flagged")])
        #expect(whole.frames.map { $0["name"] } == [0, 1, 2, 4, 6, 7].map { .string(Fixture.name($0)) })
        // A group is named by its first frame's place in the whole roll, whatever is kept.
        #expect(whole.frames.map { $0["group"] } == ["g1", "g1", "g3", "g3", "g7", "g7"].map(AgentValue.string) && whole.cursor == .null)
        #expect(await fixture.reads.frames.count == 6)

        let first = try await fixture.review(["only": .string("flagged"), "page_size": .integer(3)])
        #expect(withoutRevisions(first.frames) == withoutRevisions(Array(whole.frames.prefix(2))))
        // A frame unflagged between the pages is gone from the next, and nothing after it is missed.
        fixture.model.setFlag(false, for: fixture.frames[2])
        let rest = try await fixture.review(["only": .string("flagged"), "cursor": first.cursor])
        #expect(rest.frames.map { $0["name"] } == [4, 6, 7].map { .string(Fixture.name($0)) })
        #expect(rest.frames.map { $0["group"] } == [.null, .string("g7"), .string("g7")] && rest.cursor == .null)

        for frame in fixture.frames { fixture.model.setFlag(false, for: frame) }
        let none = try await fixture.review(["only": .string("flagged")])
        #expect(none.frames.isEmpty && none.groups.isEmpty && none.cursor == .null)
    }

    @Test func aMissedFocusAtAPagesEndIsNotCutOffFromItsGroup() async throws {
        let fixture = try await Fixture(prints: [0, 0, 9, 9, 0, 5])
        defer { fixture.remove() }
        fixture.blurs = [0.5, 0.5, 8, nil, 0.5, 0.5]
        for size in 1...4 as ClosedRange<Int64> {
            let page = try await fixture.review(["page_size": .integer(size)])
            #expect(page.frames.map { $0["group"] } == Array(repeating: .string("g1"), count: 5), "\(size)")
            let rest = try await fixture.review(["page_size": .integer(size), "cursor": page.cursor])
            #expect(rest.frames.map { $0["name"] } == [.string(Fixture.name(5))] && rest.cursor == .null, "\(size)")
        }
    }

    @Test func aMergedFrameIsJudgedByItsBase() async throws {
        let files = try AgentFixtureRoll.make()
        defer { try? files.remove() }
        let raws = ["DSC00003.ARW", "DSC00002.ARW", "DSC00001.ARW"].map(files.roll.appendingPathComponent)
        let members = try raws.enumerated().map { index, raw in
            MergeDocument.Member(fileName: raw.lastPathComponent, byteCount: Int64(RecipeStore.byteCount(of: raw)),
                                 captureDate: try ARWFrameInfo.read(from: raw).captureDate, sha256: try SourceDigests.read(raw).sha256,
                                 exposureStops: Double(index - 1), isIncluded: true)
        }
        try MergeDocument(law: 1, registration: 1, base: 1, members: members).write(to: MergeDocument.url(firstMember: raws[0]))
        let model = agentFixtureModel(files), state = AgentState()
        await model.open(files.roll)
        await model.manualRestoreTask?.value
        let context = AgentToolContext(model: model, state: state, connectionID: UUID(),
                                       openingID: try #require(state.references.synchronize(with: model)), stage: .two,
                                       deadline: ContinuousClock.now.advanced(by: .seconds(20)), checkAccess: { _ throws(AgentCode) in },
                                       reportProgress: { _, _ in })
        let readings = Review.Readings()
        let page = try await Review.handler(readings: readings) { _, _ in .init(raw: .init(width: 6_000, height: 4_000)) }
            .run(AgentCall(tool: "review_frames", arguments: [:]), context)
        let merged = try agentTestObject(page.fields["frames"]?.array?.last)
        #expect(merged["name"] == .string("DSC00003-merged") && merged["issue"] == .string("preview_unavailable"))
        #expect(merged["bracket"] == .bool(false))
        let base = try #require(model.roll?.frames.last?.baseURL), source = try #require(SourceStamp.of(base))
        #expect(base.lastPathComponent == "DSC00002.ARW" && readings[.init(raw: base, source: source)] != nil)
    }

    @Test func aRunLongerThanAPageSaysThatItGoesOn() async throws {
        let fixture = try await Fixture(prints: Array(repeating: 0, count: 50))
        defer { fixture.remove() }
        let first = try await fixture.review(["page_size": .integer(1)])
        #expect(first.frames.count == 48 && first.groups.count == 1 && first.groups[0]["continues"] == .bool(true))
        let rest = try await fixture.review(["page_size": .integer(1), "cursor": first.cursor])
        #expect(rest.frames.count == 2 && rest.groups.map { $0["continues"] } == [.bool(false)] && rest.cursor == .null)
    }

    @Test func aRunOfLongNamesGoesOnOnTheNextPage() async throws {
        let fixture = try await Fixture(prints: Array(repeating: 0, count: 50), suffix: String(repeating: "📷", count: 112))
        defer { fixture.remove() }
        let first = try await fixture.review(["page_size": .integer(48)])
        let rest = try await fixture.review(["page_size": .integer(48), "cursor": first.cursor])
        for page in [first, rest] { #expect(try agentTestTextBytes(page.fields) <= AgentCatalogue.resultTextMaximum) }
        #expect((first.frames + rest.frames).map { $0["name"] } == fixture.frames.map { AgentResultBuilder.label($0.name) })
        #expect((first.groups + rest.groups).map { $0["continues"] } == [.bool(true), .bool(false)] && rest.cursor == .null)
    }

    @Test func aGroupNamesItsSharpestFrameOnlyWhereItStandsOut() async throws {
        let fixture = try await Fixture(prints: [0, 0, 0, 5, 5, 9, 9, 12, 12])
        defer { fixture.remove() }
        fixture.blurs = [1.4, 0.5, 3, 0.5, 0.6, nil, 2, 0.5, 0.5]
        fixture.withoutPicture = [8]
        let page = try await fixture.review()
        let references = page.frames.map { $0["reference"] }
        #expect(page.groups.map { $0["sharpest"] } == [references[1], .null, references[6], .null])
        #expect(page.frames.map { $0["focus"] == .null } == [false, false, false, false, false, true, false, false, true])
        #expect(page.frames.map { $0["issue"] } == [nil, nil, nil, nil, nil, nil, nil, nil, .string("preview_unavailable")])
        #expect(page.frames[0]["face_quality"] == .number(0.123) && page.frames[1]["face_quality"] == .null)
        #expect(try agentTestObject(page.frames[0]["focus"])["blur_pixels"] == .number(1.4))
    }

    @Test func aBracketIsMarkedAndHasNoSharpest() async throws {
        // Three exposures a second apart that Vision finds unlike, after a frame like the first of them.
        let fixture = try await Fixture(prints: [0, 0, 5, 0, 0], shutters: [250, 250, 1_000, 60, 60], seconds: [0, 10, 11, 12, 30])
        defer { fixture.remove() }
        fixture.blurs = [0.5, 0.5, 9, 2, 0.5]
        let page = try await fixture.review()
        #expect(page.frames.map { $0["bracket"] } == [false, true, true, true, false].map(AgentValue.bool))
        #expect(page.frames.map { $0["group"] } == [.null, .string("g2"), .string("g2"), .string("g2"), .null])
        #expect(page.groups.map { $0["sharpest"] } == [.null])
    }

    @Test func theRegionIsWhereTheFrameShowsItNow() async throws {
        let fixture = try await Fixture(prints: [0])
        defer { fixture.remove() }
        // Sharp in the upper left, less so in the lower right.
        fixture.partBlur = { part in
            if part.contains(CGPoint(x: 0.2, y: 0.2)) { return 0.5 }
            if part.contains(CGPoint(x: 0.8, y: 0.7)) { return 1.5 }
            return 4
        }
        func focus(_ geometry: GeometrySettings) async throws -> (blur: Double, region: CGRect)? {
            try fixture.edit(geometry)
            let value = try await fixture.review().frames[0]["focus"]
            guard value != .null else { return nil }
            let focus = try agentTestObject(value)
            return (try Fixture.number(focus["blur_pixels"]), try Fixture.rectangle(focus["region"]))
        }
        let cases: [(GeometrySettings, CGPoint, Double)] = [
            (.identity, CGPoint(x: 0.2, y: 0.2), 0.5),
            (try .init(orientation: .init(quarterTurns: 1)), CGPoint(x: 0.8, y: 0.2), 0.5),
            (try .init(orientation: .init(flipHorizontal: true)), CGPoint(x: 0.8, y: 0.2), 0.5),
            (try .init(orientation: .init(flipVertical: true)), CGPoint(x: 0.2, y: 0.8), 0.5),
            (try .init(crop: .init(x: 0.1, y: 0, width: 0.5, height: 0.5)), CGPoint(x: 0.2, y: 0.4), 0.5),
            // The sharpest part is cropped away: the sharpest of what the frame still shows is told instead.
            (try .init(crop: .init(x: 0.5, y: 0.5, width: 0.5, height: 0.5)), CGPoint(x: 0.6, y: 0.4), 1.5),
        ]
        for (geometry, point, blur) in cases {
            let found = try #require(await focus(geometry), "\(geometry)")
            #expect(found.blur == blur, "\(geometry)")
            #expect(found.region.insetBy(dx: -0.001, dy: -0.001).contains(point), "\(found.region) for \(geometry)")
            #expect(max(found.region.width, found.region.height) < 0.27, "\(found.region) for \(geometry)")
        }
        // Too little of the raw is left for a part to be judged.
        #expect(try await focus(.init(crop: .init(x: 0.18, y: 0.18, width: 0.05, height: 0.05))) == nil)
        #expect(await fixture.reads.frames.count == 1)
    }

    @Test(arguments: [.up, .upMirrored, .down, .downMirrored, .leftMirrored, .right, .rightMirrored, .left] as [CGImagePropertyOrientation])
    func aPartIsWhereAnUprightPictureHasIt(_ orientation: CGImagePropertyOrientation) throws {
        let part = CGRect(x: 0.1, y: 0.25, width: 0.2, height: 0.125)
        let canvas = try #require(CGContext(data: nil, width: 300, height: 200, bitsPerComponent: 8, bytesPerRow: 0, space: OutputSpace.sRGB.colorSpace,
                                           bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        canvas.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
        canvas.fill(CGRect(x: 30, y: 200 - 50 - 25, width: 60, height: 25))
        let upright = EmbeddedJPEG.oriented(try #require(canvas.makeImage()), orientation)
        let bytes = [UInt8](try #require(upright.dataProvider?.data) as Data)
        let lit = (0..<(upright.width * upright.height)).filter { bytes[$0 / upright.width * upright.bytesPerRow + $0 % upright.width * 4] > 127 }
        let columns = lit.map { $0 % upright.width }, rows = lit.map { $0 / upright.width }
        let shown = try #require(Review.ShownPicture(raw: .init(width: 6_000, height: 4_000), orientation: orientation, geometry: .identity))
        let place = try #require(shown.place(of: part))
        let width = Double(upright.width), height = Double(upright.height)
        #expect(abs(place.minX - Double(columns.min()!) / width) < 0.001 && abs(place.maxX - Double(columns.max()! + 1) / width) < 0.001)
        #expect(abs(place.minY - Double(rows.min()!) / height) < 0.001 && abs(place.maxY - Double(rows.max()! + 1) / height) < 0.001)
    }

    @Test func viewFrameTakesEveryRegion() throws {
        let grid = FocusMeasure.Grid(width: 7_008, height: 4_672)
        for geometry in [GeometrySettings.identity, try .init(orientation: .init(quarterTurns: 3)).straightened(to: 3.7, sourceWidth: 7_008, sourceHeight: 4_672)] {
            let shown = try #require(Review.ShownPicture(raw: .init(width: 7_008, height: 4_672), orientation: .up, geometry: geometry))
            let places = (0..<grid.parts).compactMap { shown.place(of: grid.part($0)) }
            #expect(geometry == .identity ? places.count == grid.parts : (1_000..<grid.parts).contains(places.count))
            #expect(places.allSatisfy { $0.minX >= 0 && $0.minY >= 0 && $0.minX + $0.width <= 1 && $0.minY + $0.height <= 1 })
        }
    }

    @Test func anEmbeddedPictureOfAnotherShapeLiesInTheMiddleOfTheRaw() throws {
        let map = FocusMap(grid: .init(width: 1_024, height: 512), blurs: Array(repeating: 1, count: FocusMeasure.Grid(width: 1_024, height: 512).parts))
        let raw = ARWLayout.Size(width: 6_000, height: 4_000)
        let wide = try #require(Review.Reading.Focus(map, picture: .init(width: 6_000, height: 3_000), raw: raw)?.sharpest())
        #expect(wide.region == CGRect(x: 0, y: 0.125, width: 0.5, height: 0.75) && wide.blur == 1)
        let half = try #require(Review.Reading.Focus(map, picture: .init(width: 3_000, height: 2_000), raw: raw)?.sharpest())
        #expect(half.blur == 2)
        #expect(Review.Reading.Focus(map, picture: .init(width: 1_616, height: 1_080), raw: raw) == nil)
    }

    private nonisolated static let samples = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent("samples")
    private nonisolated static let sample = samples.appendingPathComponent("ILCE-7M4_DSC06676_FullFrame-LossLess-Compressed-Small.ARW")

    /// However the frame is turned and cropped, view_frame shows the same thing at the region: what it shows there in the plain frame.
    @Test(.enabled(if: FileManager.default.fileExists(atPath: sample.path), "Stage the verified CC0 samples"))
    func viewFrameShowsTheSharpestPartAtTheRegion() async throws {
        let files = try AgentFixtureRoll.make()
        defer { try? files.remove() }
        let folder = files.root.appendingPathComponent("CC0")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let raw = try Data(contentsOf: Self.sample)
        try raw.write(to: folder.appendingPathComponent("A.ARW"))
        try Self.turned(raw, to: .right).write(to: folder.appendingPathComponent("B.ARW"))
        try await Task.sleep(for: .milliseconds(2_100))
        let model = agentFixtureModel(files), state = AgentState(), readings = Review.Readings()
        model.measureFrame = { _ in .stopped }
        await model.open(folder)
        await model.manualRestoreTask?.value
        let frames = try #require(model.roll?.frames)
        let opening = try #require(state.references.synchronize(with: model))
        for frame in frames {
            let analysis = ExposureAnalysis(meanStops: 0.2, validWeight: 1)
            model.record(FrameMeasurement(analysis: analysis, source: try SourceDigests.read(frame.url).source), for: frame)
        }

        func call(_ handler: AgentToolHandler, _ tool: String, _ arguments: AgentObject = [:]) async throws -> AgentToolResult {
            let context = AgentToolContext(model: model, state: state, connectionID: UUID(), openingID: opening, stage: .two,
                                           deadline: ContinuousClock.now.advanced(by: .seconds(20)), checkAccess: { _ throws(AgentCode) in },
                                           reportProgress: { _, _ in })
            let result = try await handler.run(AgentCall(tool: tool, arguments: arguments), context)
            try #require(result.code == nil, "\(result.fields)")
            return result
        }
        func shown(_ slot: Int, _ geometry: GeometrySettings = .identity) async throws -> (blur: Double, picture: CGImage) {
            let baseline = AutomaticBaseline(sourceSHA256: try SourceDigests.read(frames[slot].url).sha256, stockID: "toy",
                                             stockDigest: try #require(model.stockDigests.first), controls: RollControls(), aim: PrintAim(),
                                             analysisVersion: "test", baseRender: Recipe.Render(settings: DevelopSettings(), grain: .off))
            model.manualEdits[frames[slot].url] = ManualEdit(adjustments: ManualAdjustments.identity.settingGeometry(geometry), baseline: baseline)
            let page = try await call(Review.handler(readings: readings), "review_frames")
            let reviewed = try #require(page.fields["frames"]?.array)
            let frame = try agentTestObject(reviewed[slot]), focus = try agentTestObject(frame["focus"])
            let closer: AgentObject = ["reference": try #require(frame["reference"]), "crop": try #require(focus["region"])]
            let jpeg = try #require(try await call(AgentFrameView.handler(), "view_frame", closer).pictures.first)
            let source = try #require(CGImageSourceCreateWithData(jpeg as CFData, nil))
            return (try Fixture.number(focus["blur_pixels"]), try #require(CGImageSourceCreateImageAtIndex(source, 0, nil)))
        }

        let plain = try await shown(0)
        #expect(plain.blur < 0.6)
        let straightened = try GeometrySettings(orientation: .init(quarterTurns: 0)).straightened(to: 2, sourceWidth: 3_504, sourceHeight: 2_336)
        let cases: [(Int, GeometrySettings, CGImagePropertyOrientation)] = [
            (0, try .init(orientation: .init(quarterTurns: 1)), .right), (0, try .init(orientation: .init(flipHorizontal: true)), .upMirrored),
            (0, try .init(crop: .init(x: 0.3, y: 0, width: 0.5, height: 0.6)), .up), (0, straightened, .up),
            (1, .identity, .right), (1, try .init(orientation: .init(quarterTurns: 1)), .down),
        ]
        for (slot, geometry, turn) in cases {
            let (blur, picture) = try await shown(slot, geometry)
            #expect(blur == plain.blur, "\(geometry)")
            let expected = EmbeddedJPEG.oriented(plain.picture, turn)
            #expect(Self.likeness(picture, expected) > 0.8, "\(Self.likeness(picture, expected)) for \(geometry)")
            // The measure of likeness tells another way up apart.
            #expect(Self.likeness(picture, EmbeddedJPEG.oriented(expected, .down)) < 0.5, "\(geometry)")
        }
    }

    /// The raw with the orientation changed in each of its directories, as a camera held the other way writes it.
    private static func turned(_ raw: Data, to orientation: CGImagePropertyOrientation) throws -> Data {
        func short(_ offset: Int) -> Int { Int(raw[offset]) | Int(raw[offset + 1]) << 8 }
        func long(_ offset: Int) -> Int { short(offset) | short(offset + 2) << 16 }
        var turned = raw, directory = long(4), changed = 0
        while directory > 0 {
            let entries = (0..<short(directory)).map { directory + 2 + 12 * $0 }
            for entry in entries where short(entry) == 0x0112 {
                turned[entry + 8] = UInt8(orientation.rawValue)
                changed += 1
            }
            directory = long(directory + 2 + 12 * entries.count)
        }
        try #require(changed > 0)
        return turned
    }

    /// How alike two pictures are at 48 pixels a side, from -1 to 1.
    private static func likeness(_ a: CGImage, _ b: CGImage) -> Double {
        func values(_ image: CGImage) -> [Double] {
            let side = 48
            var bytes = [UInt8](repeating: 0, count: side * side)
            let canvas = CGContext(data: &bytes, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side,
                                   space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)!
            canvas.interpolationQuality = .high
            canvas.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
            let mean = Double(bytes.reduce(0) { $0 + Int($1) }) / Double(bytes.count)
            return bytes.map { Double($0) - mean }
        }
        let x = values(a), y = values(b)
        func sum(_ a: [Double], _ b: [Double]) -> Double { zip(a, b).reduce(0) { $0 + $1.0 * $1.1 } }
        return sum(x, y) / (sum(x, x) * sum(y, y)).squareRoot()
    }

    @Test func aSlowPageComesInPartsAndNoRawIsReadTwice() async throws {
        let fixture = try await Fixture(prints: Array(repeating: 0, count: 8))
        defer { fixture.remove() }
        await fixture.reads.hold(after: 0)
        let none = try await fixture.run(["page_size": .integer(5)], budget: .seconds(2))
        #expect(none.code == .timedOut)

        await fixture.reads.hold(after: 5)
        let began = ContinuousClock.now
        let part = try await fixture.review(["page_size": .integer(5)], budget: .seconds(2))
        #expect(ContinuousClock.now - began < .seconds(2))
        #expect(part.frames.count == 5 && part.groups.isEmpty && part.cursor == .null)
        #expect(part.fields["pending"] == .integer(3))
        #expect(part.fields["next"] == .string("Repeat the same call to measure the rest. The groups and next_cursor come with the last of them."))
        #expect(part.frames.allSatisfy { $0["group"] == .null && $0["issue"] == nil && $0["focus"] != .null })

        await fixture.reads.hold(after: nil)
        let whole = try await fixture.review(["page_size": .integer(5)])
        #expect(whole.frames.count == 8 && whole.fields["pending"] == .integer(0) && whole.fields["next"] == nil)
        #expect(Array(whole.frames.prefix(5)).map { $0["focus"] } == part.frames.map { $0["focus"] })
        let reads = await fixture.reads.frames
        #expect(reads.count == 8 && Set(reads).count == 8)
        #expect(await fixture.reads.mostAtOnce == 2)

        // A raw that changed is read again.
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_000)], ofItemAtPath: fixture.frames[3].url.path)
        _ = try await fixture.review(["page_size": .integer(5)])
        #expect(await fixture.reads.frames == reads + [Fixture.name(3)])
    }

    @Test func aCancelledCallStopsReading() async throws {
        let fixture = try await Fixture(prints: Array(repeating: 0, count: 8))
        defer { fixture.remove() }
        await fixture.reads.hold(after: 1)
        let call = Task { try await fixture.run() }
        try await Self.wait { await fixture.reads.frames.count == 3 }
        call.cancel()
        await #expect(throws: CancellationError.self) { try await call.value }
        await fixture.reads.hold(after: nil)
        try await Self.wait { await fixture.reads.stopped == 2 }
        #expect(await fixture.reads.frames.count == 3)
        // The next call starts again where that one was.
        #expect(try await fixture.review().frames.count == 8)
        #expect(await fixture.reads.frames.count == 10)
    }

    private static func wait(until isDone: () async -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while await !isDone() {
            try #require(ContinuousClock.now < deadline)
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    @Test func aDevelopAnotherRollAndLostAccessEndTheCall() async throws {
        let fixture = try await Fixture(prints: Array(repeating: 0, count: 8))
        defer { fixture.remove() }
        fixture.model.developPhase = .developing(DevelopProgress(total: 1))
        #expect(try await fixture.run().code == .developing)
        #expect(await fixture.reads.frames.isEmpty)
        fixture.model.developPhase = .idle

        fixture.onRead = { if $0 == Fixture.name(1) { fixture.model.developPhase = .developing(DevelopProgress(total: 1)) } }
        #expect(try await fixture.run().code == .developing)
        fixture.model.developPhase = .idle
        fixture.onRead = { if $0 == Fixture.name(4) { fixture.hasAccess = false } }
        #expect(try await fixture.run().code == .notAllowed)
        #expect(await fixture.reads.frames.count < 8)
        fixture.hasAccess = true
        fixture.onRead = { _ in }

        await fixture.reads.hold(after: 0)
        let call = Task { try await fixture.run() }
        let before = await fixture.reads.frames.count
        try await Self.wait { await fixture.reads.frames.count == before + 2 }
        let cursor = AgentRollCursor.value(opening: try #require(fixture.state.references.synchronize(with: fixture.model)), start: 1)
        await fixture.model.open(fixture.files.duplicateNamesRoll)
        await fixture.model.manualRestoreTask?.value
        await fixture.reads.hold(after: nil)
        #expect(try await call.value.code == .rollChanged)
        let stale = try await fixture.run(["cursor": cursor])
        #expect(stale.code == .rollChanged && stale.fields["field"] == .string("cursor"))
    }

    @Test func aRawThatCannotBeReadHasAnIssueAndNoGroup() async throws {
        let fixture = try await Fixture(prints: Array(repeating: 0, count: 6))
        defer { fixture.remove() }
        try FileManager.default.removeItem(at: fixture.frames[2].url)
        fixture.unreadable = [4]
        let page = try await fixture.review()
        #expect(page.frames.map { $0["issue"] == .string("source_unavailable") } == [false, false, true, false, true, false])
        #expect(page.frames.map { $0["group"] } == [.string("g1"), .string("g1"), .null, .null, .null, .null])
        #expect(page.frames[4]["focus"] == .null && page.fields["pending"] == .integer(0))
        // It may be readable the next time, as when a drive comes back.
        fixture.unreadable = []
        #expect(try await fixture.review().frames[4]["issue"] == nil)
    }

    @Test func theToolItselfNeedsOnlyDetailsAndChecksItsInput() async throws {
        let fixture = try AgentFixtureRoll.make()
        defer { try? fixture.remove() }
        let container = try agentTestContainer()
        defer { try? FileManager.default.removeItem(at: container) }
        let model = agentFixtureModel(fixture)
        await model.open(fixture.roll)
        await model.manualRestoreTask?.value
        let service = AgentService(container: container)
        service.start(for: model)
        try service.setEnabled(true)
        let connection = service.state.connect(hostName: "review-test")
        func call(_ arguments: AgentObject = [:]) async throws -> AgentToolResult {
            try #require(await service.dispatch(AgentCall(tool: "review_frames", arguments: arguments), from: connection, stage: .two))
        }
        #expect(try await call().code == .waitingForPerson)
        let opening = try #require(service.state.openingID)
        try #require(service.allow(connection, opening: opening, changeEdits: false, seePreviews: false))

        // The fixture's raws are headers without pictures.
        let page = try await call(["page_size": .integer(3)])
        let descriptor = try #require(AgentCatalogue.tools(at: .two).first { $0.name == "review_frames" })
        #expect(page.code == nil && page.pictures.isEmpty)
        #expect(MCPValidation.validatesToolOutput(page.fields, against: descriptor.outputSchema.json(at: .two)))
        let frames = try #require(page.fields["frames"]?.array)
        #expect(frames.count == 3 && frames.allSatisfy { $0.object?["issue"] == .string("source_unavailable") })

        for (arguments, code, field) in [
            (["page_size": .integer(49)], .outOfRange, "page_size"), (["page_size": .string("4")], .invalidArguments, "page_size"),
            (["page_size": .integer(0)], .outOfRange, "page_size"), (["cursor": .string("x")], .invalidArguments, "cursor"),
            (["cursor": .string("\(UUID().uuidString):1")], .rollChanged, "cursor"),
            (["only": .string("sharp")], .invalidArguments, "only"),
        ] as [(AgentObject, AgentCode, String)] {
            let refused = try await call(arguments)
            #expect(refused.code == code && refused.fields["field"] == .string(field), "\(arguments)")
        }
        #expect(try await call(["wanted": .string("flagged")]).code == .invalidArguments)
        await service.stop()
    }
}

extension AgentFrameReviewTests {
    /// What each read is asked for, and a gate to hold it at.
    private actor Reads {
        private(set) var frames: [String] = []
        private(set) var mostAtOnce = 0
        private(set) var stopped = 0
        private var running = 0
        private var limit: Int?

        /// Reads of the frames after this many wait until the gate moves.
        func hold(after limit: Int?) { self.limit = limit }

        func begin(_ frame: Frame, _ stop: AgentFrameReview.Stop) async throws {
            frames.append(frame.name)
            running += 1
            mostAtOnce = max(mostAtOnce, running)
            defer { running -= 1 }
            while let limit, frame.id >= limit { try? await Task.sleep(for: .milliseconds(5)) }
            do { try stop.check() } catch { stopped += 1; throw error }
        }
    }

    @MainActor private final class Fixture {
        struct Page {
            let fields: AgentObject
            let frames: [AgentObject]
            let groups: [AgentObject]
            var cursor: AgentValue { fields["next_cursor"] ?? .null }
        }

        let files: AgentFixtureRoll
        let model: RollModel
        let frames: [Frame]
        let state = AgentState()
        let reads = Reads()
        let readings = AgentFrameReview.Readings()
        let prints: [Float]
        var blurs: [Float?]
        var withoutPicture: Set<Int> = []
        var unreadable: Set<Int> = []
        var partBlur: ((CGRect) -> Float?)?
        var onRead: (String) -> Void = { _ in }
        var hasAccess = true

        static func name(_ index: Int) -> String { String(format: "DSC%05d", index + 1) }

        init(prints: [Float], suffix: String = "", shutters: [UInt32]? = nil, seconds: [Int]? = nil) async throws {
            self.prints = prints
            blurs = Array(repeating: 0.5, count: prints.count)
            files = try AgentFixtureRoll.make()
            do {
                let folder = files.root.appendingPathComponent("Review", isDirectory: true)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
                let header = try Data(contentsOf: files.roll.appendingPathComponent("DSC00001.ARW"))
                let date = try #require(header.range(of: Data("2026:10:21 ".utf8))).lowerBound
                for index in prints.indices {
                    var raw = header
                    let second = seconds?[index] ?? 5 * index
                    raw.replaceSubrange(date..<(date + 19), with: Data(String(format: "2026:10:21 10:%02d:%02d", second / 60, second % 60).utf8))
                    // The shutter's denominator lies before the aperture's two numbers.
                    let shutter = shutters?[index] ?? 250
                    raw.replaceSubrange((date - 12)..<(date - 8), with: withUnsafeBytes(of: shutter.littleEndian) { Data($0) })
                    try raw.write(to: folder.appendingPathComponent(Self.name(index) + suffix + ".ARW"))
                }
                model = agentFixtureModel(files)
                model.measureFrame = { _ in .stopped }
                await model.open(folder)
                await model.manualRestoreTask?.value
                frames = try #require(model.roll?.frames)
                try #require(frames.map(\.name) == prints.indices.map { Self.name($0) + suffix })
            } catch {
                try? files.remove()
                throw error
            }
        }

        func remove() { try? files.remove() }

        func edit(_ geometry: GeometrySettings) throws {
            var edit = try agentTestEdit(SourceDigests.read(frames[0].url).sha256, exposure: 1)
            edit.adjustments = edit.adjustments.settingGeometry(geometry)
            model.manualEdits[frames[0].url] = edit
        }

        static func number(_ value: AgentValue?) throws -> Double {
            if case .number(let number)? = value { return number }
            throw AgentCode.invalidArguments
        }

        static func rectangle(_ value: AgentValue?) throws -> CGRect {
            let box = try agentTestObject(value)
            return CGRect(x: try number(box["x"]), y: try number(box["y"]), width: try number(box["width"]), height: try number(box["height"]))
        }

        private func reading(_ index: Int) throws -> AgentFrameReview.Reading {
            onRead(Self.name(index))
            guard !unreadable.contains(index) else { throw AgentCode.sourceUnavailable }
            let size = ARWLayout.Size(width: 6_000, height: 4_000), grid = FocusMeasure.Grid(width: 6_000, height: 4_000)
            var reading = AgentFrameReview.Reading(raw: size)
            reading.print = [prints[index]]
            reading.faceQuality = index == 0 ? 0.12345 : nil
            let blur = partBlur ?? { [blurs] _ in blurs[index] }
            if !withoutPicture.contains(index) {
                reading.focus = .init(FocusMap(grid: grid, blurs: (0..<grid.parts).map { blur(grid.part($0)) }), picture: size, raw: size)
            }
            return reading
        }

        func run(_ arguments: AgentObject = [:], budget: Duration = .seconds(20)) async throws -> AgentToolResult {
            let opening = try #require(state.references.synchronize(with: model))
            let context = AgentToolContext(model: model, state: state, connectionID: UUID(), openingID: opening, stage: .two,
                                           deadline: ContinuousClock.now.advanced(by: budget),
                                           checkAccess: { [weak self] access throws(AgentCode) in
                                               guard self?.hasAccess == true, case .details = access else { throw .notAllowed }
                                           }, reportProgress: { _, _ in })
            let handler = AgentFrameReview.handler(readings: readings) { [reads, weak self] frame, stop in
                try await reads.begin(frame, stop)
                guard let self else { throw CancellationError() }
                return try await reading(frame.id)
            }
            let result: AgentToolResult
            do {
                result = try await handler.run(AgentCall(tool: "review_frames", arguments: arguments), context)
            } catch let code as AgentCode {
                result = AgentResultBuilder.error(code)
            }
            let descriptor = try #require(AgentCatalogue.tools(at: .two).first { $0.name == "review_frames" })
            if result.code == nil { #expect(MCPValidation.validatesToolOutput(result.fields, against: descriptor.outputSchema.json(at: .two))) }
            return AgentResultBuilder.build(result, for: descriptor, stage: .two)
        }

        func review(_ arguments: AgentObject = [:], budget: Duration = .seconds(20)) async throws -> Page {
            let result = try await run(arguments, budget: budget)
            try #require(result.code == nil, "\(result.fields)")
            return Page(fields: result.fields, frames: try #require(result.fields["frames"]?.array).map { try agentTestObject($0) },
                        groups: try #require(result.fields["groups"]?.array).map { try agentTestObject($0) })
        }
    }
}

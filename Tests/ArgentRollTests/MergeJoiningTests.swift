import CoreGraphics
import Foundation
import ImageIO
import Metal
import simd
import Testing
@testable import ArgentCore
@testable import ArgentRoll

/// Package D of docs/bracket-merge-plan.md (section 5.5), joining the merge to the roll: merged frames planned, written, scanned, previewed, measured,
/// cached and developed, on `BracketSynth`'s brackets of the CC0 uncompressed sample where `scripts/fetch-samples.sh` has
/// fetched it; and what needs no raw, on made-up frames.
enum Brackets {
    static var hasSample: Bool { FileManager.default.fileExists(atPath: SyntheticRaw.base.path) }

    /// A folder of its own under the suite's synthetic raws, holding the bracket `members` from `first`.
    static func roll(_ name: String, members: [BracketSynth.Member], first: Int = 4101,
                     noise: BracketSynth.Noise = .modelled(seed: 3)) throws -> (folder: URL, urls: [URL]) {
        let folder = SyntheticRaw.folder.appendingPathComponent(name, isDirectory: true)
        try? FileManager.default.removeItem(at: folder)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let urls = try BracketSynth.write(from: SyntheticRaw.base, into: folder, members: members, noise: noise, firstNumber: first)
        return (folder, urls)
    }

    /// Three frames 1.5 stops apart, 0.3 s apart, the brightest moved by two Bayer periods: a hand-held bracket.
    static let handHeld = [
        BracketSynth.Member(stops: -1.5),
        BracketSynth.Member(stops: 0, secondsAfterFirst: 0.3),
        BracketSynth.Member(stops: 1.5, shift: SIMD2(2, 1), secondsAfterFirst: 0.6),
    ]

    static func frames(_ urls: [URL]) throws -> [Frame] {
        try urls.enumerated().map { Frame(id: $0.offset, url: $0.element, info: try ARWFrameInfo.read(from: $0.element)) }
    }

    static func toyStock() -> Stock {
        Stock(id: "toy", displayName: "Toy", status: "synthetic", boxSpeed: 400, densityRange: 2.5,
              exposurePerUnit: SIMD3(0.8, 0.85, 0.8), negative: LUT3D.identity(size: 5), print: LUT3D.identity(size: 5))
    }

    static func sha256(_ urls: [URL]) throws -> [String] { try urls.map { try SourceDigests.read($0).sha256 } }
}

@Suite(.serialized, .syntheticRaws) struct MergePlannerTests {
    /// Section 3.1's refusals, each its own: one frame, a merged frame, two folders, two bodies, two lenses, two raw sizes,
    /// frames under a stop apart, and frames that do not show one scene; and a member that does not line up is left out
    /// with its line while the rest merge.
    @Test(.enabled(if: Brackets.hasSample))
    func whatCannotBeMergedIsRefused() throws {
        let (folder, urls) = try Brackets.roll("refusals", members: [
            BracketSynth.Member(stops: -1),
            BracketSynth.Member(stops: 0, secondsAfterFirst: 0.3),
            BracketSynth.Member(stops: 0.5, secondsAfterFirst: 0.6),
            // A header that says the member is a stop over the base when its pixels are the base's exposure.
            BracketSynth.Member(stops: 0, secondsAfterFirst: 0.9, headerStops: 1),
        ])
        let frames = try Brackets.frames(urls)
        let planner = try MergePlanner(decoderChoices: DecoderChoices(route: .raw9), digests: SourceDigests(settle: 0))
        func refusal(_ frames: [Frame], base: URL? = nil) -> MergePlanner.Refusal? {
            do { _ = try planner.plan(frames, base: base); return nil } catch { return error as? MergePlanner.Refusal }
        }
        #expect(refusal([frames[0]]) == .count(1))
        let merged = Frame(id: 9, url: folder.appendingPathComponent("DSC09999-merged.argentmerge"), info: frames[0].info)
        #expect(refusal([frames[0], merged]) == .alreadyMerged("DSC09999-merged"))
        #expect(refusal([frames[1], frames[2]]) == .tooClose)

        var otherBody = frames[1].info
        otherBody.model = "ILCE-7RM5"
        #expect(refusal([frames[0], Frame(id: 1, url: frames[1].url, info: otherBody)]) == .differentBodies)
        var otherLens = frames[1].info
        otherLens.lensMetadata.focalLength = (otherLens.lensMetadata.focalLength ?? 50) + 20
        #expect(refusal([frames[0], Frame(id: 1, url: frames[1].url, info: otherLens)]) == .differentLenses)

        let elsewhere = folder.appendingPathComponent("elsewhere", isDirectory: true)
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        let moved = elsewhere.appendingPathComponent(urls[1].lastPathComponent)
        try FileManager.default.copyItem(at: urls[1], to: moved)
        #expect(refusal([frames[0], Frame(id: 1, url: moved, info: frames[1].info)]) == .differentFolders)

        // A lossless M raw of the same body and lens, beside them: another raw size.
        let medium = FrameViewMeasureTests.root.appendingPathComponent("samples/ILCE-7M4_DSC06675_FullFrame-LossLess-Compressed-Medium.ARW")
        if FileManager.default.fileExists(atPath: medium.path) {
            let copy = folder.appendingPathComponent("DSC04199.ARW")
            try FileManager.default.copyItem(at: medium, to: copy)
            var info = try ARWFrameInfo.read(from: copy)
            info.lensMetadata = frames[0].info.lensMetadata
            info.model = frames[0].info.model
            #expect(refusal([frames[0], Frame(id: 1, url: copy, info: info)]) == .differentSizes)
        }

        // Two frames whose only other member's header lies: one scene, and nothing to weigh with the base. The refusal says
        // which it is, not that the scene differs.
        #expect(refusal([frames[1], frames[3]], base: urls[1]) == .exposuresDisagree("DSC04104"))
        #expect(MergePlanner.Refusal.exposuresDisagree("DSC04104").description == "DSC04104's exposure is not the one its header gives")
        #expect(MergePlanner.noFit([:]) == .notOneScene)
        #expect(MergePlanner.noFit([urls[2]: .doesNotLineUp, urls[3]: .exposureDisagrees(header: 1, measured: 0)]) == .notOneScene)
        #expect(MergePlanner.noFit([urls[2]: .exposureDisagrees(header: 1, measured: 0), urls[3]: .exposureDisagrees(header: 1, measured: 0)])
            == .exposuresDisagree(nil))

        // With a frame that does: the liar is left out, named, and the rest merge.
        let plan = try planner.plan([frames[0], frames[1], frames[3]], base: urls[1])
        #expect(plan.leftOut.map(\.url) == [urls[3]])
        #expect(plan.leftOut.first?.line == "DSC04104's exposure is not the one its header gives, and was left out")
        #expect(plan.document.members.map(\.isIncluded) == [true, true, false])
        #expect(plan.document.base == 1)
        #expect(plan.status == .linedUp)
        #expect(plan.documentURL.lastPathComponent == "DSC04101-merged.argentmerge")
        #expect(!FileManager.default.fileExists(atPath: plan.documentURL.path), "a plan writes nothing")

        // A raw a merge document beside it names is in that merge.
        try plan.document.write(to: plan.documentURL)
        #expect(refusal([frames[0], frames[2]]) == .inAnotherMerge(frame: "DSC04101", merge: "DSC04101-merged"))
    }

    /// The base by section 3.2's rule; a new base and a tick reuse the plan's decodes and fits, and give the same document
    /// as planning afresh on that base to within the fit's own precision.
    @Test(.enabled(if: Brackets.hasSample))
    func aReplanReusesTheFits() throws {
        let (_, urls) = try Brackets.roll("replan", members: Brackets.handHeld)
        let frames = try Brackets.frames(urls)
        let planner = try MergePlanner(decoderChoices: DecoderChoices(route: .raw9), digests: SourceDigests(settle: 0))
        var counts: [MergePlanner.Progress] = []
        let plan = try planner.plan(frames) { counts.append($0) }
        #expect(counts.first == .init(done: 0, total: 3) && counts.last == .init(done: 3, total: 3))
        #expect(plan.frame.baseURL == urls[1], "the exposure compensation nearest 0")
        #expect(plan.status == .handHeld || { if case .moved = plan.status { return true } else { return false } }())
        #expect(plan.preview.width == MergePlanner.fitLongSide)
        #expect(abs(plan.document.members[0].exposureStops + 1.5) < 0.05 && abs(plan.document.members[2].exposureStops - 1.5) < 0.05)
        #expect(plan.document.members[0].homography == MergeDocument.identity)
        #expect(plan.document.members[2].homography != MergeDocument.identity)
        #expect(plan.document.law == BracketMerge.lawVersion && plan.document.registration == BracketRegistration.version)
        let sha = try Brackets.sha256(urls)
        #expect(plan.document.members.map(\.sha256) == sha)

        let start = ContinuousClock.now
        let darker = try planner.replan(plan, base: urls[0])
        let elapsed = ContinuousClock.now - start
        let fresh = try planner.plan(frames, base: urls[0])
        print("MEASURE replan on another base \(elapsed); status \(darker.status.line)")
        #expect(darker.document.base == 0 && darker.document.id == plan.document.id)
        for (a, b) in zip(darker.document.members, fresh.document.members) {
            #expect(abs(a.exposureStops - b.exposureStops) < 0.02, "\(a.fileName): \(a.exposureStops) against \(b.exposureStops)")
            // Where a member's fit sends the centre of the base, in pixels at the fitted size.
            func centre(_ h: [Double]) -> SIMD2<Double> {
                let z = h[6] * 0.5 + h[7] * 0.5 + h[8]
                return SIMD2((h[0] * 0.5 + h[1] * 0.5 + h[2]) / z, (h[3] * 0.5 + h[4] * 0.5 + h[5]) / z) * Double(MergePlanner.fitLongSide)
            }
            #expect(simd_distance(centre(a.homography), centre(b.homography)) < 0.25, "\(a.fileName)")
        }

        let two = try planner.replan(plan, included: [urls[0], urls[1]])
        #expect(two.document.members.map(\.isIncluded) == [true, true, false] && two.status == .linedUp)
        #expect(throws: MergePlanner.Refusal.count(1)) { try planner.replan(plan, included: [urls[1]]) }
    }

    /// The whole of it: a bracket planned and written beside its raws, the base's settings carried, the roll scanned to one
    /// merged frame, its film and measurement made through `FrameDecoder`, the disk cache hit on a second open, a develop
    /// through `RollDeveloper` to `DSC04101-merged.jpg` with the base's metadata and a receipt naming its members, a resume
    /// that skips it, and not one raw, nor a member's recipe, changed.
    @Test(.enabled(if: Brackets.hasSample))
    func aMergeIsWrittenScannedPreviewedAndDeveloped() async throws {
        let (folder, urls) = try Brackets.roll("whole", members: Brackets.handHeld)
        let library = folder.appendingPathComponent("library", isDirectory: true), out = folder.appendingPathComponent("out", isDirectory: true)
        let frames = try Brackets.frames(urls)
        let digests = SourceDigests(settle: 0), writer = RecipeWriter(digests: digests), stock = Brackets.toyStock()
        let before = try Brackets.sha256(urls)

        // The base has its own Rated at and a recipe beside it; the darkest a recipe of its own.
        var own = FrameControls()
        own.ratedAt = .oneStopUnder
        let baseRecipe = Recipe(frame: frames[1], byteCount: RecipeStore.byteCount(of: urls[1]), stock: stock, stockDigest: stock.digest,
                                roll: RollControls(), own: own)
        try RecipeStore.write(baseRecipe, for: frames[1], library: library)
        try RecipeStore.write(Recipe(frame: frames[0], byteCount: RecipeStore.byteCount(of: urls[0]), stock: stock,
                                     stockDigest: stock.digest, roll: RollControls(), own: FrameControls()), for: frames[0], library: library)
        let memberSidecars = try [0, 1].map { try Data(contentsOf: RecipeStore.besideRaw(urls[$0])) }

        let planner = try MergePlanner(decoderChoices: DecoderChoices(route: .raw9), digests: digests)
        let plan = try planner.plan(frames)
        let written = try await MergeWriter.write(plan, library: library, recipeWriter: writer, digests: digests)
        let documentURL = folder.appendingPathComponent("DSC04101-merged.argentmerge")
        #expect(FileManager.default.fileExists(atPath: documentURL.path))
        let recipe = try #require(written.recipe)
        // A merged frame is new to the app: it takes the current output gamut mapping, which version 27 records.
        #expect(recipe.raw.fileName == "DSC04101-merged.argentmerge" && recipe.version == 27)
        #expect(recipe.render.outputGamut == OutputGamut.currentVersion)
        #expect(recipe.raw.sha256 == (try SourceDigests.read(documentURL).sha256))
        #expect(recipe.frame.ratedAt == .oneStopUnder && recipe.analysis == nil && recipe.develops.isEmpty)
        #expect(FileManager.default.fileExists(atPath: RecipeStore.besideRaw(documentURL).path))
        #expect(try [0, 1].map { try Data(contentsOf: RecipeStore.besideRaw(urls[$0])) } == memberSidecars)
        // A second merge of the same frames finds its name taken, and writes nothing.
        await #expect(throws: MergeWriter.Failure.exists("DSC04101-merged.argentmerge")) {
            _ = try await MergeWriter.write(plan, library: library, recipeWriter: writer, digests: digests)
        }

        let roll = await RollScanner.scan(folder, digests: digests)
        #expect(roll.frames.count == 1 && roll.brokenMerges.isEmpty)
        let merged = try #require(roll.frames.first)
        #expect(merged.isMerged && merged.url.standardizedFileURL == documentURL.standardizedFileURL && merged.baseURL.lastPathComponent == "DSC04102.ARW")

        // The sheet: its film and its measurement from the merged 960-pixel decode, kept on disk under the document.
        let cache = LinearDiskCache(folder: folder.appendingPathComponent("cache", isDirectory: true))
        let films = try FilmPreviews(stocks: [stock], diskCache: cache, decoderChoices: DecoderChoices(route: .raw9), digests: digests)
        let film = await films.film(merged, stock: 0, settings: DevelopSettings(), space: .sRGB, maxPixelSize: 600)
        #expect(film != nil)
        let measured = await films.measurement(merged)
        #expect(measured != nil && films.decodeCount == 1 && films.diskHitCount == 0)
        cache.flush()
        let reopened = try FilmPreviews(stocks: [stock], diskCache: cache, decoderChoices: DecoderChoices(route: .raw9), digests: digests)
        let again = await reopened.measurement(merged)
        #expect(reopened.diskHitCount == 1 && reopened.decodeCount == 0)
        #expect(again?.analysis == measured?.analysis, "measured from the same pixels against the same clip")

        // The develop.
        let developer = try RollDeveloper(stocks: [stock], software: "Argent test", library: library, digests: digests,
                                          decoderChoices: DecoderChoices(route: .raw9), recipeWriter: writer)
        let start = ContinuousClock.now
        let outcomes = await developer.develop([RollDeveloper.Job(frame: merged, recipe: recipe)], to: out, output: OutputSettings())
        let file = out.appendingPathComponent("DSC04101-merged.jpg")
        print("MEASURE merged frame of 3 developed to JPEG through the test's toy stock in \(ContinuousClock.now - start)")
        #expect(outcomes == [.developed(file)])
        let properties = try #require(CGImageSourceCreateWithURL(file as CFURL, nil).flatMap { CGImageSourceCopyPropertiesAtIndex($0, 0, nil) as? [CFString: Any] })
        let exif = try #require(properties[kCGImagePropertyExifDictionary] as? [CFString: Any])
        #expect((exif[kCGImagePropertyExifExposureTime] as? Double).map { abs($0 - (frames[1].info.exposureTime ?? 0)) < 1e-9 } == true,
                "the base's metadata")
        let saved = try #require(RecipeStore.read(for: merged, library: library, digests: digests))
        let receipt = try #require(saved.develops.last?.merge)
        #expect(receipt.law == BracketMerge.lawVersion && receipt.base == "DSC04102.ARW")
        #expect(receipt.members.map(\.fileName) == urls.map(\.lastPathComponent) && receipt.members.map(\.sha256) == before)
        #expect(receipt.document == recipe.raw.sha256)
        #expect(saved.develops.last?.rawFile == merged.url.path)
        let resumed = await developer.develop([RollDeveloper.Job(frame: merged, recipe: saved)], to: out, output: OutputSettings())
        #expect(resumed == [.alreadyDeveloped(file)])

        #expect(try Brackets.sha256(urls) == before, "no raw was written")
        #expect(try [0, 1].map { try Data(contentsOf: RecipeStore.besideRaw(urls[$0])) } == memberSidecars)
    }

    /// Edit Merge writes its document in place and rebinds the merged frame's recipe, keeping its settings; a member
    /// changed since fails the merged frame's decode and its develop, naming the member.
    @Test(.enabled(if: Brackets.hasSample))
    func editMergeRebindsAndAChangedMemberIsNamed() async throws {
        let (folder, urls) = try Brackets.roll("edit", members: Brackets.handHeld)
        let library = folder.appendingPathComponent("library", isDirectory: true)
        let frames = try Brackets.frames(urls)
        let digests = SourceDigests(settle: 0), writer = RecipeWriter(digests: digests), stock = Brackets.toyStock()
        var own = FrameControls()
        own.ratedAt = .oneStopOver
        try RecipeStore.write(Recipe(frame: frames[1], byteCount: RecipeStore.byteCount(of: urls[1]), stock: stock,
                                     stockDigest: stock.digest, roll: RollControls(), own: own), for: frames[1], library: library)
        let planner = try MergePlanner(decoderChoices: DecoderChoices(route: .raw9), digests: digests)
        _ = try await MergeWriter.write(try planner.plan(frames), library: library, recipeWriter: writer, digests: digests)
        let merged = try #require(await RollScanner.scan(folder, digests: digests).frames.first)
        let id = try #require(merged.merge?.document.id)

        let editing = try planner.plan(editing: merged)
        #expect(editing.document == merged.merge?.document, "a merge edited and left as it was is the same document")
        let darker = try planner.replan(editing, base: urls[0])
        let written = try await MergeWriter.write(darker, library: library, recipeWriter: writer, digests: digests)
        let document = try MergeDocument.read(merged.url)
        #expect(document.base == 0 && document.id == id)
        let recipe = try #require(written.recipe)
        #expect(recipe.raw.sha256 == (try SourceDigests.read(merged.url).sha256) && recipe.frame.ratedAt == .oneStopOver)
        let rescanned = try #require(await RollScanner.scan(folder, digests: digests).frames.first)
        #expect(rescanned.baseURL.lastPathComponent == urls[0].lastPathComponent)
        #expect(RecipeStore.read(for: rescanned, library: library, digests: digests)?.frame.ratedAt == .oneStopOver)

        // The brightest member written over with other bytes of its size.
        var bytes = try Data(contentsOf: urls[2])
        bytes[bytes.count - 1] ^= 0xFF
        try bytes.write(to: urls[2])
        let decoder = FrameDecoder(gpu: try GPU(), digests: SourceDigests(settle: 0))
        let chosen = ChosenDecoder(gpu: decoder.gpu, choices: DecoderChoices(route: .raw9))
        var options = DecodeOptions()
        options.maxLongSide = 480
        options.lensCorrection = false
        #expect(throws: FrameDecoder.Failure.memberChanged(frame: "DSC04101-merged", member: "DSC04103.ARW")) {
            _ = try decoder.decode(rescanned, with: chosen, options: options, check: .same)
        }
        let developer = try RollDeveloper(stocks: [stock], software: "Argent test", library: library, digests: SourceDigests(settle: 0),
                                          decoderChoices: DecoderChoices(route: .raw9), recipeWriter: writer)
        let outcomes = await developer.develop([RollDeveloper.Job(frame: rescanned, recipe: recipe)],
                                               to: folder.appendingPathComponent("out"), output: OutputSettings())
        #expect(outcomes == [.failed("DSC04101-merged needs DSC04103.ARW as it was merged, and it has changed")])
    }

    /// A raw's decode through `FrameDecoder` is the decoder's own, bit for bit (G7's promise at the front).
    @Test(.enabled(if: Brackets.hasSample))
    func aRawDecodesAsItDidBefore() throws {
        let gpu = try GPU()
        let chosen = ChosenDecoder(gpu: gpu, choices: DecoderChoices(route: .raw9))
        let frame = Frame(id: 0, url: SyntheticRaw.base, info: try ARWFrameInfo.read(from: SyntheticRaw.base))
        var options = DecodeOptions()
        options.maxLongSide = 960
        options.lensCorrection = false
        let direct = try chosen.decode(frame.url, options: options)
        let through = try FrameDecoder(gpu: gpu).decode(frame, with: chosen, options: options)
        #expect(ExposureAnalyzer.pixels(of: direct.texture) == ExposureAnalyzer.pixels(of: through.texture))
        #expect(direct.decoderVersion == through.decoderVersion && direct.pins == through.pins)
        #expect(FrameDecoder.clipFloorStops(of: frame) == ExposureAnalyzer.clipFloorStops)
    }

    /// G6: the sheet's merge, its members decoded at 960 pixels, against the develop's, its members decoded whole in the
    /// develop's tiles, area-resized onto the same pixels, in linear light after a σ = 2 px blur: CIEDE2000 mean at most
    /// 1.0 and 95th percentile at most 2.0, the rule the frame view's picture is held to against the resized develop
    /// (`PreviewOutputMeasureTests.normalSize`). The base alone, decoded both ways, is measured beside it, and so are the
    /// moved regions each size finds.
    @Test(.enabled(if: Brackets.hasSample))
    func theSheetsMergeAgreesWithTheDevelopsResized() async throws {
        let (folder, urls) = try Brackets.roll("g6", members: Brackets.handHeld)
        let frames = try Brackets.frames(urls)
        let digests = SourceDigests(settle: 0)
        let planner = try MergePlanner(decoderChoices: DecoderChoices(route: .raw9), digests: digests)
        let plan = try planner.plan(frames)
        try plan.document.write(to: plan.documentURL)
        let merged = try #require(await RollScanner.scan(folder, digests: digests).frames.first)
        let gpu = try GPU(maxIdlePoolBytes: 0)
        let decoder = ChosenDecoder(gpu: gpu, choices: DecoderChoices(route: .raw9), contextPerDecode: true)
        let front = FrameDecoder(gpu: gpu, digests: digests)

        var sheet = DecodeOptions()
        sheet.maxLongSide = FilmPreviews.previewLongSide
        sheet.lensCorrection = false
        var develop = DecodeOptions()
        develop.tileSize = RollDeveloper.decodeTile
        develop.learnedTileSize = RollDeveloper.learnedDecodeTile
        develop.lensCorrection = false

        func resized(_ frame: LinearFrame, width: Int, height: Int) async throws -> PooledTexture {
            let target = try gpu.texturePool.acquire(width: width, height: height)
            let commandBuffer = try #require(gpu.queue.makeCommandBuffer())
            try AreaResize(gpu: gpu).encode(frame.texture, to: target.texture, into: commandBuffer)
            commandBuffer.commit()
            await commandBuffer.completed()
            return target
        }
        func compare(_ small: LinearFrame, _ whole: LinearFrame) async throws -> PreviewOutputMeasureTests.Differences {
            let target = try await resized(whole, width: small.width, height: small.height)
            let p = PreviewOutputMeasureTests.Picture(small.texture, width: small.width, height: small.height).blurred(sigma: 2)
            let q = PreviewOutputMeasureTests.Picture(target.texture, width: small.width, height: small.height).blurred(sigma: 2)
            return PreviewOutputMeasureTests.differences(p, q, border: 8)
        }

        let small = try front.merge(merged, check: .same, wantsMoved: false) { try decoder.decode($0, options: sheet) }
        let whole = try front.merge(merged, check: .same, wantsMoved: false) { try decoder.decode($0, options: develop) }
        let mergeDifference = try await compare(small.frame, whole.frame)
        let baseSmall = try decoder.decode(merged.baseURL, options: sheet), baseWhole = try decoder.decode(merged.baseURL, options: develop)
        let baseDifference = try await compare(baseSmall, baseWhole)
        print("MEASURE G6 merge \(small.frame.width)x\(small.frame.height) against \(whole.frame.width)x\(whole.frame.height) resized: \(mergeDifference.text); moved regions \(small.movedRegions) at the sheet's size, \(whole.movedRegions) whole, \(plan.movedRegions) at \(MergePlanner.fitLongSide)")
        print("MEASURE G6 base alone: \(baseDifference.text)")
        #expect(mergeDifference.mean <= 1.0 && mergeDifference.p95 <= 2.0, "\(mergeDifference.text)")
        #expect(small.ceilingStops == whole.ceilingStops)
    }

    /// A merged frame's clip for Auto's measurement is its own ceiling, its base's raised by the stops its darkest member is
    /// under the base, and what `BracketMerge` reports.
    @Test(.enabled(if: Brackets.hasSample))
    func aMergedFramesClipIsItsCeiling() async throws {
        let (folder, urls) = try Brackets.roll("ceiling", members: [
            BracketSynth.Member(stops: -2), BracketSynth.Member(stops: 0, secondsAfterFirst: 0.3),
            BracketSynth.Member(stops: 2, secondsAfterFirst: 0.6),
        ])
        let digests = SourceDigests(settle: 0)
        let planner = try MergePlanner(decoderChoices: DecoderChoices(route: .raw9), digests: digests)
        let plan = try planner.plan(try Brackets.frames(urls))
        try plan.document.write(to: plan.documentURL)
        let merged = try #require(await RollScanner.scan(folder, digests: digests).frames.first)
        let ceiling = try #require(FrameDecoder.ceilingStops(of: merged))
        #expect(ceiling == plan.ceilingStops)
        let own = try #require(FrameDecoder.ceilingStops(of: Frame(id: 0, url: urls[1], info: merged.info)))
        let darkest = plan.document.members[0].exposureStops
        #expect(abs(ceiling - (own - darkest)) < 1e-9 && abs(darkest + 2) < 0.05)
        #expect(abs(Double(FrameDecoder.clipFloorStops(of: merged)) - (Double(ExposureAnalyzer.clipFloorStops) - darkest)) < 1e-4)
    }
}

/// What needs no raw: the fits composed for another base, section 3.2's base, the disk cache's keys, the develop's
/// receipt and gate, and Auto's arrivals.
@Suite struct MergedFrameUnitTests {
    /// The moved mask reaches the dialog top row first: a frame texture holds the picture's bottom in row 0, and read as it
    /// lies the red of Show lay upside down over the picture (seen on a bracket with a block moved, 2026-12-04).
    @Test func theMovedMaskIsReadTopRowFirst() throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r8Unorm, width: 4, height: 3, mipmapped: false)
        descriptor.storageMode = .shared
        let texture = try #require(device.makeTexture(descriptor: descriptor))
        // Row 0, the picture's bottom, is 10s; the picture's top row, stored last, is 30s with one pixel marked.
        var stored: [UInt8] = [10, 10, 10, 10, 20, 20, 20, 20, 30, 255, 30, 30]
        texture.replace(region: MTLRegionMake2D(0, 0, 4, 3), mipmapLevel: 0, withBytes: &stored, bytesPerRow: 4)
        let coverage = try #require(MergePlanner.Plan.coverage(of: texture))
        #expect(coverage.width == 4 && coverage.height == 3)
        #expect(coverage.bytes == [30, 255, 30, 30, 20, 20, 20, 20, 10, 10, 10, 10])

        descriptor.pixelFormat = .rgba8Unorm
        #expect(MergePlanner.Plan.coverage(of: try #require(device.makeTexture(descriptor: descriptor))) == nil)
    }

    @Test func aFitComposesWithTheInverseOfTheNewBases() {
        let a: [Double] = [1.001, 0.002, 0.003, -0.001, 0.999, -0.002, 0.0001, 0.0002, 1]
        let b: [Double] = [0.998, -0.003, 0.001, 0.002, 1.002, 0.004, -0.0002, 0.0001, 1]
        let identity = MergePlanner.normalised(MergePlanner.product(a, MergePlanner.inverse(a)))
        #expect(zip(identity, MergeDocument.identity).allSatisfy { abs($0 - $1) < 1e-12 })
        // a then b's inverse, then b: a again.
        let back = MergePlanner.normalised(MergePlanner.product(MergePlanner.product(a, MergePlanner.inverse(b)), b))
        #expect(zip(back, a).allSatisfy { abs($0 - $1) < 1e-12 })
    }

    @Test func theBaseIsTheCompensationNearestZero() {
        func frame(_ index: Int, bias: Double?, time: Double) -> Frame {
            Frame(id: index, url: URL(fileURLWithPath: "/roll/DSC0000\(index).ARW"),
                  info: ARWFrameInfo(captureDate: Date(timeIntervalSince1970: Double(index)), exposureTime: time, fNumber: 4,
                                     iso: 100, exposureBias: bias))
        }
        let frames = [frame(0, bias: -1, time: 1 / 500), frame(1, bias: 0, time: 1 / 250), frame(2, bias: 1, time: 1 / 125)]
        let exposures = try! MergePlanner.exposures(of: frames)
        #expect(MergePlanner.defaultBase(frames, exposures: exposures) == frames[1].url)
        // No compensation written: the middle exposure; of two, the darker.
        let unwritten = [frame(0, bias: nil, time: 1 / 500), frame(1, bias: nil, time: 1 / 125),
                         frame(2, bias: nil, time: 1 / 250), frame(3, bias: nil, time: 1 / 60)]
        #expect(MergePlanner.defaultBase(unwritten, exposures: try! MergePlanner.exposures(of: unwritten)) == unwritten[2].url)
    }

    @Test func aRawsDiskKeyIsAsItWasAndAMergedOnesIsItsOwn() {
        let sha = String(repeating: "a", count: 64)
        let raw = LinearDiskCache.key(sha256: sha, longSide: 960, decoderVersion: "9", lensCorrection: false)
        #expect(raw == LinearDiskCache.key(sha256: sha, longSide: 960, decoderVersion: "9", lensCorrection: false, mergeLaw: nil))
        #expect(raw != LinearDiskCache.key(sha256: sha, longSide: 960, decoderVersion: "9", lensCorrection: false, mergeLaw: 1))
    }

    @Test func aDevelopMatchesOnlyTheSameMerge() {
        let stock = Brackets.toyStock()
        let frame = Frame(id: 0, url: URL(fileURLWithPath: "/roll/DSC04101-merged.argentmerge"), info: ARWFrameInfo())
        var recipe = Recipe(frame: frame, byteCount: 1, stock: stock, stockDigest: stock.digest, roll: RollControls(), own: FrameControls())
        let file = URL(fileURLWithPath: "/nowhere/DSC04101-merged.jpg")
        let pins = DecodePins(version: DecodePins.currentVersion, decoderVersion: AppleRawDecoder.pinnedDecoderVersion, baselineExposure: 0,
                              shadowBias: 0, sharpness: 0, boost: 0, boostShadow: 0, gamutMapping: false, highlightRecovery: true,
                              extendedDynamicRange: 1, neutralChromaticity: .init(x: 0.33, y: 0.35), moireReduction: 1, contrast: 0,
                              detail: 0, anchorDecodedMidTone: 0.08, anchorVersion: "1", exposureGainStops: 1,
                              luminanceNoiseReduction: 0.4, colorNoiseReduction: 0.5, lensCorrection: false, scale: 1, draftMode: false)
        let merge = Recipe.MergeReceipt(document: String(repeating: "d", count: 64), law: 1, base: "DSC04102.ARW",
                                        members: [.init(fileName: "DSC04101.ARW", sha256: String(repeating: "1", count: 64), byteCount: 9)])
        recipe.develops = [.init(date: Date(), software: "Argent", output: OutputSettings(), file: file.path, width: 1, height: 1,
                                 render: recipe.render, decode: pins, readback: nil, stockDigest: stock.digest,
                                 renderVersion: RenderGraph.version(for: recipe.render.settings, lens: nil),
                                 merge: merge)]
        #expect(recipe.lastDevelopMatches(file: file, output: OutputSettings(), merge: merge))
        var otherLaw = merge
        otherLaw.law = 2
        #expect(!recipe.lastDevelopMatches(file: file, output: OutputSettings(), merge: otherLaw))
        #expect(!recipe.lastDevelopMatches(file: file, output: OutputSettings()), "a raw's develop is not a merged frame's")
        recipe.develops[0].merge = nil
        #expect(recipe.lastDevelopMatches(file: file, output: OutputSettings()))
        #expect(!recipe.lastDevelopMatches(file: file, output: OutputSettings(), merge: merge))
    }

    /// A merged frame is let in only with no other frame in flight, and none is let in beside it.
    @Test func aMergedFrameIsDevelopedAlone() {
        let gate = MemoryGate(ceiling: 1 << 40, maxInFlight: 3, floorQuiet: 0, floorWaitLimit: 0, footprint: { 0 })
        func soon() -> () -> Bool {
            let deadline = ContinuousClock.now + .milliseconds(150)
            return { ContinuousClock.now >= deadline }
        }
        #expect(gate.admit(decode: 1, frame: 0, stopped: soon()))
        #expect(!gate.admit(decode: 1, frame: 1, runsAlone: true, stopped: soon()), "waits for the frame in flight")
        gate.leave(frame: 0)
        #expect(gate.admit(decode: 1, frame: 1, runsAlone: true, stopped: soon()))
        #expect(!gate.admit(decode: 1, frame: 2, stopped: soon()), "none beside it")
        gate.leave(frame: 1)
        #expect(gate.admit(decode: 1, frame: 2, stopped: soon()))
        #expect(gate.admit(decode: 1, frame: 3, stopped: soon()), "and frames pair again after it")
    }

    /// A bracket merged in a settled roll: its members leave, the merged frame arrives at its own aim, and every other
    /// frame keeps its aim and the roll its revision; the record reopens to the same decision.
    @Test func aMergedFrameArrivesWithoutUnsettlingTheRoll() throws {
        let start = Date(timeIntervalSince1970: 1_792_000_000)
        let stock = Stock(id: "arrivals", displayName: "Arrivals", status: "synthetic", boxSpeed: 400, densityRange: 2.5,
                          exposurePerUnit: SIMD3(0.8, 0.8, 0.8), negative: LUT3D.identity(size: 2), print: LUT3D.identity(size: 2))
        let frames = (0..<6).map { index in
            Frame(id: index, url: URL(fileURLWithPath: "/arrivals/DSC0\(index).ARW"),
                  info: ARWFrameInfo(captureDate: start.addingTimeInterval(10 * Double(index)), exposureTime: 1 / 250, fNumber: 2.8, iso: 400))
        }
        func analysis(_ stops: Float) -> ExposureAnalysis { ExposureAnalysis(meanStops: stops, validWeight: 1, grayEstimate: [0, 0, 0]) }
        func identity(_ frame: Frame, size: Int) -> AutoDecisions.Identity {
            AutoDecisions.Identity(fileName: frame.url.lastPathComponent, byteCount: size, captureDate: frame.info.captureDate,
                                   sha256: String(repeating: "\(frame.id)", count: 64), stamp: nil)
        }
        let levels: [Float] = [-0.5, -1.5, 0.2, 1.4, 0.3, -0.1]
        var analyses: [URL: ExposureAnalysis] = [:], identities: [URL: AutoDecisions.Identity] = [:]
        for frame in frames {
            analyses[frame.url] = analysis(levels[frame.id])
            identities[frame.url] = identity(frame, size: 1000 + frame.id)
        }
        let input = SequenceAims.Input(frames: frames, analyses: analyses, descriptors: [:], stock: stock, controls: RollControls(),
                                       frameControls: [:])
        let settled = AutoDecisions.decide(AutoDecisions.Snapshot(input: input, stockDigest: stock.digest, identities: identities),
                                           method: .control)

        // Frames 1 to 3 merged into one, at frame 2's place.
        let merged = Frame(id: 1, url: URL(fileURLWithPath: "/arrivals/DSC01-merged.argentmerge"), info: frames[2].info)
        let survivors = [frames[0], frames[4], frames[5]]
        let after = [frames[0], merged, frames[4], frames[5]]
        let kept = try #require(AutoDecisions.restored(settled.record, frames: survivors, identities: identities, stockDigest: stock.digest,
                                                       controls: RollControls(), frameControls: [:], method: .control))
        let arrival = AutoDecisions.Arrival(identity: identity(merged, size: 900), analysis: analysis(0.4))
        let admitted = try #require(AutoDecisions.admitting([merged.url: arrival], into: kept, frames: after))
        #expect(admitted.revision == settled.revision)
        for frame in survivors { #expect(admitted.aims[frame.url] == settled.aims[frame.url]) }
        #expect(admitted.aims[merged.url] == AutoDecisions.ownAim(analysis(0.4)))
        #expect(admitted.record.frames.map(\.fileName) == after.map(\.url.lastPathComponent))

        var now = identities
        now[merged.url] = arrival.identity
        let reopened = try #require(AutoDecisions.restored(admitted.record, frames: after, identities: now, stockDigest: stock.digest,
                                                           controls: RollControls(), frameControls: [:], method: .control))
        #expect(reopened.aims == admitted.aims && reopened.revision == settled.revision)
        // A frame neither kept nor arriving is not admitted.
        #expect(AutoDecisions.admitting([:], into: kept, frames: after) == nil)
    }

    private func editMergePlan(editing: Frame, members: [Frame], oldDocument: MergeDocument, newBase: Int,
                               exposureStops: [Double], digests: SourceDigests) throws -> MergePlanner.Plan {
        let device = try #require(MTLCreateSystemDefaultDevice())
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: 4, height: 4, mipmapped: false)
        descriptor.usage = [.shaderRead]
        let texture = try #require(device.makeTexture(descriptor: descriptor))
        let preview = LinearFrame(image: PooledTexture(unpooled: texture), decoderVersion: "test", scale: 1)

        var newMembers = oldDocument.members
        for index in newMembers.indices { newMembers[index].exposureStops = exposureStops[index] }
        let newDocument = MergeDocument(id: oldDocument.id, law: oldDocument.law, registration: oldDocument.registration,
                                        base: newBase, members: newMembers)
        let mergeMembers = members.map { Frame.Merge.Member(url: $0.url, info: $0.info) }
        let newFrame = Frame(id: editing.id, url: editing.url, info: members[newBase].info,
                             merge: Frame.Merge(document: newDocument, members: mergeMembers))
        let verified = Dictionary(uniqueKeysWithValues: try members.map { ($0.url, try digests.digest(of: $0.url)) })
        let decodes = Dictionary(uniqueKeysWithValues: members.map { ($0.url, preview) })
        let exposures = Dictionary(uniqueKeysWithValues: zip(members, exposureStops).map { ($0.0.url, $0.1) })
        let session = MergePlanner.Session(members: members, verified: verified, decodes: decodes, exposures: exposures,
                                           fitBase: members[newBase].url, fits: [:], failures: [:],
                                           id: newDocument.id, editing: editing)
        return MergePlanner.Plan(document: newDocument, documentURL: editing.url, members: members, frame: newFrame,
                                 status: .linedUp, leftOut: [], preview: preview, moved: nil, movedRegions: 0,
                                 ceilingStops: 4, editing: editing, session: session)
    }

    /// Edit Merge imports missing raster mask seeds from the edited merge document's `.argentmasks` pack.
    @Test func editMergeImportsMissingMaskSeedsFromEditedDocumentPack() async throws {
        let roll = try MergeRollFixture()
        defer { roll.remove() }
        let rawURLs = [try roll.raw(1), try roll.raw(2), try roll.raw(3)]
        let (docURL, oldDoc) = try roll.document(rawURLs, base: 1)
        let digests = SourceDigests(settle: 0), stock = Brackets.toyStock()
        let scanned = await RollScanner.scan(roll.folder, digests: digests)
        let editing = try #require(scanned.frames.first)
        let memberFrames = try Brackets.frames(rawURLs)

        let seedLibrary = roll.root.appendingPathComponent("SeedLibrary", isDirectory: true)
        let freshLibrary = roll.root.appendingPathComponent("FreshLibrary", isDirectory: true)
        let seedStore = MaskRasterStore(library: seedLibrary)
        let raster = try MaskRaster(width: 64, height: 48, plane: [UInt8](repeating: 200, count: 64 * 48))
        let seedRef = try seedStore.store(raster)
        let maskFrame = try MaskFrame(orientation: 1, width: 48, height: 32, decoder: .raw9, lensCorrection: false)
        let mask = Mask(components: [MaskComponent(shape: .smart(SmartSelection(kind: .sky, raster: seedRef, frame: maskFrame)))],
                        adjustments: try ManualAdjustments(exposureEV: 0.4))
        let adjustments = try ManualAdjustments(masks: try MaskSet(masks: [mask]))
        let oldSHA = try digests.digest(of: docURL).sha256
        let aim = PrintAim(level: 0.1)
        let baseSettings = RollControls().settings(for: stock, aim: aim)
        let baseline = AutomaticBaseline(sourceSHA256: oldSHA, stockID: stock.id, stockDigest: stock.digest,
                                         controls: RollControls(), aim: aim, analysisVersion: ExposureAnalysis.currentVersion,
                                         baseRender: Recipe.Render(settings: baseSettings, grain: .off))
        let manual = ManualEdit(adjustments: adjustments, baseline: baseline)
        var recipe = try Recipe.make(frame: editing, byteCount: RecipeStore.byteCount(of: docURL), stock: stock,
                                     stockDigest: stock.digest, roll: RollControls(), own: FrameControls(),
                                     manual: manual, sourceSHA256: oldSHA)
        recipe.raw.sha256 = oldSHA
        try RecipeStore.write(recipe, for: editing, library: seedLibrary)
        try seedStore.writePack([seedRef], to: RecipeStore.masksBesideRaw(docURL))

        #expect(MaskRasterStore(library: freshLibrary).missing([seedRef]) == [seedRef])
        #expect(!FileManager.default.fileExists(atPath: RecipeStore.masksBesideRaw(rawURLs[0]).path))
        #expect(!FileManager.default.fileExists(atPath: RecipeStore.masksBesideRaw(rawURLs[1]).path))

        let plan = try editMergePlan(editing: editing, members: memberFrames, oldDocument: oldDoc, newBase: 0,
                                     exposureStops: [0, 2, 4], digests: digests)
        let written = try await MergeWriter.write(plan, library: freshLibrary, recipeWriter: RecipeWriter(digests: digests),
                                                  digests: digests)
        #expect(MaskRasterStore(library: freshLibrary).contains(seedRef.id))
        #expect(written.recipe?.manual?.adjustments.masks.rasters == [seedRef])
        #expect(try MaskRasterStore.packEntries(at: RecipeStore.masksBesideRaw(docURL))?.map(\.id) == [seedRef.id])
    }

    /// Edit Merge shifts a pinned Auto baseline's exposure when Base changes (e.g., 0 EV -> -2 EV), and leaves Original neutral.
    @Test func editMergeShiftsAutoBaselineExposureWhenBaseChangesAndKeepsOriginalNeutral() async throws {
        let stock = Brackets.toyStock()

        // Origin .auto: switching Base from 0 EV to -2 EV shifts old base to +2 EV relative to new base.
        do {
            let roll = try MergeRollFixture()
            defer { roll.remove() }
            let rawURLs = [try roll.raw(1), try roll.raw(2), try roll.raw(3)]
            let (docURL, oldDoc) = try roll.document(rawURLs, base: 1)
            let digests = SourceDigests(settle: 0), library = roll.root.appendingPathComponent("Library", isDirectory: true)
            let editing = try #require(await RollScanner.scan(roll.folder, digests: digests).frames.first)
            let memberFrames = try Brackets.frames(rawURLs)
            let oldSHA = try digests.digest(of: docURL).sha256

            let oldLevel: Float = 0.25
            let aim = PrintAim(level: oldLevel, cast: .zero, burn: 0.2, dodge: 0.1)
            var baseSettings = RollControls().settings(for: stock, aim: aim)
            baseSettings.autoPresence = AutoPresence(presence: NeutralAuto.polishPresence, referenceStops: oldLevel)
            let baseline = AutomaticBaseline(sourceSHA256: oldSHA, stockID: stock.id, stockDigest: stock.digest,
                                             controls: RollControls(), aim: aim, analysisVersion: ExposureAnalysis.currentVersion,
                                             baseRender: Recipe.Render(settings: baseSettings, grain: .off), origin: .auto)
            let manual = ManualEdit(adjustments: try ManualAdjustments(exposureEV: 0.5), baseline: baseline)
            var recipe = try Recipe.make(frame: editing, byteCount: RecipeStore.byteCount(of: docURL), stock: stock,
                                         stockDigest: stock.digest, roll: RollControls(), own: FrameControls(),
                                         manual: manual, sourceSHA256: oldSHA)
            recipe.raw.sha256 = oldSHA
            try RecipeStore.write(recipe, for: editing, library: library)

            let plan = try editMergePlan(editing: editing, members: memberFrames, oldDocument: oldDoc, newBase: 0,
                                         exposureStops: [0, 2, 4], digests: digests)
            let written = try await MergeWriter.write(plan, stock: stock, library: library,
                                                      recipeWriter: RecipeWriter(digests: digests), digests: digests)
            let saved = try #require(written.recipe)
            try saved.validate()
            let updated = try #require(saved.manual)
            let expectedLevel: Float = oldLevel - 2.0
            let expectedAim = PrintAim(level: expectedLevel, cast: .zero, burn: 0.2, dodge: 0.1)
            let expectedSettings = RollControls().settings(for: stock, aim: expectedAim)
            let expectedLab = [expectedSettings.labBalance.x, expectedSettings.labBalance.y, expectedSettings.labBalance.z]
            #expect(abs(updated.baseline.aim.level - expectedLevel) < 1e-6)
            #expect(abs((saved.render.manual?.referenceStops ?? .nan) - expectedLevel) < 1e-6)
            #expect(updated.baseline.baseRender.printExposure == 0)
            #expect(saved.render.printExposure == 0)
            #expect(updated.baseline.baseRender.labBalance == expectedLab)
            #expect(saved.render.labBalance == expectedLab)
            #expect(abs((updated.baseline.baseRender.tone?.referenceStops ?? .nan) - expectedLevel) < 1e-6)
            #expect(abs((saved.render.tone?.referenceStops ?? .nan) - expectedLevel) < 1e-6)
            #expect(abs((updated.baseline.baseRender.autoPresence?.referenceStops ?? .nan) - expectedLevel) < 1e-6)
            #expect(abs((saved.render.autoPresence?.referenceStops ?? .nan) - expectedLevel) < 1e-6)
            // Resolving via the saved baseRender matches resolving directly from the shifted aim through the stock's LUT.
            let resolved = try DevelopmentResolver.resolve(stock: stock, stockDigest: stock.digest, controls: RollControls(),
                                                           aim: expectedAim, manual: updated, grain: 0, grainSeed: 0)
            #expect(resolved.labBalance == expectedSettings.labBalance && resolved.printExposure == 0)
        }

        // Origin .original: stays at neutral PrintAim() with zero printExposure shift and validates cleanly.
        do {
            let roll = try MergeRollFixture()
            defer { roll.remove() }
            let rawURLs = [try roll.raw(1), try roll.raw(2), try roll.raw(3)]
            let (docURL, oldDoc) = try roll.document(rawURLs, base: 1)
            let digests = SourceDigests(settle: 0), library = roll.root.appendingPathComponent("Library", isDirectory: true)
            let editing = try #require(await RollScanner.scan(roll.folder, digests: digests).frames.first)
            let memberFrames = try Brackets.frames(rawURLs)
            let oldSHA = try digests.digest(of: docURL).sha256

            let baseSettings = RollControls().settings(for: stock, aim: PrintAim())
            let baseline = AutomaticBaseline.original(sourceSHA256: oldSHA, stockID: stock.id, stockDigest: stock.digest,
                                                      controls: RollControls(),
                                                      baseRender: Recipe.Render(settings: baseSettings, grain: .off))
            let manual = ManualEdit(adjustments: try ManualAdjustments(exposureEV: 0.5), baseline: baseline)
            var recipe = try Recipe.make(frame: editing, byteCount: RecipeStore.byteCount(of: docURL), stock: stock,
                                         stockDigest: stock.digest, roll: RollControls(), own: FrameControls(),
                                         manual: manual, sourceSHA256: oldSHA)
            recipe.raw.sha256 = oldSHA
            try RecipeStore.write(recipe, for: editing, library: library)

            let plan = try editMergePlan(editing: editing, members: memberFrames, oldDocument: oldDoc, newBase: 0,
                                         exposureStops: [0, 2, 4], digests: digests)
            let written = try await MergeWriter.write(plan, library: library, recipeWriter: RecipeWriter(digests: digests),
                                                      digests: digests)
            let saved = try #require(written.recipe)
            try saved.validate()
            let updated = try #require(saved.manual)
            #expect(updated.baseline.origin == .original && updated.baseline.isConsistent)
            #expect(updated.baseline.aim == PrintAim())
            #expect(saved.render.manual?.referenceStops == 0)
            #expect(updated.baseline.baseRender.printExposure == 0)
            #expect(saved.render.printExposure == 0)
        }
    }

    /// `MergeWriter.write` refuses creating a merge whose name collides with an existing RAW or its sidecars.
    @Test func mergeWriterRefusesSameStemRawAndLeavesItsSidecarsUntouched() async throws {
        let roll = try MergeRollFixture()
        defer { roll.remove() }
        let rawURLs = [try roll.raw(1), try roll.raw(2)]
        let memberFrames = try Brackets.frames(rawURLs)
        let digests = SourceDigests(settle: 0), stock = Brackets.toyStock()
        let library = roll.root.appendingPathComponent("Library", isDirectory: true)

        let existingRaw = roll.folder.appendingPathComponent("DSC04101-merged.ARW")
        try Data(contentsOf: rawURLs[0]).write(to: existingRaw)
        let rawFrame = Frame(id: 0, url: existingRaw, info: memberFrames[0].info)
        let rawRecipe = Recipe(frame: rawFrame, byteCount: RecipeStore.byteCount(of: existingRaw), stock: stock,
                               stockDigest: stock.digest, roll: RollControls(), own: FrameControls())
        try rawRecipe.encoded().write(to: RecipeStore.besideRaw(existingRaw))
        try Data("raw-masks".utf8).write(to: RecipeStore.masksBesideRaw(existingRaw))
        try Data("raw-patches".utf8).write(to: RecipeStore.patchesBesideRaw(existingRaw))

        let device = try #require(MTLCreateSystemDefaultDevice())
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: 4, height: 4, mipmapped: false)
        desc.usage = [.shaderRead]
        let preview = LinearFrame(image: PooledTexture(unpooled: try #require(device.makeTexture(descriptor: desc))),
                                  decoderVersion: "test", scale: 1)
        let verified = Dictionary(uniqueKeysWithValues: try memberFrames.map { ($0.url, try digests.digest(of: $0.url)) })
        let members = memberFrames.enumerated().map { idx, frame in
            MergeDocument.Member(fileName: frame.url.lastPathComponent, byteCount: Int64(verified[frame.url]!.source.size),
                                 captureDate: frame.info.captureDate, sha256: verified[frame.url]!.sha256,
                                 exposureStops: idx == 0 ? 0 : 2)
        }
        let doc = MergeDocument(law: BracketMerge.lawVersion, registration: BracketRegistration.version, base: 0, members: members)
        let docURL = MergeDocument.url(firstMember: rawURLs[0])
        let merged = Frame(id: 0, url: docURL, info: memberFrames[0].info,
                           merge: Frame.Merge(document: doc, members: memberFrames.map { .init(url: $0.url, info: $0.info) }))
        let session = MergePlanner.Session(members: memberFrames, verified: verified,
                                           decodes: Dictionary(uniqueKeysWithValues: memberFrames.map { ($0.url, preview) }),
                                           exposures: [rawURLs[0]: 0, rawURLs[1]: 2], fitBase: rawURLs[0], fits: [:], failures: [:],
                                           id: doc.id, editing: nil)
        let plan = MergePlanner.Plan(document: doc, documentURL: docURL, members: memberFrames, frame: merged, status: .linedUp,
                                     leftOut: [], preview: preview, moved: nil, movedRegions: 0, ceilingStops: 4, editing: nil,
                                     session: session)

        await #expect(throws: MergeWriter.Failure.exists("DSC04101-merged.ARW")) {
            _ = try await MergeWriter.write(plan, library: library, recipeWriter: RecipeWriter(digests: digests), digests: digests)
        }
        #expect(!FileManager.default.fileExists(atPath: docURL.path))
        #expect(try Data(contentsOf: RecipeStore.besideRaw(existingRaw)) == rawRecipe.encoded())
        #expect(try String(contentsOf: RecipeStore.masksBesideRaw(existingRaw), encoding: .utf8) == "raw-masks")
        #expect(try String(contentsOf: RecipeStore.patchesBesideRaw(existingRaw), encoding: .utf8) == "raw-patches")
    }

    /// Edit Merge keeps saved removals (both mixed and removal-only on Auto) when the Base stays the same, importing
    /// missing patches from the edited document's pack; and when Base changes on a removal-only Auto merge, strips
    /// stale removals cleanly without failing `RecipeWriter.commit`.
    @Test func editMergePreservesRemovalsOnSameBaseAndReplacesCleanlyOnBaseChange() async throws {
        let stock = Brackets.toyStock()
        func makePatch() throws -> RemovalPatch {
            try RemovalPatch(box: RemovalPatch.Box(x: 0, y: 0, width: 64, height: 64), width: 64, height: 64,
                             rgb: [Float16](repeating: 0.25, count: 64 * 64 * 3),
                             objectAlpha: [UInt8](repeating: 255, count: 64 * 64),
                             effectsAlpha: [UInt8](repeating: 255, count: 64 * 64))
        }

        // 1. Same base, removal-only Auto recipe committed via RecipeWriter (editRevision = 1): removals & pack survive into a fresh library.
        do {
            let roll = try MergeRollFixture()
            defer { roll.remove() }
            let rawURLs = [try roll.raw(1), try roll.raw(2), try roll.raw(3)]
            let (docURL, oldDoc) = try roll.document(rawURLs, base: 1)
            let digests = SourceDigests(settle: 0)
            let seedLibrary = roll.root.appendingPathComponent("SeedLibrary", isDirectory: true)
            let freshLibrary = roll.root.appendingPathComponent("FreshLibrary", isDirectory: true)
            let editing = try #require(await RollScanner.scan(roll.folder, digests: digests).frames.first)
            let memberFrames = try Brackets.frames(rawURLs)
            let oldSHA = try digests.digest(of: docURL).sha256

            let patchStore = PatchStore(library: seedLibrary)
            let patchRef = try patchStore.store(try makePatch())
            let removal = Removal(patch: patchRef)
            let adjustments = try ManualAdjustments.identity.settingRemovals([removal])
            let aim = PrintAim(level: 0.1)
            let baseSettings = RollControls().settings(for: stock, aim: aim)
            let baseline = AutomaticBaseline(sourceSHA256: oldSHA, stockID: stock.id, stockDigest: stock.digest,
                                             controls: RollControls(), aim: aim, analysisVersion: ExposureAnalysis.currentVersion,
                                             baseRender: Recipe.Render(settings: baseSettings, grain: .off), origin: .auto)
            let manual = ManualEdit(adjustments: adjustments, baseline: baseline)
            var recipe = try Recipe.make(frame: editing, byteCount: RecipeStore.byteCount(of: docURL), stock: stock,
                                         stockDigest: stock.digest, roll: RollControls(), own: FrameControls(),
                                         manual: manual, sourceSHA256: oldSHA)
            recipe.raw.sha256 = oldSHA
            let writer = RecipeWriter(digests: digests)
            _ = try await writer.commit(recipe: recipe, for: editing, library: seedLibrary)

            // Same base (1), unticking member 2.
            var plan = try editMergePlan(editing: editing, members: memberFrames, oldDocument: oldDoc, newBase: 1,
                                         exposureStops: [-2, 0, 2], digests: digests)
            plan.document.members[2].isIncluded = false
            let written = try await MergeWriter.write(plan, stock: stock, library: freshLibrary, recipeWriter: writer, digests: digests)
            let saved = try #require(written.recipe)
            try saved.validate()
            #expect(saved.manual?.adjustments.removals == [removal])
            #expect(PatchStore(library: freshLibrary).contains(patchRef.id))
            #expect(try PatchStore.packEntries(at: RecipeStore.patchesBesideRaw(docURL))?.map(\.id) == [patchRef.id])
        }

        // 2. Same base, mixed exposure + removal adjustments: both survive Edit Merge.
        do {
            let roll = try MergeRollFixture()
            defer { roll.remove() }
            let rawURLs = [try roll.raw(1), try roll.raw(2), try roll.raw(3)]
            let (docURL, oldDoc) = try roll.document(rawURLs, base: 1)
            let digests = SourceDigests(settle: 0), library = roll.root.appendingPathComponent("Library", isDirectory: true)
            let editing = try #require(await RollScanner.scan(roll.folder, digests: digests).frames.first)
            let memberFrames = try Brackets.frames(rawURLs)
            let oldSHA = try digests.digest(of: docURL).sha256

            let patchRef = try PatchStore(library: library).store(try makePatch())
            let removal = Removal(patch: patchRef)
            let adjustments = try ManualAdjustments(exposureEV: 0.6).settingRemovals([removal])
            let aim = PrintAim(level: 0.1)
            let baseSettings = RollControls().settings(for: stock, aim: aim)
            let baseline = AutomaticBaseline(sourceSHA256: oldSHA, stockID: stock.id, stockDigest: stock.digest,
                                             controls: RollControls(), aim: aim, analysisVersion: ExposureAnalysis.currentVersion,
                                             baseRender: Recipe.Render(settings: baseSettings, grain: .off), origin: .auto)
            var recipe = try Recipe.make(frame: editing, byteCount: RecipeStore.byteCount(of: docURL), stock: stock,
                                         stockDigest: stock.digest, roll: RollControls(), own: FrameControls(),
                                         manual: ManualEdit(adjustments: adjustments, baseline: baseline), sourceSHA256: oldSHA)
            recipe.raw.sha256 = oldSHA
            let writer = RecipeWriter(digests: digests)
            _ = try await writer.commit(recipe: recipe, for: editing, library: library)

            var plan = try editMergePlan(editing: editing, members: memberFrames, oldDocument: oldDoc, newBase: 1,
                                         exposureStops: [-2, 0, 2], digests: digests)
            plan.document.members[0].isIncluded = false
            let written = try await MergeWriter.write(plan, stock: stock, library: library, recipeWriter: writer, digests: digests)
            let saved = try #require(written.recipe)
            try saved.validate()
            #expect(saved.manual?.adjustments.exposureEV == 0.6)
            #expect(saved.manual?.adjustments.removals == [removal])
        }

        // 3. Different base, removal-only Auto recipe committed via RecipeWriter (editRevision = 1): stale removals are stripped and commit succeeds.
        do {
            let roll = try MergeRollFixture()
            defer { roll.remove() }
            let rawURLs = [try roll.raw(1), try roll.raw(2), try roll.raw(3)]
            let (docURL, oldDoc) = try roll.document(rawURLs, base: 1)
            let digests = SourceDigests(settle: 0), library = roll.root.appendingPathComponent("Library", isDirectory: true)
            let editing = try #require(await RollScanner.scan(roll.folder, digests: digests).frames.first)
            let memberFrames = try Brackets.frames(rawURLs)
            let oldSHA = try digests.digest(of: docURL).sha256

            let patchRef = try PatchStore(library: library).store(try makePatch())
            let adjustments = try ManualAdjustments.identity.settingRemovals([Removal(patch: patchRef)])
            let aim = PrintAim(level: 0.1)
            let baseSettings = RollControls().settings(for: stock, aim: aim)
            let baseline = AutomaticBaseline(sourceSHA256: oldSHA, stockID: stock.id, stockDigest: stock.digest,
                                             controls: RollControls(), aim: aim, analysisVersion: ExposureAnalysis.currentVersion,
                                             baseRender: Recipe.Render(settings: baseSettings, grain: .off), origin: .auto)
            var recipe = try Recipe.make(frame: editing, byteCount: RecipeStore.byteCount(of: docURL), stock: stock,
                                         stockDigest: stock.digest, roll: RollControls(), own: FrameControls(),
                                         manual: ManualEdit(adjustments: adjustments, baseline: baseline), sourceSHA256: oldSHA)
            recipe.raw.sha256 = oldSHA
            let writer = RecipeWriter(digests: digests)
            _ = try await writer.commit(recipe: recipe, for: editing, library: library)

            let plan = try editMergePlan(editing: editing, members: memberFrames, oldDocument: oldDoc, newBase: 0,
                                         exposureStops: [0, 2, 4], digests: digests)
            let written = try await MergeWriter.write(plan, stock: stock, library: library, recipeWriter: writer, digests: digests)
            let saved = try #require(written.recipe)
            try saved.validate()
            #expect(saved.manual == nil && saved.render.manual == nil)
        }
    }

    /// Edit Merge keeps RecipeWriter's sourceChanged guard when the sidecar belongs to an earlier replaced merge document,
    /// and advances `editRevision` monotonically above the prior verified revision across new and revisited configurations.
    @Test func editMergeProtectsMismatchedHeldEditsAndKeepsRevisionMonotonic() async throws {
        let stock = Brackets.toyStock()

        // 1. Mismatched sidecar from an earlier merge document A is never overwritten when editing replaced merge B.
        do {
            let roll = try MergeRollFixture()
            defer { roll.remove() }
            let rawURLs = [try roll.raw(1), try roll.raw(2), try roll.raw(3)]
            let (docURL, docA) = try roll.document(rawURLs, base: 1)
            let digests = SourceDigests(settle: 0), library = roll.root.appendingPathComponent("Library", isDirectory: true)
            let writer = RecipeWriter(digests: digests)
            let frameA = try #require(await RollScanner.scan(roll.folder, digests: digests).frames.first)
            let shaA = try digests.digest(of: docURL).sha256

            let aim = PrintAim(level: 0.1)
            let baseline = AutomaticBaseline(sourceSHA256: shaA, stockID: stock.id, stockDigest: stock.digest,
                                             controls: RollControls(), aim: aim, analysisVersion: ExposureAnalysis.currentVersion,
                                             baseRender: Recipe.Render(settings: RollControls().settings(for: stock, aim: aim), grain: .off),
                                             origin: .auto)
            var recipeA = try Recipe.make(frame: frameA, byteCount: RecipeStore.byteCount(of: docURL), stock: stock,
                                          stockDigest: stock.digest, roll: RollControls(), own: FrameControls(),
                                          manual: ManualEdit(adjustments: try ManualAdjustments(exposureEV: 0.75), baseline: baseline),
                                          sourceSHA256: shaA)
            recipeA.raw.sha256 = shaA
            _ = try await writer.commit(recipe: recipeA, for: frameA, library: library)
            let sidecarBefore = try Data(contentsOf: RecipeStore.besideRaw(docURL))

            // Replace merge document on disk with a different valid document B while leaving A's sidecar in place.
            var docB = docA
            docB.members[2].isIncluded = false
            try docB.write(to: docURL)
            let docBBytes = try Data(contentsOf: docURL)
            let frameB = try #require(await RollScanner.scan(roll.folder, digests: digests).frames.first)
            let memberFrames = try Brackets.frames(rawURLs)

            var plan = try editMergePlan(editing: frameB, members: memberFrames, oldDocument: docB, newBase: 1,
                                         exposureStops: [-2, 0, 2], digests: digests)
            plan.document.members[0].isIncluded = false
            plan.document.members[2].isIncluded = true
            do {
                _ = try await MergeWriter.write(plan, stock: stock, library: library, recipeWriter: writer, digests: digests)
                Issue.record("expected Edit Merge to refuse overwriting a mismatched sidecar with earlier adjustments")
            } catch MergeWriter.Failure.recipe {
                // Expected: sourceChanged guard preserved A's sidecar and rolled B's document back.
            }
            #expect(try Data(contentsOf: docURL) == docBBytes)
            #expect(try Data(contentsOf: RecipeStore.besideRaw(docURL)) == sidecarBefore)
        }

        // 2. Edit Merge advances editRevision above the prior verified revision, both on a new digest and when revisiting an earlier digest.
        do {
            let roll = try MergeRollFixture()
            defer { roll.remove() }
            let rawURLs = [try roll.raw(1), try roll.raw(2), try roll.raw(3)]
            let (docURL, docA) = try roll.document(rawURLs, base: 1)
            let digests = SourceDigests(settle: 0), library = roll.root.appendingPathComponent("Library", isDirectory: true)
            let writer = RecipeWriter(digests: digests)
            let frameA = try #require(await RollScanner.scan(roll.folder, digests: digests).frames.first)
            let memberFrames = try Brackets.frames(rawURLs)
            let shaA = try digests.digest(of: docURL).sha256

            let aim = PrintAim(level: 0.1)
            let baseline = AutomaticBaseline(sourceSHA256: shaA, stockID: stock.id, stockDigest: stock.digest,
                                             controls: RollControls(), aim: aim, analysisVersion: ExposureAnalysis.currentVersion,
                                             baseRender: Recipe.Render(settings: RollControls().settings(for: stock, aim: aim), grain: .off),
                                             origin: .auto)
            var recipe = try Recipe.make(frame: frameA, byteCount: RecipeStore.byteCount(of: docURL), stock: stock,
                                         stockDigest: stock.digest, roll: RollControls(), own: FrameControls(),
                                         manual: ManualEdit(adjustments: try ManualAdjustments(exposureEV: 0.5), baseline: baseline),
                                         sourceSHA256: shaA)
            recipe.raw.sha256 = shaA
            recipe.editRevision = 5
            _ = try await writer.commit(recipe: recipe, for: frameA, library: library)

            // Edit to configuration B (untick member 2): revision must advance to 6, not restart at 1.
            var planB = try editMergePlan(editing: frameA, members: memberFrames, oldDocument: docA, newBase: 1,
                                          exposureStops: [-2, 0, 2], digests: digests)
            planB.document.members[2].isIncluded = false
            let writtenB = try await MergeWriter.write(planB, stock: stock, library: library, recipeWriter: writer, digests: digests)
            #expect(writtenB.recipe?.editRevision == 6)

            // Revisit configuration A (re-tick member 2): revision must advance to 7 above both B (6) and A's earlier record (5).
            let frameB = try #require(await RollScanner.scan(roll.folder, digests: digests).frames.first)
            let planBackToA = try editMergePlan(editing: frameB, members: memberFrames, oldDocument: planB.document, newBase: 1,
                                                exposureStops: [-2, 0, 2], digests: digests)
            let writtenBack = try await MergeWriter.write(planBackToA, stock: stock, library: library, recipeWriter: writer, digests: digests)
            #expect(writtenBack.recipe?.editRevision == 7)
        }
    }

    /// Moving a higher-revision merge into a destination roll with a different saved look and editing its membership
    /// carries the arrival identity to the new document digest so reopening the destination keeps its own saved look.
    @Test func editMergeOfMovedFramePreservesArrivalIdentityAndDestinationRollLook() async throws {
        let sourceRoll = try MergeRollFixture()
        defer { sourceRoll.remove() }
        let destRoot = FileManager.default.temporaryDirectory.appendingPathComponent("argent-moved-merge-dest-\(UUID().uuidString)")
        let destRoll = destRoot.appendingPathComponent("Destination", isDirectory: true)
        let library = destRoot.appendingPathComponent("Library", isDirectory: true)
        try FileManager.default.createDirectory(at: destRoll, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: destRoot) }

        let digests = SourceDigests(settle: 0)
        let writer = RecipeWriter(digests: digests)
        let portra = Stock(id: "portra", displayName: "Portra", status: "synthetic", boxSpeed: 400, densityRange: 2.5,
                           exposurePerUnit: SIMD3(0.8, 0.85, 0.8), negative: LUT3D.identity(size: 5), print: LUT3D.identity(size: 5))
        let gold = Stock(id: "gold", displayName: "Gold", status: "synthetic", boxSpeed: 200, densityRange: 2.5,
                         exposurePerUnit: SIMD3(0.8, 0.85, 0.8), negative: LUT3D.identity(size: 5), print: LUT3D.identity(size: 5))

        // Destination roll already has a local frame with Portra saved at revision 1.
        let destRaw = destRoll.appendingPathComponent("DSC09001.ARW")
        try Data(contentsOf: try sourceRoll.raw(9)).write(to: destRaw)
        let destFrame = try #require(await RollScanner.scan(destRoll, digests: digests).frames.first)
        let destSHA = try digests.digest(of: destRaw).sha256
        var destRecipe = Recipe(frame: destFrame, byteCount: RecipeStore.byteCount(of: destRaw), stock: portra,
                                stockDigest: portra.digest, roll: RollControls(), own: FrameControls())
        destRecipe.raw.sha256 = destSHA
        destRecipe.editRevision = 1
        _ = try await writer.commit(recipe: destRecipe, for: destFrame, library: library)

        // Source roll has a merged frame using Gold with a higher editRevision (5).
        let rawURLs = [try sourceRoll.raw(1), try sourceRoll.raw(2), try sourceRoll.raw(3)]
        let (sourceDocURL, _) = try sourceRoll.document(rawURLs, base: 1)
        let sourceMerged = try #require(await RollScanner.scan(sourceRoll.folder, digests: digests).frames.first)
        let sourceSHA = try digests.digest(of: sourceDocURL).sha256
        let aim = PrintAim(level: 0.1)
        let baseline = AutomaticBaseline(sourceSHA256: sourceSHA, stockID: gold.id, stockDigest: gold.digest,
                                         controls: RollControls(), aim: aim, analysisVersion: ExposureAnalysis.currentVersion,
                                         baseRender: Recipe.Render(settings: RollControls().settings(for: gold, aim: aim), grain: .off),
                                         origin: .auto)
        var sourceRecipe = try Recipe.make(frame: sourceMerged, byteCount: RecipeStore.byteCount(of: sourceDocURL), stock: gold,
                                           stockDigest: gold.digest, roll: RollControls(), own: FrameControls(),
                                           manual: ManualEdit(adjustments: try ManualAdjustments(exposureEV: 0.5), baseline: baseline),
                                           sourceSHA256: sourceSHA)
        sourceRecipe.raw.sha256 = sourceSHA
        sourceRecipe.editRevision = 5
        _ = try await writer.commit(recipe: sourceRecipe, for: sourceMerged, library: library)

        // Move the merged frame into the destination roll.
        let moveOutcomes = FrameFiles.move([sourceDocURL], into: destRoll)
        #expect(moveOutcomes.first?.isMoved == true)

        // Open destination, edit the moved merge's membership (unticking member 2).
        let beforeEdit = await RollScanner.scan(destRoll, digests: digests)
        let movedMerged = try #require(beforeEdit.frames.first { $0.isMerged })
        let movedDoc = try #require(movedMerged.merge?.document)
        let movedMembers = try Brackets.frames(movedMerged.rawURLs)
        var editPlan = try editMergePlan(editing: movedMerged, members: movedMembers, oldDocument: movedDoc, newBase: 1,
                                         exposureStops: [-2, 0, 2], digests: digests)
        editPlan.document.members[2].isIncluded = false
        let written = try await MergeWriter.write(editPlan, stock: gold, library: library, recipeWriter: writer, digests: digests)
        let savedRecipe = try #require(written.recipe)
        #expect(savedRecipe.editRevision == 6)

        // Reopen destination: the edited moved merge is still recognized as incoming, so destination keeps Portra (not Gold).
        let reopened = await RollScanner.scan(destRoll, digests: digests)
        let reopenedMerged = try #require(reopened.frames.first { $0.isMerged })
        #expect(FrameFiles.isIncoming(savedRecipe, for: reopenedMerged))
        let checked = RecipeStore.checked(for: reopened.frames, library: library, digests: digests, check: .readingWhole)
        let restored = RestoredRoll(frames: reopened.frames, checked: checked)
        #expect(restored.stockID == portra.id)
    }
}

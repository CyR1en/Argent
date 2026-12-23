import ArgentCore
import Foundation
import Synchronization
import Testing
@testable import ArgentRoll

@Suite(.rawDecodes, .serialized) struct MaskInputPreviewTests {
    private static let samples = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent("samples")
    private static var hasSamples: Bool {
        FileManager.default.fileExists(atPath: samples.appendingPathComponent("ILCE-7M4_DSC06673_FullFrame-Raw-Uncompressed.ARW").path)
    }

    @Test(.enabled(if: MaskInputPreviewTests.hasSamples))
    func thePictureComesFromTheFrameViewsDecodeOrADecodeOfItsOwn() async throws {
        let directory = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: directory) }
        try writeToyStock(id: "kodak-portra-400", in: directory)
        let stocks = StockLibrary.load(from: directory).stocks
        let frame = try #require(await RollScanner.scan(Self.samples).frames.first { $0.name.contains("DSC06673") })
        let clock = ContinuousClock()

        let films = try FilmPreviews(stocks: stocks, decoderChoices: DecoderChoices(route: .raw9))
        _ = try #require(await films.frameFilm(frame, stock: 0, settings: DevelopSettings(), pixels: 1504))
        let held = try #require(films.frameDecode(of: frame, lens: .default, pixels: 1504))
        let heldBefore = films.heldBytes
        var start = clock.now
        let own = try #require(await films.maskInputPicture(frame, lens: .default))
        let ownTime = clock.now - start
        #expect((own.width, own.height) == (2560, 1707))
        #expect(max(own.source.decodeWidth, own.source.decodeHeight) >= 2560 && own.source.decoderVersion == "9")
        #expect(films.frameDecode(of: frame, lens: .default, pixels: 1504)?.texture === held.texture)
        #expect(films.heldBytes == heldBefore + own.byteCount)
        start = clock.now
        let kept = try #require(await films.maskInputPicture(frame, lens: .default))
        let keptTime = clock.now - start
        #expect(kept.digest == own.digest)
        films.trimForDevelop()
        #expect(films.heldBytes == 0)

        let large = try FilmPreviews(stocks: stocks, decoderChoices: DecoderChoices(route: .raw9))
        _ = try #require(await large.frameFilm(frame, stock: 0, settings: DevelopSettings(), pixels: 4912))
        start = clock.now
        let fromView = try #require(await large.maskInputPicture(frame, lens: .default))
        let viewTime = clock.now - start
        #expect((fromView.width, fromView.height) == (2560, 1707))
        #expect((fromView.source.decodeWidth, fromView.source.decodeHeight) == (4912, 3275))
        #expect(fromView.modelContents[756]?.count == 756 * 504 * 3 && fromView.modelContents[768]?.count == 768 * 512 * 3)
        let differences = own.withPixels { a, _ in fromView.withPixels { b, _ in zip(a, b).map { abs(Int($0) - Int($1)) } } }
        let mean = Double(differences.reduce(0, +)) / Double(differences.count)
        print(String(format: "MEASURE mask input picture: own decode (%d × %d) %.0f ms, kept %.2f ms; from the frame view's 4912 decode %.0f ms; "
                     + "the two pictures differ by %.2f codes on average",
                     own.source.decodeWidth, own.source.decodeHeight, ownTime.seconds * 1000, keptTime.seconds * 1000,
                     viewTime.seconds * 1000, mean))
        #expect(mean < 3)
        large.removeAll()
        #expect(large.heldBytes == 0)
    }

    @Test(.enabled(if: MaskInputPreviewTests.hasSamples))
    func askersAtOnceShareOneDecodeAndTheFrameSteppedFromIsKept() async throws {
        let frames = await RollScanner.scan(Self.samples).frames
        let first = try #require(frames.first { $0.name.contains("DSC06673") })
        let second = try #require(frames.first { $0.name.contains("DSC06674") })
        let films = try FilmPreviews(stocks: [], decoderChoices: DecoderChoices(route: .apple))
        let decodes = Mutex(0)
        films.observeWork = { event in
            if event.hasPrefix("mask-input-decode"), event.hasSuffix("+") { decodes.withLock { $0 += 1 } }
        }
        async let one = films.maskInputPicture(first, lens: .default)
        async let two = films.maskInputPicture(first, lens: .default)
        async let left = films.maskInputPicture(first, lens: .default)
        let asked = await (one, two, left)
        let picture = try #require(asked.0)
        #expect(asked.1?.image === picture.image && asked.2?.image === picture.image)
        #expect(decodes.withLock { $0 } == 1)

        _ = try #require(await films.maskInputPicture(second, lens: .default))
        #expect(await films.maskInputPicture(first, lens: .default)?.image === picture.image)
        #expect(decodes.withLock { $0 } == 2)

        films.trimForDevelop()
        #expect(films.heldBytes == 0)
        let leaving = Task { await films.maskInputPicture(first, lens: .default) }
        async let staying = films.maskInputPicture(first, lens: .default)
        leaving.cancel()
        #expect(await leaving.value == nil)
        #expect(await staying?.digest == picture.digest)
    }

    @Test(.enabled(if: MaskInputPreviewTests.hasSamples))
    func aPictureMadeAheadAnswersOnlyTheAskThatWouldHaveMadeIt() async throws {
        let directory = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: directory) }
        try writeToyStock(id: "kodak-portra-400", in: directory)
        let stocks = StockLibrary.load(from: directory).stocks
        let frame = try #require(await RollScanner.scan(Self.samples).frames.first { $0.name.contains("DSC06673") })
        func films() throws -> FilmPreviews { try FilmPreviews(stocks: stocks, decoderChoices: DecoderChoices(route: .raw9)) }
        func masks(_ films: FilmPreviews) -> BundledSmartMasks {
            BundledSmartMasks(films: films, models: MaskModels(directory: nil, ledgerFile: directory.appendingPathComponent("ledger.json")), app: "tests")
        }
        func asked(_ masks: BundledSmartMasks) async throws -> MaskInputPicture {
            let handle = try #require(await masks.picture(of: frame, lens: .default, stopped: { false }))
            let picture = try #require(handle.content as? BundledSmartMasks.Picture)
            #expect(picture.metadata.iso != nil && picture.metadata == BundledSmartMasks.metadata(of: picture.frame))
            return picture.input
        }

        let cold = try films()
        _ = try #require(await cold.frameFilm(frame, stock: 0, settings: DevelopSettings(), pixels: 1504))
        _ = try #require(await cold.frameFilm(frame, stock: 0, settings: DevelopSettings(), pixels: 4912))
        let control = try #require(await cold.maskInputPicture(frame, lens: .default))
        cold.removeAll()

        let warmed = try films(), engine = masks(warmed)
        _ = try #require(await warmed.frameFilm(frame, stock: 0, settings: DevelopSettings(), pixels: 1504))
        await engine.readyPicture(of: frame, lens: .default, stopped: { false })
        let ahead = try #require(await warmed.maskInputPicture(frame, lens: .default, ahead: true))
        #expect(ahead.digest != control.digest, "the decodes differ, or the test proves nothing")
        _ = try #require(await warmed.frameFilm(frame, stock: 0, settings: DevelopSettings(), pixels: 4912))
        let picture = try await asked(engine)
        #expect(picture.digest == control.digest && picture.source == control.source)
        #expect(try await asked(engine).image === picture.image)
        #expect(await warmed.maskInputPicture(frame, lens: .default)?.image === picture.image)

        // Once asked for it stays the frame's, and what is made ahead afterwards does not take its place.
        warmed.removeAll()
        engine.releasePictures()
        _ = try #require(await warmed.frameFilm(frame, stock: 0, settings: DevelopSettings(), pixels: 1504))
        await engine.readyPicture(of: frame, lens: .default, stopped: { false })
        let ready = try #require(await warmed.maskInputPicture(frame, lens: .default, ahead: true))
        #expect(try await asked(engine).image === ready.image, "the frame view's decode is the same, so nothing is made again")
        _ = try #require(await warmed.frameFilm(frame, stock: 0, settings: DevelopSettings(), pixels: 4912))
        await engine.readyPicture(of: frame, lens: .default, stopped: { false })
        #expect(try await asked(engine).image === ready.image)
        #expect(await warmed.maskInputPicture(frame, lens: .default)?.image === ready.image)
        warmed.removeAll()
        #expect(warmed.heldBytes == 0)
    }
}

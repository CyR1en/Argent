import CoreGraphics
import Foundation
import Metal
import Testing
@testable import ArgentCore
@testable import ArgentRoll

@Suite(.serialized, .rawDecodes) struct RemovalSeamTests {
    private static let samples = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent("samples")
    private static let large = samples.appendingPathComponent("ILCE-7M4_DSC06674_FullFrame-LossLess-Compressed-Large.ARW")
    private static let small = samples.appendingPathComponent("ILCE-7M4_DSC06676_FullFrame-LossLess-Compressed-Small.ARW")
    private static var hasSamples: Bool {
        FileManager.default.fileExists(atPath: large.path) && FileManager.default.fileExists(atPath: small.path)
    }

    private func scene(_ sample: URL = RemovalSeamTests.large) throws -> (URL, Frame, [Stock]) {
        let folder = try temporaryFolder()
        let raw = folder.appendingPathComponent("frame.ARW")
        try FileManager.default.copyItem(at: sample, to: raw)
        try writeToyStock(id: "toy", in: folder)
        return (folder, Frame(id: 0, url: raw, info: try ARWFrameInfo.read(from: raw)), StockLibrary.load(from: folder).stocks)
    }

    private func patch(x: Int, y: Int, width: Int, height: Int, light: Float16 = 6) throws -> RemovalPatch {
        let (wide, high) = (64, 48)
        var rgb = [Float16](repeating: 0, count: wide * high * 3)
        for i in rgb.indices { rgb[i] = light * Float16(1 + Float(i % 7) / 16) }
        func disc(_ inner: Double, _ outer: Double) -> [UInt8] {
            (0..<(wide * high)).map { i in
                let d = hypot((Double(i % wide) + 0.5) / Double(wide) - 0.5, (Double(i / wide) + 0.5) / Double(high) - 0.5)
                return UInt8((255 * min(1, max(0, (outer - d) / (outer - inner)))).rounded())
            }
        }
        return try RemovalPatch(box: RemovalPatch.Box(x: x, y: y, width: width, height: height), width: wide, height: high, rgb: rgb,
                                objectAlpha: disc(0.15, 0.25), effectsAlpha: disc(0.25, 0.42))
    }

    private func develop(_ removals: [Removal], lens arguments: String = "default", exposure: Float = 0) throws -> DevelopSettings {
        let adjustments = try ManualAdjustments(exposureEV: exposure).settingLens(LensSettings(arguments: arguments)).settingRemovals(removals)
        return DevelopSettings(manual: try ManualRenderSettings(adjustments: adjustments, referenceStops: 0))
    }

    private func bytes(_ image: CGImage) throws -> Data { try #require(image.dataProvider?.data as Data?) }

    private func cut(_ frame: LinearFrame, _ box: RemovalPatch.Box) -> [Float16] {
        let pixels = ExposureAnalyzer.pixels(of: frame.texture)
        var out = [Float16]()
        out.reserveCapacity(box.width * box.height * 3)
        for y in box.y..<(box.y + box.height) {
            let row = (frame.height - 1 - y) * frame.width
            for x in box.x..<(box.x + box.width) { out += pixels[(row + x) * 4..<(row + x) * 4 + 3] }
        }
        return out
    }

    /// To the bit, which `==` is not for floats, and of a box that something was drawn into.
    private func isSame(_ made: [Float16], as wanted: [Float16], over box: RemovalPatch.Box) -> Bool {
        made.count == box.width * box.height * 3 && wanted.count == made.count && wanted.contains { $0 != wanted[0] }
            && zip(made, wanted).allSatisfy { $0.bitPattern == $1.bitPattern }
    }

    @Test(.enabled(if: RemovalSeamTests.hasSamples))
    func aRemovalThatIsOnNamesTheDecodeAndOneThatIsOffDoesNot() throws {
        let (folder, frame, stocks) = try scene()
        defer { try? FileManager.default.removeItem(at: folder) }
        let first = try patch(x: 2600, y: 1500, width: 1600, height: 1200), second = try patch(x: 900, y: 700, width: 800, height: 600, light: 3)
        let films = try FilmPreviews(stocks: stocks, decoderChoices: DecoderChoices(route: .apple), patches: FixedPatchSource([first, second]))
        let a = Removal(patch: first.ref), b = Removal(patch: second.ref)
        for arguments in ["default", "distortion=off", "distortion-amount=140", "vignette=40", "defringe-purple=8"] {
            let values = try LensSettings(arguments: arguments)
            let key = films.key(frame, lens: values)
            let lens = try #require(films.lensCorrection(for: frame, settings: values))
            #expect(key.hasSuffix("|" + lens.digest) && !key.contains("+remove-"))
            let on = try values.settingRemovals([a, b]), digest = try #require([a, b].renderDigest)
            #expect(films.key(frame, lens: on) == key + "+remove-" + digest)
            #expect(films.lensCorrection(for: frame, settings: on)?.removals == [a, b])
            #expect(films.key(frame, lens: try values.settingRemovals([a.setting(isOn: false), b.setting(isOn: false)])) == key)
            #expect(films.key(frame, lens: try values.settingRemovals([a.setting(isOn: false), b])) == films.key(frame, lens: try values.settingRemovals([b])))
            let others = [[a], [b], [b, a], [a.setting(includesEffects: false), b]]
            let keys = try others.map { films.key(frame, lens: try values.settingRemovals($0)) } + [key, films.key(frame, lens: on)]
            #expect(Set(keys).count == keys.count)
            let settings = try develop([a, b], lens: arguments), plain = try develop([], lens: arguments)
            let removed = try #require(films.lensCorrection(for: frame, settings: on))
            #expect(RenderGraph.version(for: settings, lens: removed) == RenderGraph.version(for: settings, lens: lens) + "+remove-" + digest)
            #expect(RenderGraph.version(for: settings, lens: removed) != RenderGraph.version(for: plain, lens: lens))
            let hidden = try develop([a.setting(isOn: false), b.setting(isOn: false)], lens: arguments)
            let hiddenLens = try #require(films.lensCorrection(for: frame, settings: hidden.lens))
            #expect(RenderGraph.version(for: hidden, lens: hiddenLens) == RenderGraph.version(for: hidden, lens: lens))
        }
        #expect(films.decodeCount == 0 && films.removalStatistics == (0, 0), "a key decodes nothing and lays nothing")
    }

    @Test(.enabled(if: RemovalSeamTests.hasSamples))
    func aRemovalReachesTheSheetsAndTheFrameViewsPicturesAsTheStageLaysIt() async throws {
        let (folder, frame, stocks) = try scene()
        defer { try? FileManager.default.removeItem(at: folder) }
        let made = try patch(x: 2600, y: 1500, width: 1600, height: 1200), source = FixedPatchSource([made])
        let removals = [Removal(patch: made.ref)]
        let films = try FilmPreviews(stocks: stocks, decoderChoices: DecoderChoices(route: .apple), patches: source)
        let gpu = try GPU(), stage = try LensStage(gpu: gpu, patches: source), decoder = AppleRawDecoder(gpu: gpu, contextPerDecode: true)
        let renderer = try FilmRenderer(gpu: gpu, stock: stocks[0])
        for arguments in ["default", "distortion=off"] {
            let settings = try develop(removals, lens: arguments), plain = try develop([], lens: arguments)
            let lens = LensResolver.correction(for: frame.url, settings: settings.lens)
            #expect(lens.removals == removals && lens.isIdentity == (arguments != "default"))
            var options = DecodeOptions()
            options.maxLongSide = FilmPreviews.previewLongSide
            options.lensCorrection = false
            let decoded = try decoder.decode(frame.url, options: options)
            let sheet = try stage.correct(decoded, with: lens)
            let expected = try films.displayImage(renderer.render(sheet, settings: settings).image.texture, space: .displayP3,
                                                  gamut: settings.outputGamut, maxPixelSize: 336)
            let shown = try #require(await films.film(frame, stock: 0, settings: settings, maxPixelSize: 336))
            #expect(try bytes(shown) == bytes(expected), "\(arguments)")
            let without = try #require(await films.film(frame, stock: 0, settings: plain, maxPixelSize: 336))
            #expect(try bytes(shown) != bytes(without), "\(arguments): the removal shows on the sheet")
            let pixels = 1201
            let neutral = try #require(await films.frameNeutral(frame, lens: settings.lens, pixels: pixels))
            let held = try #require(films.frameDecode(of: frame, lens: settings.lens, pixels: pixels))
            var frameOptions = FilmPreviews.frameDecodeOptions(longSide: pixels)
            frameOptions.lensCorrection = false
            let input = try decoder.decode(frame.url, options: frameOptions)
            let scene = try stage.correct(input, with: lens)
            #expect(held.lens == lens)
            #expect(ExposureAnalyzer.pixels(of: held.texture) == ExposureAnalyzer.pixels(of: scene.texture), "\(arguments)")
            #expect(ExposureAnalyzer.pixels(of: scene.texture) != ExposureAnalyzer.pixels(of: try stage.correct(input, with: lens.removing([])).texture))
            #expect(try bytes(neutral) == bytes(films.displayImage(scene.texture, space: .displayP3, gamut: .clip, maxPixelSize: pixels)))
            let film = try #require(await films.frameFilm(frame, stock: 0, settings: settings, pixels: pixels))
            #expect(try bytes(film) == bytes(films.displayImage(renderer.render(scene, settings: settings).image.texture, space: .displayP3,
                                                                     gamut: settings.outputGamut, maxPixelSize: pixels)))
            let hidden = try develop(removals.map { $0.setting(isOn: false) }, lens: arguments)
            let decodes = films.decodeCount
            _ = try #require(await films.frameNeutral(frame, lens: hidden.lens, pixels: pixels))
            let again = try #require(films.frameDecode(of: frame, lens: hidden.lens, pixels: pixels))
            #expect(films.decodeCount == decodes, "\(arguments): no decode for the eye")
            #expect(ExposureAnalyzer.pixels(of: again.texture) == ExposureAnalyzer.pixels(of: try stage.correct(input, with: lens.removing([])).texture),
                    "\(arguments)")
        }
        let bare = try FilmPreviews(stocks: stocks, decoderChoices: DecoderChoices(route: .apple))
        let skipped = try #require(await bare.film(frame, stock: 0, settings: try develop(removals), maxPixelSize: 336))
        let own = try #require(await bare.film(frame, stock: 0, settings: try develop([]), maxPixelSize: 336))
        #expect(try bytes(skipped) == bytes(own) && bare.removalStatistics == (0, 0))
    }

    @Test(.enabled(if: RemovalSeamTests.hasSamples))
    func autoMeasuresTheDecodeAndNeverARemoval() async throws {
        let (folder, frame, stocks) = try scene()
        defer { try? FileManager.default.removeItem(at: folder) }
        let made = try patch(x: 1200, y: 600, width: 4600, height: 3400, light: 40)
        let removals = [Removal(patch: made.ref)]
        let plain = try FilmPreviews(stocks: stocks, decoderChoices: DecoderChoices(route: .apple))
        let own = try #require(await plain.film(frame, stock: 0, settings: try develop([]), maxPixelSize: 336))
        let expected = try #require(plain.cachedMeasurement(frame)), descriptor = try #require(plain.cachedDescriptor(frame))
        let workingSpace = try GPU().workingColorSpace

        for arguments in ["default", "distortion=off"] {
            let films = try FilmPreviews(stocks: stocks, decoderChoices: DecoderChoices(route: .apple), patches: FixedPatchSource([made]))
            let removed = try #require(await films.film(frame, stock: 0, settings: try develop(removals, lens: arguments), maxPixelSize: 336))
            #expect(films.removalStatistics == (1, 1) && films.decodeCount == 1)
            if arguments == "default" { #expect(try bytes(removed) != bytes(own), "the removal shows") }
            #expect(films.cachedMeasurement(frame) == expected, "\(arguments)")
            #expect(films.cachedDescriptor(frame) == descriptor, "\(arguments)")
            #expect(await films.measure(frame) == .measured(expected, descriptor), "\(arguments)")
            #expect(await films.analysis(frame) == expected.analysis && films.decodeCount == 1, "\(arguments)")
            let lens = try develop(removals, lens: arguments).lens
            _ = try #require(await films.frameNeutral(frame, lens: lens, pixels: FilmPreviews.previewLongSide))
            let scene = try #require(films.frameDecode(of: frame, lens: lens, pixels: FilmPreviews.previewLongSide))
            let seen = ExposureAnalyzer.measure(scene, workingSpace: workingSpace, info: frame.info)
            #expect(seen.analysis != expected.analysis, "\(arguments): the removal is large enough to move a measurement")
            #expect(films.cachedMeasurement(frame) == expected, "\(arguments)")
        }
    }

    @Test(.enabled(if: RemovalSeamTests.hasSamples))
    func aLightSliderBuildsNothingInTheStageAndALensSliderLaysTheKeptPatchAgain() async throws {
        let (folder, frame, stocks) = try scene()
        defer { try? FileManager.default.removeItem(at: folder) }
        let made = try patch(x: 2600, y: 1500, width: 1600, height: 1200), removals = [Removal(patch: made.ref)]
        let films = try FilmPreviews(stocks: stocks, decoderChoices: DecoderChoices(route: .apple), patches: FixedPatchSource([made]))
        let side = 1000, lens = try develop(removals).lens
        let first = try #require(await films.frameFilm(frame, stock: 0, settings: try develop(removals), pixels: side))
        let staged = try #require(films.frameDecode(of: frame, lens: lens, pixels: side))
        let built = films.removalStatistics, decodes = films.decodeCount, held = films.heldBytes
        #expect(built == (1, 1) && decodes == 1)
        let bare = try FilmPreviews(stocks: stocks, decoderChoices: DecoderChoices(route: .apple))
        _ = try #require(await bare.frameFilm(frame, stock: 0, settings: try develop(removals), pixels: side))
        #expect(held == bare.heldBytes + 40_950)
        var pictures = [try bytes(first)]
        for exposure in stride(from: Float(-1), through: 1, by: 0.25) where exposure != 0 {
            let film = try #require(await films.frameFilm(frame, stock: 0, settings: try develop(removals, exposure: exposure), pixels: side))
            pictures.append(try bytes(film))
            #expect(films.removalStatistics == built && films.decodeCount == decodes, "exposure \(exposure)")
            #expect(films.frameDecode(of: frame, lens: lens, pixels: side)?.image === staged.image, "exposure \(exposure)")
        }
        #expect(Set(pictures).count == pictures.count, "each value made a picture of its own")
        _ = try #require(await films.film(frame, stock: 0, settings: try develop(removals, exposure: 0.5), maxPixelSize: 336, frameViewSide: side))
        #expect(films.removalStatistics == built)

        for (index, amount) in [110, 120, 130, 140].enumerated() {
            let settings = try develop(removals, lens: "distortion-amount=\(amount)")
            _ = try #require(await films.frameFilm(frame, stock: 0, settings: settings, pixels: side))
            #expect(films.removalStatistics == (built.uploads, built.composites + index + 1) && films.decodeCount == decodes)
            #expect(films.frameDecode(of: frame, lens: settings.lens, pixels: side)?.lens?.removals == removals)
        }
        #expect(films.keptPatchLimit == LensStage.defaultKeptPatchBytes)
        films.isDevelopRunning = true
        #expect(films.keptPatchLimit == FilmPreviews.developPatchBytes && FilmPreviews.developPatchBytes == 64 << 20)
        films.isDevelopRunning = false
        #expect(films.keptPatchLimit == LensStage.defaultKeptPatchBytes)
        films.trimForDevelop()
        #expect(films.heldBytes == 0)
        try films.prepareStocks()
        _ = try #require(await films.frameFilm(frame, stock: 0, settings: try develop(removals), pixels: side))
        #expect(films.removalStatistics.uploads == built.uploads + 1, "uploaded again after the trim")
    }

    @Test(.enabled(if: RemovalSeamTests.hasSamples))
    func theModelsInputIsCutFromTheFullSizeDecodeWithTheEarlierRemovalsLaid() async throws {
        let (folder, frame, stocks) = try scene(Self.small)
        defer { try? FileManager.default.removeItem(at: folder) }
        let made = try patch(x: 1000, y: 700, width: 900, height: 700), source = FixedPatchSource([made])
        let removals = [Removal(patch: made.ref)]
        let films = try FilmPreviews(stocks: stocks, decoderChoices: DecoderChoices(route: .apple), patches: source)
        let notes = Notes()
        films.observeWork = { notes.add($0) }
        let gpu = try GPU(), stage = try LensStage(gpu: gpu, patches: source)
        var options = DecodeOptions()
        options.tileSize = RollDeveloper.decodeTile
        options.learnedTileSize = RollDeveloper.learnedDecodeTile
        options.lensCorrection = false
        let decoded = try AppleRawDecoder(gpu: gpu, contextPerDecode: true).decode(frame.url, options: options)
        #expect(decoded.scale == 1 && LensStage.isFullSize(decoded))
        let before = ExposureAnalyzer.pixels(of: decoded.texture)

        let box = try RemovalPatch.Box(x: 1300, y: 800, width: 700, height: 520)
        let plain = try await films.removalInput(frame, lens: try LensSettings(arguments: "distortion-amount=150,vignette=30"), box: box)
        #expect(plain.box == box && plain.decoder == decoded.decoderVersion)
        #expect(plain.rgb == cut(decoded, box))
        #expect(notes.count("removal-input-decode \(frame.name) +") == 1, "no decode is held, so one is made")
        let removed = try await films.removalInput(frame, lens: try LensSettings.default.settingRemovals(removals), box: box)
        #expect(removed.rgb == (try stage.removalInput(decoded, removals: removals, box: box)))
        #expect(removed.rgb != plain.rgb, "the earlier removal is in the crop")
        #expect(ExposureAnalyzer.pixels(of: decoded.texture) == before)
        let hidden = try await films.removalInput(frame, lens: try LensSettings.default.settingRemovals(removals.map { $0.setting(isOn: false) }), box: box)
        #expect(hidden == plain)
        #expect(notes.count("removal-input-decode \(frame.name) +") == 3 && films.removalStatistics == (1, 1))

        let flat = try LensSettings(arguments: "distortion=off")
        await films.holdFrameDecode(frame, lens: flat, pixels: 8000)
        let held = try #require(films.frameDecode(of: frame, lens: flat, pixels: 8000))
        #expect(held.width == decoded.width && held.height == decoded.height && held.lens?.isIdentity == true)
        let whole = ExposureAnalyzer.pixels(of: held.texture)
        let unstaged = LinearFrame(image: held.image, decoderVersion: held.decoderVersion, scale: held.scale, pins: held.pins, picture: held.picture)
        let fromHeld = try await films.removalInput(frame, lens: .default, box: box)
        #expect(fromHeld.rgb == cut(unstaged, box) && fromHeld.decoder == held.decoderVersion)
        let laid = try await films.removalInput(frame, lens: try flat.settingRemovals(removals), box: box)
        #expect(laid.rgb == (try stage.removalInput(unstaged, removals: removals, box: box)) && laid.rgb != fromHeld.rgb)
        #expect(notes.count("removal-input-decode \(frame.name) +") == 3, "the held decode served both")
        #expect(notes.count("removal-input \(frame.name) +") == 5 && notes.count("removal-input \(frame.name) -") == 5)
        #expect(ExposureAnalyzer.pixels(of: held.texture) == whole, "the frame view's decode is left as it was")

        await #expect(throws: RemovalError.invalid("a removal's input lies inside the frame")) {
            try await films.removalInput(frame, lens: .default, box: try RemovalPatch.Box(x: 3000, y: 2000, width: 700, height: 520))
        }
        let gone = Frame(id: 1, url: folder.appendingPathComponent("gone.ARW"), info: frame.info)
        await #expect(throws: RemovalError.invalid("the raw cannot be read")) { try await films.removalInput(gone, lens: .default, box: box) }
    }

    @Test(.enabled(if: RemovalSeamTests.hasSamples))
    func aRAW9FramesInputIsDecodedOverItsBoxAloneWithTheWholeDecodesBits() async throws {
        let (folder, frame, stocks) = try scene()
        defer { try? FileManager.default.removeItem(at: folder) }
        let box = try RemovalPatch.Box(x: 5801, y: 1103, width: 896, height: 640)
        let over = try patch(x: 5600, y: 1300, width: 700, height: 500), inside = try patch(x: 6100, y: 1250, width: 400, height: 300, light: 2)
        let source = FixedPatchSource([over, inside])
        let removals = [Removal(patch: over.ref), Removal(patch: inside.ref, includesEffects: false)]
        let films = try FilmPreviews(stocks: stocks, decoderChoices: DecoderChoices(route: .raw9), patches: source)
        let notes = Notes(), decoding = "removal-input-decode \(frame.name) +"
        films.observeWork = { notes.add($0) }
        let gpu = try GPU(maxIdlePoolBytes: 0), stage = try LensStage(gpu: gpu, patches: source)
        func whole(_ version: AppleDecoderVersion) throws -> LinearFrame {
            var options = DecodeOptions()
            options.appleDecoder = version
            options.tileSize = RollDeveloper.decodeTile
            options.learnedTileSize = RollDeveloper.learnedDecodeTile
            options.lensCorrection = false
            return try AppleRawDecoder(gpu: gpu, contextPerDecode: true).decode(frame.url, options: options)
        }
        let learned = try whole(.learned), held = films.heldBytes
        for lens in [LensSettings.default, try LensSettings(arguments: "distortion-amount=150").settingRemovals(removals)] {
            for tile in [1024, 2048] {
                films.learnedDecodeTile = tile
                let crop = try await films.removalInput(frame, lens: lens, box: box)
                try #require(crop.box == box && crop.decoder == learned.decoderVersion && films.lastRemovalInputTile == tile)
                #expect(isSame(crop.rgb, as: try stage.removalInput(learned, removals: lens.removals, box: box), over: box), "\(lens.removals.count) removals, \(tile)")
                #expect(films.heldBytes == held || !lens.removals.isEmpty, "no decode is kept")
            }
        }
        #expect(notes.count(decoding) == 4)
        await #expect(throws: RemovalError.invalid("a removal's input lies inside the frame")) {
            try await films.removalInput(frame, lens: .default, box: try RemovalPatch.Box(x: 6500, y: 0, width: 640, height: 640))
        }

        films.observeWork = { if $0 == decoding { films.removeAll() } }
        await #expect(throws: CancellationError.self) { try await films.removalInput(frame, lens: .default, box: box) }
        films.observeWork = nil
        #expect(try await films.removalInput(frame, lens: .default, box: box).decoder == learned.decoderVersion, "a stopped box is not RAW 9's failure")

        let refusing = DecoderChoices(route: .raw9)
        refusing.refuseRAW9(frame.url)
        let fellBack = try await FilmPreviews(stocks: stocks, decoderChoices: refusing).removalInput(frame, lens: .default, box: box)
        let classic = try whole(.classic)
        try #require(fellBack.box == box && fellBack.decoder == classic.decoderVersion)
        #expect(isSame(fellBack.rgb, as: cut(classic, box), over: box), "RAW 8's whole decode after RAW 9's failure")
    }
}

private final class Notes: @unchecked Sendable {
    private let lock = NSLock()
    private var said: [String] = []
    func add(_ note: String) { lock.withLock { said.append(note) } }
    func count(_ note: String) -> Int { lock.withLock { said.filter { $0 == note }.count } }
}

import CoreGraphics
import Foundation
import ImageIO
import Synchronization
import Testing
@testable import ArgentCore
@testable import ArgentRoll

@Suite(.serialized, .rawDecodes) struct SmartMaskWiringTests {
    private static let samples = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent("samples")
    private static let sample = samples.appendingPathComponent("ILCE-7M4_DSC06674_FullFrame-LossLess-Compressed-Large.ARW")
    static var hasSample: Bool { FileManager.default.fileExists(atPath: sample.path) }

    private static func topSeed() throws -> MaskRaster {
        try MaskRaster(width: 512, height: 341, plane: (0..<(512 * 341)).map { $0 / 512 < 102 ? 255 : 0 })
    }

    private static func sky(_ ref: RasterRef, exposure: Float = -1) throws -> MaskSet {
        let frame = try MaskFrame(orientation: 1, width: 7008, height: 4672, decoder: .raw9, lensCorrection: true)
        return try MaskSet(masks: [Mask(components: [MaskComponent(shape: .smart(SmartSelection(kind: .sky, raster: ref, frame: frame)))],
                                        adjustments: try ManualAdjustments(exposureEV: exposure))])
    }

    @Test(.enabled(if: SmartMaskWiringTests.hasSample))
    func theSheetAndTheFrameViewRenderASmartMaskFromTheStore() async throws {
        let directory = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: directory) }
        try writeToyStock(id: "kodak-portra-400", in: directory)
        let films = try FilmPreviews(stocks: StockLibrary.load(from: directory).stocks, decoderChoices: DecoderChoices(route: .raw9))
        let store = MaskRasterStore(library: directory.appendingPathComponent("library"))
        let ref = try store.store(try Self.topSeed())
        let seeds = StoredMaskSeeds(store: store)
        films.maskSeeds = seeds
        let frame = try #require(await RollScanner.scan(Self.samples).frames.first { $0.name.contains("Large") })
        let plain = try MaskFixtures.settings(.empty), masked = try MaskFixtures.settings(try Self.sky(ref))

        let sheet = try #require(await films.film(frame, stock: 0, settings: plain, maxPixelSize: 336))
        let sheetMasked = try #require(await films.film(frame, stock: 0, settings: masked, maxPixelSize: 336))
        let top = try wiringLightness(sheetMasked, 0..<0.1) - wiringLightness(sheet, 0..<0.1)
        let bottom = try wiringLightness(sheetMasked, 0.85..<1) - wiringLightness(sheet, 0.85..<1)
        #expect(top < -3 && abs(bottom) < 0.5, "top \(top), bottom \(bottom)")
        let view = try #require(await films.frameFilm(frame, stock: 0, settings: plain, pixels: 1201))
        let viewMasked = try #require(await films.frameFilm(frame, stock: 0, settings: masked, pixels: 1201))
        #expect(try wiringLightness(viewMasked, 0..<0.1) - wiringLightness(view, 0..<0.1) < -3)
        #expect(seeds.keptCount == 1)
        let lost = try MaskRaster(width: 64, height: 48, plane: [UInt8](repeating: 9, count: 64 * 48)).ref
        #expect(await films.film(frame, stock: 0, settings: try MaskFixtures.settings(try Self.sky(lost)), maxPixelSize: 336) == nil)
    }

    @Test(.enabled(if: SmartMaskWiringTests.hasSample))
    func theOverlayReadsTheRefinedFieldOnTheHeldDecode() async throws {
        let directory = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: directory) }
        try writeToyStock(id: "kodak-portra-400", in: directory)
        let films = try FilmPreviews(stocks: StockLibrary.load(from: directory).stocks, decoderChoices: DecoderChoices(route: .raw9))
        let store = MaskRasterStore(library: directory.appendingPathComponent("library"))
        let seed = try Self.topSeed()
        let ref = try store.store(seed)
        films.maskSeeds = StoredMaskSeeds(store: store)
        let frame = try #require(await RollScanner.scan(Self.samples).frames.first { $0.name.contains("Large") })
        let maskFrame = try MaskFrame(orientation: 1, width: 7008, height: 4672, decoder: .raw9, lensCorrection: true)
        let selection = SmartSelection(kind: .sky, raster: ref, frame: maskFrame)
        #expect(films.refinedSelection(selection, on: frame, lens: .default, width: 1024, height: 683) == nil, "no decode held yet")

        _ = try #require(await films.frameFilm(frame, stock: 0, settings: try MaskFixtures.settings(try Self.sky(ref)), pixels: 1201))
        let builds = films.maskRefinerStatistics.builds
        let field = try #require(films.refinedSelection(selection, on: frame, lens: .default, width: 1024, height: 683))
        #expect(field.count == 1024 * 683)
        #expect(films.maskRefinerStatistics.builds == builds && builds > 0)
        #expect(films.refinedSelection(selection, on: frame, lens: .default, width: 1024, height: 683) == field)
        let draft = try #require(films.refinedSelection(selection, on: frame, lens: .default, width: 512, height: 341))
        #expect(draft.count == 512 * 341 && films.maskRefinerStatistics.builds == builds)
        func row(_ values: [UInt8], _ y: Int, width: Int) -> Double { Double(values[(y * width)..<((y + 1) * width)].reduce(0) { $0 + Int($1) }) / Double(width) }
        #expect(row(field, 20, width: 1024) > 250 && row(field, 600, width: 1024) < 5)
        let edge = (0..<683).first { row(field, $0, width: 1024) < 128 } ?? 0
        #expect(abs(edge - 683 * 102 / 341) < 20, "the refined edge at row \(edge)")
        #expect(films.heldBytes > 0)
        films.removeAll()
        #expect(films.refinedSelection(selection, on: frame, lens: .default, width: 1024, height: 683) == nil)
    }

    @Test(.enabled(if: SmartMaskWiringTests.hasSample))
    func aRegionIsReadFromTheDecodeItsFilmWasMadeFrom() async throws {
        let directory = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: directory) }
        try writeToyStock(id: "kodak-portra-400", in: directory)
        let films = try FilmPreviews(stocks: StockLibrary.load(from: directory).stocks, decoderChoices: DecoderChoices(route: .raw9))
        let frame = try #require(await RollScanner.scan(Self.samples).frames.first { $0.name.contains("Large") })
        let mask = Mask(components: [MaskComponent(shape: .linear(.init(full: MaskPoint(x: 0.5, y: 0), zero: MaskPoint(x: 0.5, y: 0.6))))])
        let half = CGRect(x: 0.25, y: 0.25, width: 0.5, height: 0.5)
        _ = try #require(await films.frameFilm(frame, stock: 0, settings: DevelopSettings(), pixels: 1201))
        let decodes = films.decodeCount

        let small = try #require(await films.regionCoverage(of: mask, version: MaskSet.currentVersion, on: frame, lens: .default, pixels: 1201, fractions: half))
        #expect(abs(small.width - 601) <= 1 && small.values.count == small.width * small.height)
        #expect(films.decodeCount == decodes, "the film's own decode is held")

        let large = try #require(await films.regionCoverage(of: mask, version: MaskSet.currentVersion, on: frame, lens: .default, pixels: 2402, fractions: half))
        #expect(abs(large.width - 1201) <= 1, "its own texels, not the smaller decode's")
        #expect(films.decodeCount == decodes + 1 && films.keepsFrameDecode(frame, lens: .default, pixels: 2402))
    }

    @Test(.enabled(if: SmartMaskWiringTests.hasSample))
    func aDevelopPrintsASmartMaskFromTheSeedsItsLaneHolds() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ArgentSmartDevelop-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let stock = Stock(id: "toy", displayName: "Toy", status: "synthetic", boxSpeed: 400, densityRange: 2.5,
                          exposurePerUnit: SIMD3(0.8, 0.85, 0.8), negative: LUT3D.identity(size: 5), print: LUT3D.identity(size: 5))
        let controls = RollControls()
        func develop(_ masks: (RasterRef) throws -> MaskSet, into name: String) async throws -> CGImage {
            let place = root.appendingPathComponent(name), folder = place.appendingPathComponent("roll")
            let library = place.appendingPathComponent("library")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let raw = folder.appendingPathComponent(Self.sample.lastPathComponent)
            do { try FileManager.default.linkItem(at: Self.sample, to: raw) } catch { try FileManager.default.copyItem(at: Self.sample, to: raw) }
            let frame = try #require(await RollScanner.scan(folder).frames.first)
            let baseline = AutomaticBaseline(sourceSHA256: try RecipeStore.sha256(of: frame.url), stockID: stock.id, stockDigest: stock.digest,
                                             controls: controls, aim: PrintAim(), analysisVersion: ExposureAnalysis.currentVersion,
                                             baseRender: Recipe.Render(settings: controls.settings(for: stock, aim: PrintAim()), grain: .off))
            let ref = try MaskRasterStore(library: library).store(try Self.topSeed())
            let recipe = try Recipe.make(frame: frame, byteCount: RecipeStore.byteCount(of: frame.url), stock: stock, stockDigest: stock.digest,
                                         roll: controls, own: FrameControls(),
                                         manual: ManualEdit(adjustments: try ManualAdjustments(masks: try masks(ref)), baseline: baseline))
            let developer = try RollDeveloper(stocks: [stock], software: "Argent test", library: library)
            defer { developer.trim() }
            let outcomes = await developer.develop([RollDeveloper.Job(frame: frame, recipe: recipe)], to: place.appendingPathComponent("out"),
                                                   output: OutputSettings(size: .longEdge2048))
            guard case .developed(let file) = outcomes[0] else { throw CocoaError(.fileWriteUnknown, userInfo: ["outcome": "\(outcomes)"]) }
            let source = try #require(CGImageSourceCreateWithURL(file as CFURL, nil))
            return try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        }
        let plain = try await develop({ _ in .empty }, into: "plain"), masked = try await develop({ try Self.sky($0) }, into: "masked")
        let top = try wiringLightness(masked, 0..<0.1) - wiringLightness(plain, 0..<0.1)
        let bottom = try wiringLightness(masked, 0.85..<1) - wiringLightness(plain, 0.85..<1)
        #expect(top < -3 && abs(bottom) < 0.5, "top \(top), bottom \(bottom)")
    }

    private static func engine(models folder: URL?, in support: URL) throws -> (BundledSmartMasks, MaskInference) {
        let films = try SubjectClickTests.film(in: support)
        let engine = BundledSmartMasks(films: films, models: MaskModels(directory: folder, ledgerFile: support.appendingPathComponent("ledger.json")), app: "tests")
        return (engine, MaskInference(engine: engine, turns: films.decodeTurns))
    }

    private static func loaded(_ models: MaskModels) async -> [BundledMaskModel] {
        var loaded: [BundledMaskModel] = []
        for model in BundledMaskModel.allCases { if await models.isLoaded(model) { loaded.append(model) } }
        return loaded
    }

    @Test func warmingWithoutTheModelsLoadsNothingAndReturns() async throws {
        let support = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: support) }
        let (engine, inference) = try Self.engine(models: nil, in: support)
        await inference.warm()
        #expect(await Self.loaded(engine.models).isEmpty)
        #expect(!FileManager.default.fileExists(atPath: engine.models.ledgerFile.path))
        inference.cool()
        await inference.waitUntilIdle()
        #expect(inference.statistics.unloads == 0)
    }

    @Test(.enabled(if: MaskCanary.enabled && FileManager.default.fileExists(atPath: MaskCanary.sample.path)))
    func aWarmClickPreparesNothingAndFindsWhatAColdOneDoes() async throws {
        let support = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: support) }
        let (engine, inference) = try Self.engine(models: MaskCanary.models, in: support)
        let frame = try await SubjectClickTests.frame()
        await inference.warm()
        #expect(!engine.models.needsPreparation, "prepared as part of it")
        #expect(await Self.loaded(engine.models) == MaskModels.keptModels)
        func click(_ kind: SmartKind) async throws -> SmartSeed {
            let preparing = Mutex(false)
            let outcome = await inference.ask(kind, on: frame, sourceSHA256: String(repeating: "0", count: 64), lens: .default) { stage in
                if case .preparing = stage { preparing.withLock { $0 = true } }
            }.outcome.value
            #expect(!preparing.withLock { $0 })
            guard case .found(let seed, _) = outcome else { throw CocoaError(.featureUnsupported, userInfo: ["outcome": "\(outcome)"]) }
            return seed
        }
        let warm = [try await click(.sky), try await click(.subject)]
        #expect(await Self.loaded(engine.models) == MaskModels.keptModels, "a click takes back what it loaded itself, and only that")
        inference.cool()
        await inference.waitUntilIdle()
        #expect(await Self.loaded(engine.models).isEmpty)
        inference.forget(frame.url)
        let cold = [try await click(.sky), try await click(.subject)]
        #expect(warm.map(\.raster) == cold.map(\.raster) && warm.map(\.edge) == cold.map(\.edge))
        #expect(await Self.loaded(engine.models).isEmpty)
    }
}

private func wiringLightness(_ image: CGImage, _ band: Range<Double>) throws -> Double {
    let width = image.width, height = image.height
    let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
    let context = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 16, bytesPerRow: width * 8, space: space,
                                         bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder16Little.rawValue))
    context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
    let data = try #require(context.data).assumingMemoryBound(to: UInt16.self)
    func linear(_ code: UInt16) -> Double {
        let v = Double(code) / 65535
        return v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
    }
    let rows = Int(band.lowerBound * Double(height))..<max(Int(band.lowerBound * Double(height)) + 1, Int(band.upperBound * Double(height)))
    var total = 0.0, count = 0
    for row in rows {
        for column in 0..<width {
            let p = (row * width + column) * 4
            let y = 0.2126 * linear(data[p]) + 0.7152 * linear(data[p + 1]) + 0.0722 * linear(data[p + 2])
            total += y > 216.0 / 24389 ? 116 * cbrt(y) - 16 : y * 24389 / 27
            count += 1
        }
    }
    return total / Double(max(count, 1))
}

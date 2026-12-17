import ArgentCore
import Foundation
import Metal
import Testing
@testable import ArgentRoll

@Suite(.serialized, .rawDecodes) struct DevelopGrainStripTests {
    private static let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()
    private static let sample = root.appendingPathComponent("samples/ILCE-7M4_DSC06674_FullFrame-LossLess-Compressed-Large.ARW")
    private static let portra = root.appendingPathComponent("build/stocks/kodak-portra-400")
    private static var hasInputs: Bool {
        FileManager.default.fileExists(atPath: sample.path)
            && FileManager.default.fileExists(atPath: portra.appendingPathComponent(Stock.manifestName).path)
    }

    @Test(.enabled(if: Self.hasInputs)) func aDevelopsLaneHoldsTheGrainStripsTheBudgetPlans() async throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("roll")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let link = folder.appendingPathComponent(Self.sample.lastPathComponent)
        do { try FileManager.default.linkItem(at: Self.sample, to: link) } catch { try FileManager.default.copyItem(at: Self.sample, to: link) }
        let roll = await RollScanner.scan(folder)
        let frame = try #require(roll.frames.first)
        let stock = try Stock.load(from: Self.portra)
        let library = root.appendingPathComponent("library")
        let developer = try RollDeveloper(stocks: [stock], software: "Argent test", library: library)
        let recipe = Recipe(frame: frame, byteCount: RecipeStore.byteCount(of: frame.url), stock: stock, stockDigest: stock.digest,
                            roll: RollControls(), own: FrameControls(grain: .natural), previous: nil)
        let settings = recipe.render.settings
        try #require(settings.grain > 0 && stock.structuralGrain != nil)
        let outcomes = await developer.develop([RollDeveloper.Job(frame: frame, recipe: recipe)], to: root.appendingPathComponent("out"),
                                               output: OutputSettings(grain: .natural))
        guard case .developed = try #require(outcomes.first) else { Issue.record("\(outcomes)"); return }
        let size = RollDeveloper.pixelSize(of: frame.url)
        let planned = DevelopBudget.filmLookWorking(stock: stock, settings: settings, width: size.width, height: size.height).grainBricks
        print("DEVELOP GRAIN STRIPS \(size.width)x\(size.height): lane holds \(developer.grainStripBytes) bytes, budget plans \(planned)")
        #expect(developer.lastRenderTookGrainStrips)
        #expect(developer.grainStripBytes > 0 && developer.grainStripBytes <= planned)
        #expect(developer.grainStripBytes == planned)
        #expect(planned == FilmRenderer.grainStripBytes(stock: stock, settings: settings, width: size.width, height: size.height))
        developer.trim()
        #expect(developer.grainStripBytes == 0)
    }

    @Test(.enabled(if: Self.hasInputs)) func aScaledDecodesStripsAreWhatTheBudgetPlans() throws {
        let gpu = try GPU(maxIdlePoolBytes: 0)
        let decoder = try InHouseDecoder(gpu: gpu)
        let stock = try Stock.load(from: Self.portra)
        let renderer = try FilmRenderer(gpu: gpu, stock: stock)
        let lane = FilmGrainStrips(gpu: gpu)
        let settings = DevelopSettings(grain: 1, grainSeed: 5, halation: true, sharpen: true)
        var columns: [Int] = []
        for scale: Float in [0.5, 0.3, 0.08] {
            var options = DecodeOptions()
            options.scale = scale
            options.lensCorrection = false
            let decoded = try decoder.decode(Self.sample, options: options)
            let picture = try #require(decoded.picture)
            let rendered = (width: decoded.width, height: decoded.height)
            _ = try renderer.render(decoded, settings: settings, inPlace: true, grainStrips: lane)
            let planned = DevelopBudget.filmLookWorking(stock: stock, settings: settings, width: picture.width, height: picture.height,
                                                        rendered: rendered).grainBricks
            print("DEVELOP GRAIN STRIPS at \(scale) \(rendered.width)x\(rendered.height) of \(picture.width)x\(picture.height):"
                  + " lane holds \(lane.heldBytes) bytes, budget plans \(planned)")
            #expect(lane.lastRenderTookStrips, "\(scale)")
            #expect(lane.heldBytes > 0 && lane.heldBytes <= planned, "\(scale)")
            #expect(lane.heldBytes == FilmRenderer.grainStripBytes(stock: stock, settings: settings, width: rendered.width,
                                                                   height: rendered.height, picture: (picture.width, picture.height)))
            columns.append(lane.heldBytes / picture.width)
        }
        #expect(columns[0] == columns[1] && columns[2] < columns[0], "\(columns)")
        let window = try FilmGrainWindow(x: 1024, y: 512, width: 512, height: 384, fullLongSide: 7008)
        let brick = LinearFrame(image: try gpu.texturePool.acquire(width: 512, height: 384), decoderVersion: "brick", scale: 1)
        _ = try renderer.render(brick, settings: settings, inPlace: true, grainWindow: window, grainStrips: lane)
        #expect(!lane.lastRenderTookStrips && lane.heldBytes == 0)
    }
}

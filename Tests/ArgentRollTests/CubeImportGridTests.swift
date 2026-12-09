import ArgentCore
import Foundation
import Metal
import Testing
@testable import ArgentRoll

/// The grid an imported `.cube` is resampled onto, 97 points a side since 2026-12-08 (`CubeImporter.gridSize`), and the
/// looks imported on 65 before it, which stay as they were (colour audit of 2026-12-08, B2).
@Suite struct CubeImportGridTests {
    /// A smooth creative grade on sRGB-encoded values, 17 points a side, read from `.cube` text as the import sheet reads a
    /// file: an S-curve, a saturation change that turns with hue, and a split tone (the colour audit's synthetic look).
    static func lookCube() throws -> LUT3D {
        let size = 17
        var values: [Float] = []
        let step = 1 / Float(size - 1)
        for b in 0..<size { for g in 0..<size { for r in 0..<size {
            let rgb = SIMD3(Float(r), Float(g), Float(b)) * step
            let y = (rgb * SIMD3(0.2126, 0.7152, 0.0722)).sum()
            var s = y + (rgb - y) * (1.25 + 0.25 * tanh(4 * (rgb.x - rgb.z)))
            s += SIMD3(0.03, 0, -0.03) * ((0.5 - abs(y - 0.5)) * (y > 0.5 ? 1 : y < 0.5 ? -1 : 0))
            for c in 0..<3 {
                values.append(min(max(0.5 + 0.5 * tanh(2.2 * (s[c] - 0.5)) / tanh(1.1), 0), 1))
            }
        } } }
        return try LUT3D.parseCube(try LUT3D(size: size, values: values).cubeText(title: "Look"))
    }

    static let options = CubeImporter.Options(grain: .fine, halation: .subtle, boxSpeed: 200,
                                              canisterColor: .init(red: 0.8, green: 0.5, blue: 0.2))

    /// `Stock.digest` of `lookCube` imported with `options` by `main` at 08870c3e, whose importer baked every look at 65
    /// points a side: the digest each edit of a frame through such a stock records, and must go on finding.
    static let digestAt65 = "bb27fdf1c2c47974093b09d62b7faadbb26c9c5638372e2494a29a8ade160c54"

    @Test func aNewImportIsBakedOnTheFinerGridAndRoundTripsThroughTheStoreAndAnArchive() throws {
        try withFolder { root in
            let stock = try CubeImporter.bake(try Self.lookCube(), id: "user-new-look", name: "New Look", options: Self.options)
            #expect(CubeImporter.gridSize == 97)
            #expect(stock.print.size == 97 && stock.print.values.count == 97 * 97 * 97 * 3)
            #expect(stock.negative.size == 2)
            #expect(stock.digest != Self.digestAt65)

            let store = UserStockStore(folder: root.appendingPathComponent("Stocks"))
            let folder = try store.install(stock)
            let manifest = try JSONSerialization.jsonObject(with: Data(contentsOf: folder.appendingPathComponent(Stock.manifestName)))
            #expect(((manifest as? [String: Any])?["print"] as? [String: Any])?["size"] as? Int == 97)
            #expect(try Data(contentsOf: folder.appendingPathComponent("print.lut3d")).count == 16 + 97 * 97 * 97 * 12)
            let loaded = try #require(store.loadAll().stocks.first { $0.id == stock.id })
            #expect(loaded.origin == .userImported)
            #expect(loaded.print.size == 97)
            #expect(loaded.print.values == stock.print.values)
            #expect(loaded.grain == stock.grain && loaded.halation == stock.halation && loaded.boxSpeed == 200)
            #expect(loaded.digest == stock.digest)

            // An exported package installs the same tables elsewhere.
            let package = root.appendingPathComponent("New Look.argentstock")
            try store.exportStock(id: stock.id, to: package)
            let received = try UserStockStore(folder: root.appendingPathComponent("Received")).importStock(from: package)
            #expect(received.id == stock.id && received.origin == .userImported)
            #expect(received.print.size == 97)
            #expect(received.digest == stock.digest)
        }
    }

    /// A look imported before the grid moved, as the app stored it, is the stock it was: it loads on its 65 points with the
    /// digest `main` gave it and bakes nothing on the way, an edit that names `(id, digest)` still finds it, and the develop
    /// renders through it what its 65-point table renders, not what a new import of the same cube would.
    @Test func aLookImportedOnSixtyFivePointsLoadsResolvesAndRendersAsItDid() throws {
        try withFolder { root in
            let cube = try Self.lookCube()
            let old = try CubeImporter.bake(cube, id: "user-old-look", name: "Old Look", options: Self.options, size: 65)
            // Byte for byte the stock an import made before 2026-12-08.
            #expect(old.digest == Self.digestAt65)
            let store = UserStockStore(folder: root.appendingPathComponent("Stocks"))
            let folder = try store.install(old)
            let stored = try Self.files(in: folder)

            let bundled = root.appendingPathComponent("Bundled", isDirectory: true)
            try FileManager.default.createDirectory(at: bundled, withIntermediateDirectories: true)
            let library = StockLibrary.load(from: bundled, userDirectory: store.folder)
            let loaded = try #require(library.stocks.first { $0.id == old.id })
            #expect(loaded.origin == .userImported)
            #expect(loaded.print.size == 65 && loaded.print.values == old.print.values)
            #expect(loaded.digest == Self.digestAt65)
            #expect(try Self.files(in: folder) == stored)

            let digests = SourceDigests(settle: 0)
            let developer = try RollDeveloper(stocks: library.stocks, software: "Argent test",
                                              library: root.appendingPathComponent("recipes"), digests: digests,
                                              decoderChoices: DecoderChoices(route: .apple), recipeWriter: RecipeWriter(digests: digests))
            #expect(developer.digest(ofStock: old.id) == Self.digestAt65)
            guard case .success(let pinned) = developer.stock(id: old.id, digest: Self.digestAt65) else {
                Issue.record("an edit that names the 65-point import should still find it")
                return
            }
            #expect(pinned.print.size == 65)

            let gpu = try GPU()
            let settings = DevelopSettings(labBalance: SIMD3(0.2, -0.1, 0.15), grain: 1, grainSeed: 7, halation: true, sharpen: true)
            let developed = try Self.render(try developer.renderer(for: pinned, settings: settings), settings, gpu: gpu)
            let before = try Self.render(try FilmRenderer(gpu: gpu, stock: old), settings, gpu: gpu)
            #expect(developed == before)
            let reimported = try CubeImporter.bake(cube, id: old.id, name: "Old Look", options: Self.options)
            #expect(reimported.print.size == 97)
            #expect(try Self.render(try FilmRenderer(gpu: gpu, stock: reimported), settings, gpu: gpu) != before)
        }
    }

    /// Each file of a stock folder by name, with its bytes.
    private static func files(in folder: URL) throws -> [String: Data] {
        let names = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        return try Dictionary(uniqueKeysWithValues: names.map { ($0, try Data(contentsOf: folder.appendingPathComponent($0))) })
    }

    /// A frame of saturated and gentle colours, every hue, from four stops under mid-gray to four over, through `renderer`:
    /// the half floats its print pass wrote.
    private static func render(_ renderer: FilmRenderer, _ settings: DevelopSettings, gpu: GPU) throws -> [UInt16] {
        let (width, height) = (64, 48)
        let texture = try gpu.makeTexture(width: width, height: height)
        var halves = [Float16](repeating: 1, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let hue = Float(x) / Float(width) * 2 * .pi
                let level = 0.18 * exp2(Float(y) / Float(height - 1) * 8 - 4)
                let saturation: Float = y % 2 == 0 ? 0.9 : 0.3
                for c in 0..<3 {
                    halves[(y * width + x) * 4 + c] = Float16(level * (1 + saturation * cos(hue - Float(c) * 2 * .pi / 3)))
                }
            }
        }
        halves.withUnsafeBytes {
            texture.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0, withBytes: $0.baseAddress!,
                            bytesPerRow: width * 8)
        }
        let rendered = try renderer.render(LinearFrame(image: PooledTexture(unpooled: texture), decoderVersion: "test", scale: 1),
                                           settings: settings)
        var pixels = [UInt16](repeating: 0, count: width * height * 4)
        pixels.withUnsafeMutableBytes {
            rendered.image.texture.getBytes($0.baseAddress!, bytesPerRow: width * 8,
                                            from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
        }
        return pixels
    }

    private func withFolder(_ action: (URL) throws -> Void) throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("argent-cube-grid-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        try action(folder)
    }
}

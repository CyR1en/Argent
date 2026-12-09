import Foundation
import Metal
import QuartzCore
import Testing
@testable import ArgentCore

/// What an imported look costs on the grid it is baked on: 65 points a side, as every import before 2026-12-08, and
/// `CubeImporter.gridSize` since. Runs only with ARGENT_MEASURE=1, best in release:
///
///     ARGENT_MEASURE=1 swift test -c release --filter CubeImportMeasureTests
///
/// `importCosts` times the bake (as the import sheet's preview and its Import button make it) and each later use of the
/// stock (hashing its tables as its digest does, a load from its folder, its texture, a renderer and a render of a 6-megapixel frame), and reports
/// the bytes its Print LUT holds in memory, on disk and on the GPU. ARGENT_CUBES names a folder of `.cube` files to import
/// (default: the identity); with ARGENT_OUT each stock is also written there, as `<cube name>-<size>`, as the app installs
/// it. `renderCosts` renders a 12-megapixel frame through each cube's two grids in turn, so clocks and caches treat both
/// alike. `builderCosts` times the Stock Builder's save of a stock derived from such an import.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["ARGENT_MEASURE"] == "1"))
struct CubeImportMeasureTests {
    private static let sizes = [65, CubeImporter.gridSize]

    private static func milliseconds(_ body: () throws -> Void) rethrows -> Double {
        let start = CACurrentMediaTime()
        try body()
        return (CACurrentMediaTime() - start) * 1000
    }

    /// The median of `count` runs after one to warm up.
    private static func median(_ count: Int = 7, _ body: () throws -> Void) rethrows -> Double {
        try body()
        let runs = try (0..<count).map { _ in try milliseconds(body) }.sorted()
        return runs[count / 2]
    }

    private static func cubes() throws -> [(name: String, cube: LUT3D)] {
        guard let folder = ProcessInfo.processInfo.environment["ARGENT_CUBES"] else { return [("identity-2", .identity(size: 2))] }
        return try FileManager.default.contentsOfDirectory(at: URL(fileURLWithPath: folder), includingPropertiesForKeys: nil)
            .filter { $0.pathExtension.lowercased() == "cube" }.sorted { $0.path < $1.path }
            .map { ($0.deletingPathExtension().lastPathComponent, try LUT3D.parseCube(String(contentsOf: $0, encoding: .utf8))) }
    }

    /// Scene light from eight stops under mid-gray to four over, a different colour at every pixel.
    private static func frame(gpu: GPU, width: Int, height: Int) throws -> LinearFrame {
        let texture = try gpu.makeTexture(width: width, height: height)
        var halves = [Float16](repeating: 1, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let i = (y * width + x) * 4, u = Float(x) / Float(width), v = Float(y) / Float(height)
                halves[i] = Float16(exp2(u * 12 - 8))
                halves[i + 1] = Float16(exp2(v * 12 - 8) * (0.5 + u))
                halves[i + 2] = Float16(exp2((u + v) * 6 - 8))
            }
        }
        halves.withUnsafeBytes {
            texture.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0, withBytes: $0.baseAddress!,
                            bytesPerRow: width * 8)
        }
        return LinearFrame(image: PooledTexture(unpooled: texture), decoderVersion: "measure", scale: 1)
    }

    @Test func importCosts() throws {
        let gpu = try GPU()
        _ = try gpu.shaderLibrary()
        let out = ProcessInfo.processInfo.environment["ARGENT_OUT"].map { URL(fileURLWithPath: $0) }
        let frame = try Self.frame(gpu: gpu, width: 3000, height: 2000)
        for (name, cube) in try Self.cubes() {
            for size in Self.sizes {
                var stock = try CubeImporter.bake(cube, id: "user-measure", name: name, size: size)
                let bake = try Self.median(5) { stock = try CubeImporter.bake(cube, id: "user-measure", name: name, size: size) }
                let folder = out?.appendingPathComponent("\(name)-\(size)") ?? FileManager.default.temporaryDirectory
                    .appendingPathComponent("argent-cube-measure-\(UUID().uuidString)")
                try? FileManager.default.removeItem(at: folder)
                let write = try Self.median(5) { try stock.write(to: folder) }
                defer { if out == nil { try? FileManager.default.removeItem(at: folder) } }
                let file = try Data(contentsOf: folder.appendingPathComponent("print.lut3d")).count
                let load = try Self.median { _ = try Stock.load(from: folder, origin: .userImported) }
                // What `Stock.digest` (ArgentRoll) hashes: both tables' bytes, the print's 11 MB at 97 points.
                var digest = ""
                let digesting = Self.median { digest = Stock.sha256Hex(stock.negative.binaryData() + stock.print.binaryData()) }
                var texture = try stock.print.makeTexture(device: gpu.device)
                let upload = try Self.median { texture = try stock.print.makeTexture(device: gpu.device) }
                let renderer = try FilmRenderer(gpu: gpu, stock: stock)
                let making = try Self.median { _ = try FilmRenderer(gpu: gpu, stock: stock) }
                var gpuSeconds: [Double] = []
                let render = try Self.median {
                    let rendered = try renderer.render(frame, settings: DevelopSettings())
                    gpuSeconds.append(rendered.gpuSeconds)
                }
                gpuSeconds.sort()
                print(String(format: "CUBE-IMPORT cube=%@ size=%d bake_ms=%.1f write_ms=%.1f load_ms=%.2f digest_ms=%.2f "
                             + "texture_upload_ms=%.2f renderer_ms=%.2f render_6mp_ms=%.2f render_6mp_gpu_ms=%.2f "
                             + "values_bytes=%d file_bytes=%d texture_bytes=%d texture_allocated_bytes=%d tables_sha256=%@",
                             name, size, bake, write, load, digesting, upload, making, render,
                             gpuSeconds[gpuSeconds.count / 2] * 1000, stock.print.values.count * 4, file,
                             size * size * size * 8, texture.allocatedSize, digest))
            }
        }
    }

    @Test func renderCosts() throws {
        let gpu = try GPU()
        _ = try gpu.shaderLibrary()
        let frame = try Self.frame(gpu: gpu, width: 4000, height: 3000)
        let (warmup, rounds) = (5, 40)
        for (name, cube) in try Self.cubes() {
            let renderers = try Self.sizes.map {
                try FilmRenderer(gpu: gpu, stock: CubeImporter.bake(cube, id: "user-measure", name: name, size: $0))
            }
            var seconds = [[Double]](repeating: [], count: renderers.count)
            for round in 0..<(warmup + rounds) {
                for (index, renderer) in renderers.enumerated() {
                    let rendered = try renderer.render(frame, settings: DevelopSettings())
                    if round >= warmup { seconds[index].append(rendered.gpuSeconds) }
                }
            }
            for (size, runs) in zip(Self.sizes, seconds.map { $0.sorted() }) {
                print(String(format: "CUBE-IMPORT render cube=%@ size=%d frame=4000x3000 rounds=%d gpu_median_ms=%.3f "
                             + "gpu_p10_ms=%.3f gpu_p90_ms=%.3f", name, size, rounds, runs[runs.count / 2] * 1000,
                             runs[runs.count / 10] * 1000, runs[runs.count * 9 / 10] * 1000))
            }
        }
    }

    @Test func builderCosts() throws {
        for size in Self.sizes {
            let imported = try CubeImporter.bake(.identity(size: 2), id: "user-measure", name: "Imported", size: size)
            var plain = CustomStockSpec(derivedFrom: imported)
            plain.contrast = 1.2
            var stock = try CustomStockCompiler.compile(plain, id: "user-derived", name: "Derived", base: imported)
            let save = try Self.median(5) {
                stock = try CustomStockCompiler.compile(plain, id: "user-derived", name: "Derived", base: imported)
            }
            let draft = try Self.median(5) {
                _ = try CustomStockCompiler.compile(plain, id: "user-derived", name: "Derived", base: imported,
                                                    size: CustomStockCompiler.previewSize)
            }
            print(String(format: "CUBE-IMPORT builder foundation=%d save_print=%d save_ms=%.1f draft_ms=%.1f",
                         size, stock.print.size, save, draft))
        }
    }
}

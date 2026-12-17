import Foundation
import Metal
import Testing

@testable import ArgentCore

@Suite(.serialized) struct GrainStripExactnessTests {
    private static let structural = ["kodak-portra-400", "cinestill-800t", "kodak-gold-200"]
    private static let plain = "argent-neutral"

    private static func stockDirectory(_ id: String) -> URL? {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let candidate = root.appendingPathComponent("build/stocks/\(id)")
        return FileManager.default.fileExists(atPath: candidate.appendingPathComponent(Stock.manifestName).path) ? candidate : nil
    }

    private static var hasStocks: Bool { (structural + [plain]).allSatisfy { stockDirectory($0) != nil } }

    private func stock(_ id: String) throws -> Stock {
        try Stock.load(from: try #require(Self.stockDirectory(id), "baked stock \(id) is not present"))
    }

    private func frame(_ gpu: GPU, _ width: Int, _ height: Int, scale: Float) throws -> LinearFrame {
        let texture = try gpu.makeTexture(width: width, height: height)
        var values = [Float16](repeating: 1, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let u = Float(x) / Float(max(1, width - 1)), v = Float(y) / Float(max(1, height - 1))
                var h = UInt32(truncatingIfNeeded: x &* 73_856_093 ^ y &* 19_349_663)
                h = (h ^ (h >> 13)) &* 0x5bd1_e995
                let noise = Float(h >> 8 & 0xffff) / 65_535 - 0.5
                let light = 0.18 * exp2(6 * (u - 0.5) + 0.6 * noise)
                var rgb = SIMD3<Float>(light * (0.8 + 0.4 * v), light, light * (1.2 - 0.4 * v))
                if (x + 3 * y) % 97 == 0 { rgb = SIMD3(repeating: 64) }
                if (2 * x + y) % 89 == 0 { rgb = .zero }
                for c in 0..<3 { values[(y * width + x) * 4 + c] = Float16(rgb[c]) }
            }
        }
        values.withUnsafeBytes {
            texture.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0, withBytes: $0.baseAddress!,
                            bytesPerRow: width * 8)
        }
        return LinearFrame(image: PooledTexture(unpooled: texture), decoderVersion: "grain-strip-fixture", scale: scale)
    }

    private func bits(_ texture: MTLTexture) -> [UInt16] {
        var values = [UInt16](repeating: 0, count: texture.width * texture.height * 4)
        values.withUnsafeMutableBytes {
            texture.getBytes($0.baseAddress!, bytesPerRow: texture.width * 8,
                             from: MTLRegionMake2D(0, 0, texture.width, texture.height), mipmapLevel: 0)
        }
        return values
    }

    struct Size: CustomStringConvertible, Sendable {
        let name: String
        let width, height: Int
        let scale: Float
        let route: DyeCloudPrint.Strips.Route?
        var window: (x: Int, y: Int, fullLongSide: Int)?

        var description: String { name }
    }

    static let sizes: [Size] = [
        Size(name: "native 601x301", width: 601, height: 301, scale: 1, route: .native),
        Size(name: "native 16301x23, radius 8", width: 16301, height: 23, scale: 1, route: .native),
        Size(name: "output tile 411x287 at 1/2", width: 411, height: 287, scale: 0.5, route: .outputTile),
        Size(name: "output tile 509x333 at 0.37", width: 509, height: 333, scale: 0.37, route: .outputTile),
        Size(name: "output tile 8151x41 at 1/2, radius 8", width: 8151, height: 41, scale: 0.5, route: .outputTile),
        Size(name: "fine reduce 2 163x111 at 1/5", width: 163, height: 111, scale: 0.2, route: .fineReduce(tile: 2)),
        Size(name: "fine reduce 2 149x99 fractional", width: 149, height: 99, scale: 0.207, route: .fineReduce(tile: 2)),
        Size(name: "fine reduce 1 101x73 fractional", width: 101, height: 73, scale: 0.119, route: .fineReduce(tile: 1)),
        Size(name: "fine reduce 1 97x67 at 1/10", width: 97, height: 67, scale: 0.1, route: .fineReduce(tile: 1)),
        Size(name: "fine reduce 1 31x23 at 1/100", width: 31, height: 23, scale: 0.01, route: .fineReduce(tile: 1)),
        Size(name: "fallback 11x9 at 1/140", width: 11, height: 9, scale: 1 / 140, route: nil),
        Size(name: "window native 129x97", width: 129, height: 97, scale: 1, route: nil, window: (2_011, 1_207, 7_008)),
        Size(name: "window general 61x47 radius 17", width: 61, height: 47, scale: 1, route: nil, window: (19_001, 9_003, 40_000)),
    ]

    @Test func fineReduceTrimsOnlyWholeEmptySIMDGroups() {
        for height in [1, 3, 64, 99, 301, 960] {
            for scale in [4, 5, 7, 8, 10, 15, 16, 29, 100] {
                for extra in [0, 1, height / 3, height / 2, height - 1] {
                    let fh = scale * height + extra
                    let tile = DyeCloudPrint.fineReduceTile(width: height, height: height, fw: fh, fh: fh)
                    var required = 0
                    for y in stride(from: 0, to: height, by: tile) {
                        let fine = DyeCloudPrint.stripFineRows(y, min(y + tile, height), fh: fh, height: height)
                        required = max(required, min(16, fine.bottom - fine.top))
                    }
                    for width in [16, 32, 64] {
                        let rows = DyeCloudPrint.fineReduceRows(tile: tile, height: height, fh: fh, simdWidth: width)
                        #expect(rows >= required && rows <= 16)
                        #expect((16 * rows).isMultiple(of: width))
                    }
                }
            }
        }
        #expect(DyeCloudPrint.fineReduceRows(tile: 2, height: 960, fh: 4_672, simdWidth: 32) == 12)
        #expect(DyeCloudPrint.fineReduceRows(tile: 2, height: 100, fh: 500, simdWidth: 32) == 10)
    }

    static let variants: [(grain: Float, dyes: DyeStorage, effects: Bool)] = {
        var all: [(grain: Float, dyes: DyeStorage, effects: Bool)] = []
        for grain: Float in [1, 2] { for dyes in [DyeStorage.half, .float32] { for effects in [false, true] { all.append((grain, dyes, effects)) } } }
        return all
    }()

    @Test(.enabled(if: Self.hasStocks), arguments: sizes)
    func stripGrainPrintsThePerTileBits(size: Size) throws {
        let gpu = try GPU()
        _ = try gpu.filmPipelines().cloudStrips.kernels()
        let picture = try frame(gpu, size.width, size.height, scale: size.scale)
        let window = try size.window.map {
            try FilmGrainWindow(x: $0.x, y: $0.y, width: size.width, height: size.height, fullLongSide: $0.fullLongSide)
        }
        for id in Self.structural + [Self.plain] {
            let stock = try stock(id)
            #expect((stock.structuralGrain != nil) == (id != Self.plain))
            let renderer = try FilmRenderer(gpu: gpu, stock: stock)
            for (index, variant) in Self.variants.enumerated() {
                let settings = DevelopSettings(grain: variant.grain, grainSeed: 0x5eed_0000 &+ UInt32(index * 7_919),
                                               halation: variant.effects, sharpen: variant.effects)
                let label = "\(id) \(size) grain \(variant.grain) \(variant.dyes) effects \(variant.effects)"
                let perTile = try renderer.render(picture, settings: settings, presence: nil, grainWindow: window, dyes: variant.dyes)
                try #require(perTile.image.texture.width == size.width && perTile.image.texture.height == size.height,
                             "\(label) per tile")
                try #require(perTile.image.texture.pixelFormat == .rgba16Float)
                let expected = bits(perTile.image.texture)
                let strips = DyeCloudPrint.Strips()
                let stripped = try renderer.render(picture, settings: settings, presence: nil, grainWindow: window, dyes: variant.dyes,
                                                   grainStrips: strips)
                let route = id == Self.plain ? nil : size.route
                #expect(strips.route == route, "\(label): route \(String(describing: strips.route))")
                try #require(stripped.image.texture.width == size.width && stripped.image.texture.height == size.height,
                             "\(label) strips")
                try #require(stripped.image.texture.pixelFormat == .rgba16Float)
                let actual = bits(stripped.image.texture)
                #expect(actual == expected, "\(label)")
                if route == nil {
                    #expect(strips.textures.isEmpty, "\(label): strips held where the per-tile kernels ran")
                } else {
                    let summed = route == .outputTile
                    let fine = strips.textures.map(\.width)
                    #expect(Set(fine).count == 1 && fine.first! >= size.width)
                    let bytes = strips.textures.reduce(0) {
                        $0 + $1.width * $1.height * ($1.texture.pixelFormat == .rgba32Float ? 16 : 8)
                    }
                    #expect(bytes == fine.first! * DyeCloudPrint.Strips.bytesPerFineColumn(summed: summed), "\(label)")
                }
            }
        }
    }

    @Test(.enabled(if: Self.hasStocks)) func onlyAPreviewHoldsStrips() throws {
        let gpu = try GPU()
        let renderer = try FilmRenderer(gpu: gpu, stock: try stock("kodak-portra-400"))
        let settings = DevelopSettings(grain: 1, grainSeed: 42, halation: true, sharpen: true)
        let picture = try frame(gpu, 509, 333, scale: 0.37)
        let develop = bits(try renderer.render(picture, settings: settings).image.texture)
        let first = DyeCloudPrint.Strips()
        let firstBits = bits(try renderer.render(picture, settings: settings, presence: nil, grainStrips: first).image.texture)
        #expect(first.route == nil && first.textures.isEmpty)
        #expect(firstBits == develop)
        _ = try gpu.filmPipelines().cloudStrips.kernels()
        let later = DyeCloudPrint.Strips()
        #expect(bits(try renderer.render(picture, settings: settings, presence: nil, grainStrips: later).image.texture) == develop)
        #expect(later.route == .outputTile)
        #expect(bits(try renderer.render(picture, settings: settings, mayHoldGrainStrips: true).image.texture) == develop)

        let strips = DyeCloudPrint.Strips()
        _ = try renderer.render(try frame(gpu, 509, 333, scale: 0.37), settings: settings, inPlace: true, presence: nil,
                                grainStrips: strips)
        #expect(strips.route == nil && strips.textures.isEmpty)

        let windowed = DyeCloudPrint.Strips()
        let window = try FilmGrainWindow(x: 100, y: 80, width: 509, height: 333, fullLongSide: 1_376)
        _ = try renderer.render(picture, settings: settings, presence: nil, grainWindow: window, grainStrips: windowed)
        #expect(windowed.route == nil && windowed.textures.isEmpty)

        gpu.texturePool.keepsIdleTextures = false
        let developing = DyeCloudPrint.Strips()
        let during = try renderer.render(picture, settings: settings, presence: nil, grainStrips: developing)
        #expect(developing.route == nil && developing.textures.isEmpty)
        #expect(bits(during.image.texture) == develop)
        gpu.texturePool.keepsIdleTextures = true

        let keepsNothing = try GPU(maxIdlePoolBytes: 0)
        _ = try keepsNothing.filmPipelines().cloudStrips.kernels()
        let lean = try FilmRenderer(gpu: keepsNothing, stock: try stock("kodak-portra-400"))
        let unkept = DyeCloudPrint.Strips()
        let leanBits = bits(try lean.render(try frame(keepsNothing, 509, 333, scale: 0.37), settings: settings, presence: nil,
                                            grainStrips: unkept).image.texture)
        #expect(unkept.route == nil && unkept.textures.isEmpty)
        #expect(leanBits == develop)
    }

    @Test(.enabled(if: Self.hasStocks)) func stripsComeBackToThePoolAtEverySize() throws {
        let gpu = try GPU()
        _ = try gpu.filmPipelines().cloudStrips.kernels()
        let renderer = try FilmRenderer(gpu: gpu, stock: try stock("kodak-portra-400"))
        let settings = DevelopSettings(grain: 1, grainSeed: 7, halation: true, sharpen: true)
        let pictures = try [(2_400, 1_600), (1_200, 800), (801, 534), (427, 285), (160, 107)].map { width, height in
            try frame(gpu, width, height, scale: Float(width) / 2_400)
        }
        var routes: [DyeCloudPrint.Strips.Route?] = [], widths: Set<Int> = []
        for picture in pictures {
            let strips = DyeCloudPrint.Strips()
            _ = try renderer.render(picture, settings: settings, presence: nil, grainStrips: strips)
            routes.append(strips.route)
            widths.formUnion(strips.textures.map(\.width))
        }
        #expect(routes == [.native, .outputTile, .outputTile, .fineReduce(tile: 2), .fineReduce(tile: 1)])
        #expect(widths == [2_400])
        let allocated = gpu.texturePool.allocationCount
        for picture in pictures + pictures.reversed() {
            _ = try renderer.render(picture, settings: settings, presence: nil, grainStrips: DyeCloudPrint.Strips())
        }
        #expect(gpu.texturePool.allocationCount == allocated)
    }

    @Test(.enabled(if: Self.hasStocks), arguments: sizes)
    func aDevelopLanesStripsPrintThePerTileBits(size: Size) throws {
        let gpu = try GPU(maxIdlePoolBytes: 0)
        let lane = FilmGrainStrips(gpu: gpu)
        let window = try size.window.map {
            try FilmGrainWindow(x: $0.x, y: $0.y, width: size.width, height: size.height, fullLongSide: $0.fullLongSide)
        }
        for id in Self.structural + [Self.plain] {
            let stock = try stock(id)
            let renderer = try FilmRenderer(gpu: gpu, stock: stock)
            for (index, variant) in Self.variants.enumerated() {
                let settings = DevelopSettings(grain: variant.grain, grainSeed: 0x5eed_0000 &+ UInt32(index * 7_919),
                                               halation: variant.effects, sharpen: variant.effects)
                let label = "\(id) \(size) grain \(variant.grain) \(variant.dyes) effects \(variant.effects)"
                func develop(_ strips: FilmGrainStrips?) throws -> [UInt16] {
                    let scene = try frame(gpu, size.width, size.height, scale: size.scale)
                    let spare = PooledTexture(unpooled: try GPU.makeTexture(
                        device: gpu.device, width: size.width, height: size.height, usage: [.shaderRead, .shaderWrite],
                        pixelFormat: variant.dyes.pixelFormat))
                    let rendered = try renderer.render(scene, settings: settings, inPlace: true, densities: spare, grainWindow: window,
                                                       dyes: variant.dyes, grainStrips: strips)
                    #expect(rendered.image === scene.image, "\(label): not in place")
                    return bits(rendered.image.texture)
                }
                let expected = try develop(nil)
                let actual = try develop(lane)
                let route = id == Self.plain ? nil : size.route
                #expect(lane.lastStripRoute == route, "\(label): route \(String(describing: lane.lastStripRoute))")
                let differing = zip(expected, actual).filter { $0 != $1 }.count
                #expect(differing == 0, "\(label): \(differing) of \(expected.count) half floats differ")
                let planned = window == nil
                    ? FilmRenderer.grainStripBytes(stock: stock, settings: settings, width: size.width, height: size.height,
                                                   scale: size.scale, device: gpu.device) : nil
                #expect((planned != nil) == (route != nil), "\(label): planned \(String(describing: planned))")
                #expect(lane.heldBytes == (planned ?? 0), "\(label): holds \(lane.heldBytes), planned \(String(describing: planned))")
            }
        }
        lane.release()
        #expect(lane.heldBytes == 0)
    }

    @Test(.enabled(if: Self.hasStocks)) func aDevelopLaneKeepsItsStripsAcrossFrames() throws {
        let gpu = try GPU(maxIdlePoolBytes: 0)
        let lane = FilmGrainStrips(gpu: gpu)
        let stock = try stock("kodak-portra-400")
        let renderer = try FilmRenderer(gpu: gpu, stock: stock)
        let settings = DevelopSettings(grain: 1, grainSeed: 3, halation: true, sharpen: true)
        func develop(_ width: Int, _ height: Int, scale: Float, settings: DevelopSettings = settings) throws {
            _ = try renderer.render(try frame(gpu, width, height, scale: scale), settings: settings, inPlace: true, grainStrips: lane)
        }
        func planned(_ width: Int, _ height: Int, scale: Float) -> Int? {
            FilmRenderer.grainStripBytes(stock: stock, settings: settings, width: width, height: height, scale: scale, device: gpu.device)
        }
        for _ in 0..<3 { try develop(601, 301, scale: 1) }
        #expect(lane.texturesMade == 2 && lane.lastStripRoute == .native)
        #expect(lane.heldBytes == planned(601, 301, scale: 1) && lane.heldBytes > 0)
        for _ in 0..<2 { try develop(411, 287, scale: 0.5) }
        #expect(lane.texturesMade == 6 && lane.lastStripRoute == .outputTile)
        #expect(lane.heldBytes == planned(411, 287, scale: 0.5))
        try develop(601, 301, scale: 1, settings: DevelopSettings(grain: 0, halation: true))
        #expect(lane.heldBytes == 0 && lane.lastStripRoute == nil)
        try develop(601, 301, scale: 1)
        #expect(lane.heldBytes == planned(601, 301, scale: 1) && lane.texturesMade == 8)
        let window = try FilmGrainWindow(x: 4311, y: 2034, width: 512, height: 512, fullLongSide: 9504)
        let windowed = try renderer.render(try frame(gpu, 512, 512, scale: 1), settings: settings, inPlace: true, grainWindow: window,
                                           grainStrips: lane)
        #expect(lane.heldBytes == 0 && lane.lastStripRoute == nil)
        let perTile = try renderer.render(try frame(gpu, 512, 512, scale: 1), settings: settings, inPlace: true, grainWindow: window)
        #expect(bits(windowed.image.texture) == bits(perTile.image.texture))
        let flat = try frame(gpu, 512, 512, scale: 1)
        func scratch(_ strips: DyeCloudPrint.Strips?) throws -> Int {
            let target = try gpu.makeTexture(width: 512, height: 512)
            let cb = try #require(gpu.queue.makeCommandBuffer())
            let bytes = try DyeCloudPrint.encode(
                gpu: gpu, frame: flat, stock: stock, settings: .init(grain: 1), densities: flat.texture, output: target,
                lut: stock.print.makeTexture(device: gpu.device), params: PrintParams(offset: .zero, lutSize: stock.print.size),
                tone: nil, presence: .bypass, window: window, strips: strips, into: cb)
            cb.commit()
            cb.waitUntilCompleted()
            return bytes
        }
        let unheld = try scratch(nil)
        #expect(try scratch(DyeCloudPrint.Strips(holding: lane)) == unheld)
        #expect(unheld > 0 && unheld <= Int(1.27 * 1_048_576) && lane.heldBytes == 0)
        try develop(601, 301, scale: 1)
        #expect(lane.heldBytes > 0)
        lane.release()
        #expect(lane.heldBytes == 0)
    }

    @Test(.enabled(if: Self.hasStocks)) func aPreviewHoldsTheStripsItsPoolsCapHolds() throws {
        let stock = try stock("kodak-portra-400")
        let settings = DevelopSettings(grain: 1, grainSeed: 42, halation: true, sharpen: true)
        let plan = try #require(DyeCloudPrint.stripPlan(stock: stock, settings: settings, width: 601, height: 301, scale: 1,
                                                        picture: nil, window: nil))
        #expect(plan.route == .native && plan.bytes < 601 * DyeCloudPrint.Strips.bytesPerFineColumn(summed: true))
        var printed: [[UInt16]] = []
        for (cap, holds) in [(plan.bytes, true), (plan.bytes - 1, false)] {
            let gpu = try GPU(maxIdlePoolBytes: cap)
            _ = try gpu.filmPipelines().cloudStrips.kernels()
            let renderer = try FilmRenderer(gpu: gpu, stock: stock)
            let strips = DyeCloudPrint.Strips()
            let rendered = try renderer.render(try frame(gpu, 601, 301, scale: 1), settings: settings, presence: nil, grainStrips: strips)
            printed.append(bits(rendered.image.texture))
            #expect(strips.route == (holds ? .native : nil), "cap \(cap): route \(String(describing: strips.route))")
        }
        #expect(printed[0] == printed[1])
    }

    @Test(.enabled(if: Self.hasStocks)) func aLanesRouteIsItsLastRendersOwn() throws {
        let gpu = try GPU(maxIdlePoolBytes: 0)
        let lane = FilmGrainStrips(gpu: gpu)
        let renderer = try FilmRenderer(gpu: gpu, stock: try stock("kodak-portra-400"))
        let settings = DevelopSettings(grain: 1, grainSeed: 3, halation: true, sharpen: true)
        let waiting = DyeCloudPrint.Strips(holding: lane)
        _ = try renderer.render(try frame(gpu, 601, 301, scale: 1), settings: settings, inPlace: true, grainStrips: lane)
        #expect(lane.lastRenderTookStrips && lane.lastStripRoute == .native)
        _ = try renderer.render(try frame(gpu, 601, 301, scale: 1), settings: DevelopSettings(grain: 0, halation: true), inPlace: true,
                                presence: nil, grainStrips: waiting)
        #expect(!lane.lastRenderTookStrips && lane.lastStripRoute == nil)
        #expect(lane.heldBytes == 0)
    }
}

import Foundation
import Metal
import Testing

@testable import ArgentCore

/// The strip grain (`DyeCloudPrint.Strips`), which interactive previews take from the texture pool (`FilmRenderer.render`'s
/// `mayHoldGrainStrips`) and a develop from its lane's set (`grainStrips`, `FilmGrainStrips`), prints the bits the per-tile kernels
/// print: whole frames rendered both ways on real baked stocks, at sizes that take each strip kernel (native, the 8-pixel output
/// tile, the fine-reduce tile sides 2 and 1) and each fallback to the per-tile kernels (a picture reduced past a band's rows, and a
/// grain window, whose kernel radius takes the general brick kernel), at odd sizes, grain 1 and 2, half-float and 32-bit dye
/// amounts, with and without halation and sharpening, compared bit for bit; a develop's in place over the scene, with a spare
/// density texture. And a preview's pool strips are held only where the pool would keep them, never in place or in a window.
@Suite(.serialized) struct GrainStripExactnessTests {
    private static let structural = ["kodak-portra-400", "cinestill-800t", "kodak-gold-200"]
    /// A stock with no structural grain: its renders take the print pass, with or without strips allowed.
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

    /// A frame `width` by `height` standing for a develop `1 / scale` times its size: a ramp of light over six stops with colour, a
    /// fine pattern and a few clipped and black pixels, so the print reads its whole table.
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

    /// The render's every bit, `rgba16Float`.
    private func bits(_ texture: MTLTexture) -> [UInt16] {
        var values = [UInt16](repeating: 0, count: texture.width * texture.height * 4)
        values.withUnsafeMutableBytes {
            texture.getBytes($0.baseAddress!, bytesPerRow: texture.width * 8,
                             from: MTLRegionMake2D(0, 0, texture.width, texture.height), mipmapLevel: 0)
        }
        return values
    }

    /// A size, the develop it stands for and the strip kernel it takes, `nil` for the per-tile kernels.
    struct Size: CustomStringConvertible, Sendable {
        let name: String
        let width, height: Int
        let scale: Float
        let route: DyeCloudPrint.Strips.Route?
        /// A grain window's origin and full long side: the frame is that window of the film plane.
        var window: (x: Int, y: Int, fullLongSide: Int)?

        var description: String { name }
    }

    static let sizes: [Size] = [
        // Native, three bands, two of the horizontal kernel's spans; and a frame whose clouds take the strips' largest radius, 8.
        Size(name: "native 601x301", width: 601, height: 301, scale: 1, route: .native),
        Size(name: "native 16301x23, radius 8", width: 16301, height: 23, scale: 1, route: .native),
        // The 8-pixel output tile at a whole and a fractional reduction, and at radius 8 on a fine grid 16,302 wide.
        Size(name: "output tile 411x287 at 1/2", width: 411, height: 287, scale: 0.5, route: .outputTile),
        Size(name: "output tile 509x333 at 0.37", width: 509, height: 333, scale: 0.37, route: .outputTile),
        Size(name: "output tile 8151x41 at 1/2, radius 8", width: 8151, height: 41, scale: 0.5, route: .outputTile),
        // The fine reduce, tile side 2 and 1, and side 1 where a band is a single output row.
        Size(name: "fine reduce 2 163x111 at 1/5", width: 163, height: 111, scale: 0.2, route: .fineReduce(tile: 2)),
        Size(name: "fine reduce 2 149x99 fractional", width: 149, height: 99, scale: 0.207, route: .fineReduce(tile: 2)),
        Size(name: "fine reduce 1 101x73 fractional", width: 101, height: 73, scale: 0.119, route: .fineReduce(tile: 1)),
        Size(name: "fine reduce 1 97x67 at 1/10", width: 97, height: 67, scale: 0.1, route: .fineReduce(tile: 1)),
        Size(name: "fine reduce 1 31x23 at 1/100", width: 31, height: 23, scale: 0.01, route: .fineReduce(tile: 1)),
        // A picture so reduced that one output row's fine cells take more rows than a band has: the per-tile fine reduce.
        Size(name: "fallback 11x9 at 1/140", width: 11, height: 9, scale: 1 / 140, route: nil),
        // Grain windows, which hold no strips: a native one, and one whose radius, 17, takes the general brick kernel.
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

    /// Each variant of the settings and the dye storage a size is rendered with.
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
                    // The strips are as wide as the fine grid and as tall at every size.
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

    /// The public route a preview takes prints the same bits, by the per-tile kernels until the strip kernels have compiled in the
    /// background and by strips after. Strips from the pool are never held in place, in a grain window, while the pool keeps nothing
    /// idle, as during a develop, nor on a GPU whose pool keeps nothing, as a develop's, a merge planner's and an off-window preview's:
    /// a develop's renders take theirs from the lane's set (`aDevelopLanesStripsPrintThePerTileBits`).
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

    /// A preview session's strips are the same few textures at every size of a frame: once each size has been rendered, rendering
    /// them again takes every strip back from the pool and allocates nothing.
    @Test(.enabled(if: Self.hasStocks)) func stripsComeBackToThePoolAtEverySize() throws {
        let gpu = try GPU()
        _ = try gpu.filmPipelines().cloudStrips.kernels()
        let renderer = try FilmRenderer(gpu: gpu, stock: try stock("kodak-portra-400"))
        let settings = DevelopSettings(grain: 1, grainSeed: 7, halation: true, sharpen: true)
        // One develop 2,400 by 1,600 seen at its own size, and reduced through each strip kernel.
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

    /// A develop's renders print the per-tile kernels' bits from its lane's set (`FilmGrainStrips`): in place over the scene, with a
    /// spare texture of the frame's size for the densities, as a develop gives the lens stage's, in half floats and in 32-bit floats,
    /// at every size, on a GPU whose pool keeps nothing idle, as a develop's. The set holds the strips of the route the size takes,
    /// exactly the bytes `FilmRenderer.grainStripBytes` plans for the frame, and nothing where the per-tile kernels run: a stock
    /// without structural grain, a picture reduced past a band's rows, a grain window.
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
                /// A develop's render of a fresh scene, in place, its densities in a spare texture: its every bit.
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

    /// A develop lane keeps its strips from one frame to the next, making them once for frames of one size; a frame of another
    /// size lets them go before it makes its own, a frame that takes none lets them all go, and so does `release()`. A grain window's
    /// brick, which a banded develop renders, holds no strips and its print's scratch is the per-tile kernels' (the brick pair at
    /// most, `twoBandBrickStaysWithinNativeMemoryBudget`), with a lane's set given or not.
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
        // A picture at half its develop's size: the output tile's strips, as wide as the develop, made once for its frames.
        for _ in 0..<2 { try develop(411, 287, scale: 0.5) }
        #expect(lane.texturesMade == 6 && lane.lastStripRoute == .outputTile)
        #expect(lane.heldBytes == planned(411, 287, scale: 0.5))
        // A frame without grain lets them go, and a grain window takes none.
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
        // The windowed print's scratch, encoded as a render does, with the lane's set and without.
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

    /// A preview holds pool strips where the pool's cap holds the strips its render takes: a native picture's half-float pair, though
    /// the cap is smaller than that pair and the float pair a reduced picture takes besides, and not where the cap is a byte smaller.
    /// The same bits either way.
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

    /// A lane's set reports the route of the render that last held it. A render given the set while another holds it, which then takes
    /// no strips, reports none, though the other printed from strips after it was given the set.
    @Test(.enabled(if: Self.hasStocks)) func aLanesRouteIsItsLastRendersOwn() throws {
        let gpu = try GPU(maxIdlePoolBytes: 0)
        let lane = FilmGrainStrips(gpu: gpu)
        let renderer = try FilmRenderer(gpu: gpu, stock: try stock("kodak-portra-400"))
        let settings = DevelopSettings(grain: 1, grainSeed: 3, halation: true, sharpen: true)
        // Given the set first, as a render waiting for it is, and run after the render holding it.
        let waiting = DyeCloudPrint.Strips(holding: lane)
        _ = try renderer.render(try frame(gpu, 601, 301, scale: 1), settings: settings, inPlace: true, grainStrips: lane)
        #expect(lane.lastRenderTookStrips && lane.lastStripRoute == .native)
        _ = try renderer.render(try frame(gpu, 601, 301, scale: 1), settings: DevelopSettings(grain: 0, halation: true), inPlace: true,
                                presence: nil, grainStrips: waiting)
        #expect(!lane.lastRenderTookStrips && lane.lastStripRoute == nil)
        #expect(lane.heldBytes == 0)
    }
}

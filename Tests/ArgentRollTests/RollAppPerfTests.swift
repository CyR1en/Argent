import ArgentCore
import CoreGraphics
import CoreImage
import CryptoKit
import Foundation
import Metal
import Testing
@testable import ArgentRoll

@Suite(.serialized) struct RollAppPerfTests {
    private static let enabled = ProcessInfo.processInfo.environment["ARGENT_PERF_BENCH"] == "1"
    private static let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
    private static let stocksDir = root.appendingPathComponent("build/stocks")
    private static let samplesDir = root.appendingPathComponent("samples")
    private static let irGalleryDir = root.appendingPathComponent("references/corpus/imaging-resource-a7iv-gallery")
    private static let photoBlogDir = root.appendingPathComponent("references/corpus/photographyblog-a7iv")

    private static func ms(_ duration: Duration) -> Double {
        let c = duration.components
        return Double(c.seconds) * 1_000.0 + Double(c.attoseconds) * 1e-15
    }

    private static func bench(_ name: String, warmup: Int = 1, iterations: Int = 5, _ body: () throws -> Void) rethrows {
        for _ in 0..<warmup { try body() }
        var times: [Double] = []
        times.reserveCapacity(iterations)
        let clock = ContinuousClock()
        for _ in 0..<iterations {
            let start = clock.now
            try body()
            times.append(ms(clock.now - start))
        }
        times.sort()
        let median = times[times.count / 2]
        let minVal = times.first ?? 0
        print(String(format: "PERF | %-46s | median %8.2f ms | min %8.2f ms", (name as NSString).utf8String!, median, minVal))
    }

    private static func benchAsync(_ name: String, warmup: Int = 1, iterations: Int = 5, _ body: () async throws -> Void) async rethrows {
        for _ in 0..<warmup { try await body() }
        var times: [Double] = []
        times.reserveCapacity(iterations)
        let clock = ContinuousClock()
        for _ in 0..<iterations {
            let start = clock.now
            try await body()
            times.append(ms(clock.now - start))
        }
        times.sort()
        let median = times[times.count / 2]
        let minVal = times.first ?? 0
        print(String(format: "PERF | %-46s | median %8.2f ms | min %8.2f ms", (name as NSString).utf8String!, median, minVal))
    }

    private static func syntheticFrame(_ gpu: GPU, width: Int, height: Int) throws -> LinearFrame {
        let tex = try gpu.texturePool.acquire(width: width, height: height)
        var pixels = [Float16](repeating: 0, count: width * height * 4)
        for y in 0..<height {
            let fy = Float16(Float(y) / Float(max(1, height - 1)) * 0.8 + 0.05)
            for x in 0..<width {
                let i = (y * width + x) * 4
                pixels[i] = Float16(Float(x) / Float(max(1, width - 1)) * 0.9 + 0.05)
                pixels[i + 1] = fy
                pixels[i + 2] = Float16(0.18)
                pixels[i + 3] = Float16(1.0)
            }
        }
        pixels.withUnsafeBytes {
            tex.texture.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0,
                                withBytes: $0.baseAddress!, bytesPerRow: width * 8)
        }
        return LinearFrame(image: tex, decoderVersion: "8", scale: 0.137)
    }

    @Test(.enabled(if: RollAppPerfTests.enabled))
    func benchmarkAll() async throws {
        let fm = FileManager.default
        guard fm.fileExists(atPath: Self.stocksDir.path),
              fm.fileExists(atPath: Self.samplesDir.path),
              fm.fileExists(atPath: Self.irGalleryDir.path),
              fm.fileExists(atPath: Self.photoBlogDir.path) else {
            Issue.record("Missing symlinked benchmark assets")
            return
        }

        print("=== AGENT 5 BENCHMARK SUITE ===")

        // 1. StockLibrary.load (15 baked stocks)
        var loadedStocks: [Stock] = []
        Self.bench("StockLibrary.load (15 baked stocks)", warmup: 1, iterations: 5) {
            loadedStocks = StockLibrary.load(from: Self.stocksDir).stocks
        }
        #expect(loadedStocks.count == 15)

        // 2. Stock.digest x15
        Self.bench("Stock.digest x15", warmup: 1, iterations: 5) {
            let digests = loadedStocks.map(\.digest)
            #expect(digests.count == 15)
        }

        // 3. FilmPreviews.init (prepareStocks x15)
        try Self.bench("FilmPreviews.init (15 baked stocks)", warmup: 1, iterations: 3) {
            _ = try FilmPreviews(stocks: loadedStocks)
        }

        // 4. RollScanner.scan (IR gallery 42 ARWs)
        var irRoll = Roll(folder: Self.irGalleryDir, frames: [])
        await Self.benchAsync("RollScanner.scan (IR gallery 42 ARWs)", warmup: 1, iterations: 7) {
            irRoll = await RollScanner.scan(Self.irGalleryDir)
        }
        #expect(irRoll.frames.count == 42)

        // 5. SourceDigests.read (49 MB Lossless L & 73 MB Uncompressed) + warm known x1000
        let sample49 = Self.samplesDir.appendingPathComponent("ILCE-7M4_DSC06674_FullFrame-LossLess-Compressed-Large.ARW")
        let sample73 = Self.samplesDir.appendingPathComponent("ILCE-7M4_DSC06673_FullFrame-Raw-Uncompressed.ARW")
        try Self.bench("SourceDigests.read (49 MB ARW)", warmup: 1, iterations: 5) {
            _ = try SourceDigests.read(sample49)
        }
        try Self.bench("SourceDigests.read (73 MB ARW)", warmup: 1, iterations: 5) {
            _ = try SourceDigests.read(sample73)
        }
        let digests = SourceDigests(settle: 0)
        _ = try digests.digest(of: sample49)
        Self.bench("SourceDigests.known x1000", warmup: 1, iterations: 5) {
            for _ in 0..<1000 { _ = digests.known(sample49) }
        }

        // 6. LinearDiskCache store x14 & load x14 (960x640)
        let gpu = try GPU()
        let linearFrame = try Self.syntheticFrame(gpu, width: 960, height: 640)
        let diskDir = try temporaryFolder()
        defer { try? fm.removeItem(at: diskDir) }
        let disk = LinearDiskCache(folder: diskDir)
        let keys = (0..<14).map { "bench-key-\($0)" }
        Self.bench("LinearDiskCache store+flush x14 (960x640)", warmup: 1, iterations: 5) {
            for k in keys { disk.store(linearFrame, key: k) }
            disk.flush()
        }
        Self.bench("LinearDiskCache store enqueue x14 (960x640)", warmup: 1, iterations: 5) {
            for k in keys { disk.store(linearFrame, key: k) }
        }
        disk.flush()
        Self.bench("LinearDiskCache load x14 (960x640)", warmup: 1, iterations: 7) {
            for k in keys {
                let loaded = disk.load(k, pool: gpu.texturePool)
                #expect(loaded != nil)
            }
        }

        // 7. FilmPreviews.displayImage (480, 960, 2190, 4912; clip vs current)
        let resize = try AreaResize(gpu: gpu)
        let tex960 = try Self.syntheticFrame(gpu, width: 960, height: 640)
        let tex2190 = try Self.syntheticFrame(gpu, width: 2190, height: 1460)
        let tex4912 = try Self.syntheticFrame(gpu, width: 4912, height: 3275)
        try Self.bench("displayImage 960->480 (current gamut)", warmup: 2, iterations: 10) {
            _ = try FilmPreviews.displayImage(tex960.texture, space: .displayP3, gamut: .current, maxPixelSize: 480,
                                              gpu: gpu, resize: resize, context: gpu.ciContext, ownsTexture: false)
        }
        try Self.bench("displayImage 960->960 (current gamut)", warmup: 2, iterations: 10) {
            _ = try FilmPreviews.displayImage(tex960.texture, space: .displayP3, gamut: .current, maxPixelSize: 960,
                                              gpu: gpu, resize: resize, context: gpu.ciContext, ownsTexture: false)
        }
        try Self.bench("displayImage 2190->2190 (current gamut)", warmup: 2, iterations: 10) {
            _ = try FilmPreviews.displayImage(tex2190.texture, space: .displayP3, gamut: .current, maxPixelSize: 2190,
                                              gpu: gpu, resize: resize, context: gpu.ciContext, ownsTexture: false)
        }
        try Self.bench("displayImage 4912->4912 (current gamut)", warmup: 2, iterations: 5) {
            _ = try FilmPreviews.displayImage(tex4912.texture, space: .displayP3, gamut: .current, maxPixelSize: 4912,
                                              gpu: gpu, resize: resize, context: gpu.ciContext, ownsTexture: false)
        }
        try Self.bench("displayImage 960->480 (clip gamut)", warmup: 2, iterations: 10) {
            _ = try FilmPreviews.displayImage(tex960.texture, space: .displayP3, gamut: .clip, maxPixelSize: 480,
                                              gpu: gpu, resize: resize, context: gpu.ciContext, ownsTexture: false)
        }
        try Self.bench("displayImage 2190->2190 (clip gamut)", warmup: 2, iterations: 10) {
            _ = try FilmPreviews.displayImage(tex2190.texture, space: .displayP3, gamut: .clip, maxPixelSize: 2190,
                                              gpu: gpu, resize: resize, context: gpu.ciContext, ownsTexture: false)
        }

        // 8. FilmPreviews 14-fr sheet (photographyblog-a7iv)
        let pbRoll = await RollScanner.scan(Self.photoBlogDir)
        #expect(pbRoll.frames.count == 14)
        let portraIndex = try #require(loadedStocks.firstIndex(where: { $0.id == "kodak-portra-400" }),
                                       "baked kodak-portra-400 is not present")
        let sheetSettings: DevelopSettings = {
            var s = DevelopSettings(grain: 1, halation: true, sharpen: true)
            s.outputGamut = .current
            return s
        }()

        // Cold decode+render (no disk cache, excluding init)
        let coldFilms = try FilmPreviews(stocks: loadedStocks)
        await Self.benchAsync("FilmPreviews 14-fr sheet (cold, no disk)", warmup: 0, iterations: 2) {
            coldFilms.removeAll()
            await withTaskGroup(of: CGImage?.self) { group in
                for frame in pbRoll.frames {
                    group.addTask {
                        await coldFilms.film(frame, stock: portraIndex, settings: sheetSettings, space: .displayP3, maxPixelSize: 480)
                    }
                }
                var count = 0
                for await img in group { if img != nil { count += 1 } }
                #expect(count == 14)
            }
        }

        // Cold decode+render WITH fresh disk cache & fresh digests (excluding init)
        let sheetCacheDir = try temporaryFolder()
        defer { try? fm.removeItem(at: sheetCacheDir) }
        let sheetDigests = SourceDigests(settle: 0)
        let sheetDisk = LinearDiskCache(folder: sheetCacheDir)
        let diskColdFilms = try FilmPreviews(stocks: loadedStocks, diskCache: sheetDisk, digests: sheetDigests)
        await Self.benchAsync("FilmPreviews 14-fr sheet (cold+disk write)", warmup: 0, iterations: 1) {
            await withTaskGroup(of: CGImage?.self) { group in
                for frame in pbRoll.frames {
                    group.addTask {
                        await diskColdFilms.film(frame, stock: portraIndex, settings: sheetSettings, space: .displayP3, maxPixelSize: 480)
                    }
                }
                var count = 0
                for await img in group { if img != nil { count += 1 } }
                #expect(count == 14)
            }
            sheetDisk.flush()
        }

        // Disk-warm decode+render (excluding init)
        let diskWarmFilms = try FilmPreviews(stocks: loadedStocks, diskCache: sheetDisk, digests: sheetDigests)
        await Self.benchAsync("FilmPreviews 14-fr sheet (disk-warm, 480px)", warmup: 1, iterations: 3) {
            diskWarmFilms.removeAll()
            await withTaskGroup(of: CGImage?.self) { group in
                for frame in pbRoll.frames {
                    group.addTask {
                        await diskWarmFilms.film(frame, stock: portraIndex, settings: sheetSettings, space: .displayP3, maxPixelSize: 480)
                    }
                }
                var count = 0
                for await img in group { if img != nil { count += 1 } }
                #expect(count == 14)
            }
        }

        // Memory-warm decodes + render (stock switch across 14 frames, 480px)
        let warmFilms = try FilmPreviews(stocks: loadedStocks, diskCache: sheetDisk, digests: sheetDigests)
        await withTaskGroup(of: Void.self) { group in
            for frame in pbRoll.frames {
                group.addTask { _ = await warmFilms.film(frame, stock: portraIndex, settings: sheetSettings, space: .displayP3, maxPixelSize: 480) }
            }
        }
        var switchExp: Float = 0.05
        await Self.benchAsync("FilmPreviews 14-fr sheet (mem-warm, 480px)", warmup: 1, iterations: 5) {
            switchExp += 0.01
            var mutSettings = sheetSettings
            mutSettings.printExposure = switchExp
            let s = mutSettings
            await withTaskGroup(of: CGImage?.self) { group in
                for frame in pbRoll.frames {
                    group.addTask {
                        await warmFilms.film(frame, stock: portraIndex, settings: s, space: .displayP3, maxPixelSize: 480)
                    }
                }
                var count = 0
                for await img in group { if img != nil { count += 1 } }
                #expect(count == 14)
            }
        }

        // 9. FilmPreviews.frameFilm interactive slider drag (20 steps @ 2190px)
        let sampleRoll = await RollScanner.scan(Self.samplesDir)
        let sampleFrame = try #require(sampleRoll.frames.first { $0.name.contains("Large") })
        _ = await warmFilms.frameFilm(sampleFrame, stock: portraIndex, settings: sheetSettings, space: .displayP3, pixels: 2190)
        var dragBase: Float = -0.5
        await Self.benchAsync("FilmPreviews.frameFilm drag x20 (2190px)", warmup: 1, iterations: 3) {
            for step in 0..<20 {
                dragBase += 0.01
                var s = sheetSettings
                s.printExposure = dragBase + Float(step) * 0.02
                let img = await warmFilms.frameFilm(sampleFrame, stock: portraIndex, settings: s, space: .displayP3, pixels: 2190)
                #expect(img != nil)
            }
        }

        // 10. RenderedImageCache churn (2000 slider updates with 200 existing entries)
        let smallImg = try FilmPreviews.displayImage(tex960.texture, space: .displayP3, gamut: .clip, maxPixelSize: 32,
                                                     gpu: gpu, resize: resize, context: gpu.ciContext)
        let cache = RenderedImageCache(byteLimit: 256 << 20)
        for i in 0..<200 {
            let k = RenderedImageKey.film("frame-\(i)|1:1:1:1:1|raw9|scene", stock: 0, stockID: "portra",
                                          settings: DevelopSettings(), space: .displayP3, pixels: 480)
            cache.store(smallImg, for: k)
        }
        var manualSettings = DevelopSettings()
        manualSettings.manual = try ManualRenderSettings(adjustments: ManualAdjustments(exposureEV: 0.5), referenceStops: 0)
        Self.bench("RenderedImageCache slider churn x2000", warmup: 1, iterations: 5) {
            for step in 0..<2000 {
                var s = manualSettings
                s.printExposure = Float(step) * 0.001
                let k = RenderedImageKey.film("frame-0|1:1:1:1:1|raw9|scene", stock: 0, stockID: "portra",
                                              settings: s, space: .displayP3, pixels: 2190, frameSized: true)
                let t = cache.beginRequest(for: k)
                cache.store(smallImg, for: k, ticket: t)
            }
        }

        // 11. ThumbnailLoader 14-fr thumbnails (cold + warm)
        await Self.benchAsync("ThumbnailLoader 14-fr sheet (cold)", warmup: 1, iterations: 5) {
            let loader = ThumbnailLoader()
            await withTaskGroup(of: CGImage?.self) { group in
                for frame in pbRoll.frames {
                    group.addTask { await loader.thumbnail(for: frame, maxPixelSize: 480) }
                }
                var count = 0
                for await img in group { if img != nil { count += 1 } }
                #expect(count == 14)
            }
        }
        let warmThumbLoader = ThumbnailLoader()
        for frame in pbRoll.frames { _ = await warmThumbLoader.thumbnail(for: frame, maxPixelSize: 480) }
        Self.bench("ThumbnailLoader cached x1400", warmup: 1, iterations: 5) {
            for _ in 0..<100 {
                for frame in pbRoll.frames { _ = warmThumbLoader.cached(frame, maxPixelSize: 480) }
            }
        }

        // 12. RollDeveloper.develop (5 sample frames to JPEG)
        let devOutDir = try temporaryFolder()
        defer { try? fm.removeItem(at: devOutDir) }
        let devLibDir = try temporaryFolder()
        defer { try? fm.removeItem(at: devLibDir) }
        let devDigests = SourceDigests(settle: 0)
        let developer = try RollDeveloper(stocks: loadedStocks, software: "Argent Bench", library: devLibDir, digests: devDigests)
        let portra = loadedStocks[portraIndex]
        let portraDigest = portra.digest
        let devJobs = sampleRoll.frames.map { frame in
            RollDeveloper.Job(frame: frame, recipe: Recipe(frame: frame, byteCount: RecipeStore.byteCount(of: frame.url),
                                                           stock: portra, stockDigest: portraDigest,
                                                           roll: RollControls(), own: FrameControls(),
                                                           grain: .natural, sharpen: true, outputGamut: .current))
        }
        await Self.benchAsync("RollDeveloper.develop 5 ARWs -> JPEG", warmup: 0, iterations: 2) {
            let out = devOutDir.appendingPathComponent(UUID().uuidString, isDirectory: true)
            let outcomes = await developer.develop(devJobs, to: out, output: OutputSettings(format: .jpeg))
            #expect(outcomes.allSatisfy { if case .developed = $0 { true } else { false } })
        }

        // 13. PreviewScoring (3 frames) & Cull.verdicts (1000 frames)
        let thumbs = await withTaskGroup(of: CGImage?.self) { group in
            for frame in pbRoll.frames.prefix(3) {
                group.addTask { await warmThumbLoader.thumbnail(for: frame, maxPixelSize: 512) }
            }
            var imgs: [CGImage] = []
            for await img in group { if let img { imgs.append(img) } }
            return imgs
        }
        if thumbs.count == 3 {
            try Self.bench("PreviewScoring.scores x3", warmup: 1, iterations: 3) {
                for img in thumbs { _ = try PreviewScoring.scores(of: img, orientation: .up) }
            }
        }
        let cullInputs: [CullInput] = (0..<1000).map { i in
            let fp = (0..<768).map { Float((i * 13 + $0) % 97) / 97.0 }
            let scores = PreviewScores(faceQuality: i % 3 == 0 ? 0.5 + Double(i % 10) * 0.04 : nil,
                                       aesthetics: 0.2 + Double(i % 7) * 0.1, featurePrint: fp)
            return CullInput(path: String(format: "DCIM/100MSDCF/DSC%05d.ARW", i),
                             captureDate: Date(timeIntervalSince1970: 1_700_000_000 + Double(i / 5) * 2.0 + Double(i % 5) * 0.1),
                             scores: scores)
        }
        Self.bench("Cull.verdicts (1000 frames)", warmup: 1, iterations: 5) {
            let v = Cull.verdicts(cullInputs)
            #expect(v.count == 1000)
        }

        // 14. Recipe encode/decode x500
        let sampleRecipe = devJobs[0].recipe
        let encodedRecipe = try sampleRecipe.encoded()
        try Self.bench("Recipe encode+decode x500", warmup: 1, iterations: 5) {
            for _ in 0..<500 {
                let data = try sampleRecipe.encoded()
                let decoded = try Recipe.decodeStrict(data)
                #expect(decoded.stock.id == sampleRecipe.stock.id)
            }
        }
        _ = encodedRecipe
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["ARGENT_PERF_PROFILE"] == "1"))
    func profileBreakdowns() async throws {
        let clock = ContinuousClock()
        let stocks = StockLibrary.load(from: Self.stocksDir).stocks
        let portraIndex = try #require(stocks.firstIndex(where: { $0.id == "kodak-portra-400" }), "baked kodak-portra-400 is not present")
        let portra = stocks[portraIndex]
        let pbRoll = await RollScanner.scan(Self.photoBlogDir)
        let sampleRoll = await RollScanner.scan(Self.samplesDir)

        print("=== PROFILE 1: RollScanner.scan (42 ARWs) ===")
        do {
            var t0 = clock.now
            let files = RollScanner.rawFiles(in: Self.irGalleryDir)
            let enumMs = Self.ms(clock.now - t0)
            t0 = clock.now
            var infos: [(URL, ARWFrameInfo?)] = []
            for f in files { infos.append((f, try? ARWFrameInfo.read(from: f))) }
            let serialReadMs = Self.ms(clock.now - t0)
            t0 = clock.now
            let parInfos = Slots<(URL, ARWFrameInfo?)>(files.map { ($0, nil) })
            DispatchQueue.concurrentPerform(iterations: files.count) { i in
                parInfos.set(i, (files[i], try? ARWFrameInfo.read(from: files[i])))
            }
            let parReadMs = Self.ms(clock.now - t0)
            _ = parInfos.all
            t0 = clock.now
            let sorted = infos.compactMap { u, i in i.map { (u, $0) } }.sorted {
                RollScanner.capturedBefore($0.0, at: $0.1.captureDate, $1.0, at: $1.1.captureDate)
            }
            let sortMs = Self.ms(clock.now - t0)
            print(String(format: "enum=%.2f ms | serialRead=%.2f ms | parRead=%.2f ms | sort=%.2f ms (n=%d)", enumMs, serialReadMs, parReadMs, sortMs, sorted.count))
        }

        print("=== PROFILE 2: FilmPreviews.init breakdown (15 stocks) ===")
        do {
            var t0 = clock.now
            let digests = stocks.map(\.digest)
            let digMs = Self.ms(clock.now - t0)
            t0 = clock.now
            let gpu = try GPU(maxIdlePoolBytes: 64 << 20)
            _ = try gpu.shaderLibrary()
            let gpuMs = Self.ms(clock.now - t0)
            t0 = clock.now
            _ = try FilmRenderer(gpu: gpu, stock: stocks[0])
            let firstRendererMs = Self.ms(clock.now - t0)
            t0 = clock.now
            for s in stocks.dropFirst() { _ = try FilmRenderer(gpu: gpu, stock: s) }
            let restRenderersMs = Self.ms(clock.now - t0)
            print(String(format: "digests(15)=%.2f ms | gpu+shader=%.2f ms | firstRenderer=%.2f ms | rest14Serial=%.2f ms (d=%d)", digMs, gpuMs, firstRendererMs, restRenderersMs, digests.count))
        }

        print("=== PROFILE 3: Warm 14-fr sheet & 2190px frameFilm ===")
        do {
            let gpu = try GPU(maxIdlePoolBytes: 64 << 20)
            let renderer = try FilmRenderer(gpu: gpu, stock: portra)
            let resize = try AreaResize(gpu: gpu)
            let frame960 = try Self.syntheticFrame(gpu, width: 960, height: 640)
            let frame2190 = try Self.syntheticFrame(gpu, width: 2190, height: 1460)
            var s = DevelopSettings(grain: 1, halation: true, sharpen: true)
            s.outputGamut = .current
            // Warmup
            _ = try renderer.render(frame960, settings: s, reuseToneBase: true)
            _ = try renderer.render(frame2190, settings: s, reuseToneBase: true)

            var t0 = clock.now
            let r960 = try renderer.render(frame960, settings: s, reuseToneBase: true)
            let r960Ms = Self.ms(clock.now - t0)

            t0 = clock.now
            _ = try FilmPreviews.displayImage(r960.image.texture, space: .displayP3, gamut: s.outputGamut, maxPixelSize: 480,
                                              gpu: gpu, resize: resize, context: gpu.ciContext, ownsTexture: true)
            let d480Ms = Self.ms(clock.now - t0)

            t0 = clock.now
            let r2190 = try renderer.render(frame2190, settings: s, reuseToneBase: true)
            let r2190Ms = Self.ms(clock.now - t0)

            t0 = clock.now
            _ = try FilmPreviews.displayImage(r2190.image.texture, space: .displayP3, gamut: s.outputGamut, maxPixelSize: 2190,
                                              gpu: gpu, resize: resize, context: gpu.ciContext, ownsTexture: true)
            let d2190Ms = Self.ms(clock.now - t0)

            print(String(format: "960: render=%.2f ms (gpu=%.2f) + display480=%.2f ms | 2190: render=%.2f ms (gpu=%.2f) + display2190=%.2f ms",
                         r960Ms, r960.gpuSeconds * 1000, d480Ms, r2190Ms, r2190.gpuSeconds * 1000, d2190Ms))

            // Check stock without structural grain (e.g. argent-neutral or portra-160-natural)
            for st in stocks {
                let rr = try FilmRenderer(gpu: gpu, stock: st)
                _ = try rr.render(frame960, settings: s, reuseToneBase: true)
                let st0 = clock.now
                let out = try rr.render(frame960, settings: s, reuseToneBase: true)
                let elapsed = Self.ms(clock.now - st0)
                print(String(format: "  stock %-26s structuralGrain=%@ render960=%.2f ms (gpu=%.2f)",
                             (st.id as NSString).utf8String!, st.structuralGrain != nil ? "YES" : "no ", elapsed, out.gpuSeconds * 1000))
            }
        }

        print("=== PROFILE 4: displayImage step breakdown (480, 2190, 4912) ===")
        do {
            let gpu = try GPU(maxIdlePoolBytes: 64 << 20)
            let resize = try AreaResize(gpu: gpu)
            for (w, h, target) in [(960, 640, 480), (2190, 1460, 2190), (4912, 3275, 4912)] {
                let frame = try Self.syntheticFrame(gpu, width: w, height: h)
                // warmup
                _ = try FilmPreviews.displayImage(frame.texture, space: .displayP3, gamut: .current, maxPixelSize: target,
                                                  gpu: gpu, resize: resize, context: gpu.ciContext, ownsTexture: false)
                var t0 = clock.now
                let scale = Double(target) / Double(max(w, h))
                let resized = scale < 1 ? try resize.resized(frame.texture, scale: scale) : nil
                let resizeMs = Self.ms(clock.now - t0)

                t0 = clock.now
                let mapped = try gpu.mapOutputGamut(resized?.texture ?? frame.texture, into: .displayP3, gamut: .current, inPlace: resized != nil)
                let gamutMs = Self.ms(clock.now - t0)

                t0 = clock.now
                let ci = CIImage(mtlTexture: mapped?.texture ?? resized?.texture ?? frame.texture, options: [.colorSpace: gpu.workingColorSpace])!
                _ = gpu.ciContext.createCGImage(ci, from: ci.extent, format: .RGBA8, colorSpace: OutputSpace.displayP3.colorSpace, deferred: false)!
                let ciMs = Self.ms(clock.now - t0)
                withExtendedLifetime((resized, mapped)) {}
                print(String(format: "  %dx%d->%d: resize=%.2f ms | gamut=%.2f ms | ciContext=%.2f ms | sum=%.2f ms",
                             w, h, target, resizeMs, gamutMs, ciMs, resizeMs + gamutMs + ciMs))
            }
        }

        print("=== PROFILE 5: Cold 14-fr sheet timeline ===")
        do {
            let films = try FilmPreviews(stocks: stocks)
            let tStart = clock.now
            films.observeWork = { msg in
                let t = Self.ms(clock.now - tStart)
                print(String(format: "  [%7.1f ms] %s", t, (msg as NSString).utf8String!))
            }
            let s: DevelopSettings = {
                var x = DevelopSettings(grain: 1, halation: true, sharpen: true)
                x.outputGamut = .current
                return x
            }()
            await withTaskGroup(of: CGImage?.self) { group in
                for frame in pbRoll.frames {
                    group.addTask {
                        await films.film(frame, stock: portraIndex, settings: s, space: .displayP3, maxPixelSize: 480)
                    }
                }
                for await _ in group {}
            }
            print(String(format: "  TOTAL cold 14-fr: %.1f ms", Self.ms(clock.now - tStart)))
        }

        print("=== PROFILE 6: RollDeveloper 5 ARWs stage timeline ===")
        do {
            let devOutDir = try temporaryFolder()
            defer { try? FileManager.default.removeItem(at: devOutDir) }
            let devLibDir = try temporaryFolder()
            defer { try? FileManager.default.removeItem(at: devLibDir) }
            let devDigests = SourceDigests(settle: 0)
            let developer = try RollDeveloper(stocks: stocks, software: "Argent Bench", library: devLibDir, digests: devDigests)
            let tStart = clock.now
            developer.observeStage = { idx, stage, begin in
                let t = Self.ms(clock.now - tStart)
                let label = "\(stage.rawValue) \(begin ? "+" : "-")"
                print(String(format: "  [%7.1f ms] frame %d ", t, idx) + label)
            }
            let portraDigest = portra.digest
            let devJobs = sampleRoll.frames.map { frame in
                RollDeveloper.Job(frame: frame, recipe: Recipe(frame: frame, byteCount: RecipeStore.byteCount(of: frame.url),
                                                               stock: portra, stockDigest: portraDigest,
                                                               roll: RollControls(), own: FrameControls(),
                                                               grain: .natural, sharpen: true, outputGamut: .current))
            }
            _ = await developer.develop(devJobs, to: devOutDir, output: OutputSettings(format: .jpeg))
            print(String(format: "  TOTAL develop 5 ARWs: %.1f ms", Self.ms(clock.now - tStart)))
        }
    }

    // MARK: - Optimization Correctness Tests (always run)

    /// `FilmPreviews.displayImage` against the Core Image reference it was written as, `main`'s own `displayImage`, in every space and
    /// gamut, resized and not: the same code values, so a faster converter wired in behind it keeps the sheet's pictures to the bit.
    @Test func displayImageMatchesCoreImageReference() throws {
        let gpu = try GPU(maxIdlePoolBytes: 32 << 20)
        let resize = try AreaResize(gpu: gpu)
        let w = 96, h = 64
        let tex = try gpu.makeTexture(width: w, height: h)
        var px = [Float16](repeating: 1, count: w * h * 4)
        var state: UInt64 = 0x1234_5678_9ABC_DEF0
        func nextFloat(_ lo: Float, _ hi: Float) -> Float {
            state ^= state << 13; state ^= state >> 7; state ^= state << 17
            return lo + Float(state & 0xFFFF) / 65535.0 * (hi - lo)
        }
        for y in 0..<h {
            for x in 0..<w {
                let i = (y * w + x) * 4
                px[i] = Float16(nextFloat(-0.08, 1.35))
                px[i + 1] = Float16(nextFloat(-0.08, 1.35))
                px[i + 2] = Float16(nextFloat(-0.08, 1.35))
                px[i + 3] = 1
            }
        }
        px.withUnsafeBytes {
            tex.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: $0.baseAddress!, bytesPerRow: w * 8)
        }

        func referenceDisplay(_ texture: MTLTexture, space: OutputSpace, gamut: OutputGamut, maxPixelSize: Int) throws -> CGImage {
            let scale = Double(maxPixelSize) / Double(max(texture.width, texture.height))
            let resized = scale < 1 ? try resize.resized(texture, scale: scale) : nil
            let mapped = try gpu.mapOutputGamut(resized?.texture ?? texture, into: space, gamut: gamut, inPlace: resized != nil)
            let ci = try #require(CIImage(mtlTexture: mapped?.texture ?? resized?.texture ?? texture, options: [.colorSpace: gpu.workingColorSpace]))
            let cg = try #require(gpu.ciContext.createCGImage(ci, from: ci.extent, format: .RGBA8, colorSpace: space.colorSpace, deferred: false))
            withExtendedLifetime((resized, mapped)) {}
            return cg
        }

        func readRGB(_ img: CGImage) throws -> [UInt8] {
            let space = try #require(img.colorSpace)
            var out = [UInt8](repeating: 0, count: img.width * img.height * 4)
            let ok = out.withUnsafeMutableBytes { buf -> Bool in
                guard let ctx = CGContext(data: buf.baseAddress, width: img.width, height: img.height,
                                          bitsPerComponent: 8, bytesPerRow: img.width * 4, space: space,
                                          bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)
                else { return false }
                ctx.setBlendMode(.copy)
                ctx.draw(img, in: CGRect(x: 0, y: 0, width: img.width, height: img.height))
                return true
            }
            #expect(ok)
            return out
        }

        for space in OutputSpace.allCases {
            for gamut in OutputGamut.allCases {
                for targetSide in [w, w / 2] {
                    let ref = try referenceDisplay(tex, space: space, gamut: gamut, maxPixelSize: targetSide)
                    let fast = try FilmPreviews.displayImage(tex, space: space, gamut: gamut, maxPixelSize: targetSide,
                                                             gpu: gpu, resize: resize, context: gpu.ciContext, ownsTexture: false)
                    try #require(fast.width == ref.width && fast.height == ref.height,
                                 "space=\(space) gamut=\(gamut) side=\(targetSide): \(fast.width)x\(fast.height) against \(ref.width)x\(ref.height)")
                    #expect(fast.colorSpace?.name == space.colorSpace.name)
                    let a = try readRGB(ref), b = try readRGB(fast)
                    var maxDiff = 0
                    for i in stride(from: 0, to: a.count, by: 4) {
                        for c in 0..<3 {
                            let d = abs(Int(a[i + c]) - Int(b[i + c]))
                            if d > maxDiff { maxDiff = d }
                        }
                    }
                    #expect(maxDiff == 0, "space=\(space) gamut=\(gamut) side=\(targetSide) maxDiff=\(maxDiff)")
                }
            }
        }
    }

    @Test func linearDiskCacheMultiStripRoundTripIsBitExact() throws {
        let dir = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let gpu = try GPU(maxIdlePoolBytes: 16 << 20)
        let frame = try Self.syntheticFrame(gpu, width: 960, height: 640)
        let cache = LinearDiskCache(folder: dir)
        cache.store(frame, key: "strip-exact")
        cache.flush()
        let loaded = try #require(cache.load("strip-exact", pool: gpu.texturePool))
        #expect(loaded.width == 960 && loaded.height == 640)
        var orig = [UInt8](repeating: 0, count: 960 * 640 * 8)
        var got = [UInt8](repeating: 0, count: 960 * 640 * 8)
        frame.texture.getBytes(&orig, bytesPerRow: 960 * 8, from: MTLRegionMake2D(0, 0, 960, 640), mipmapLevel: 0)
        loaded.texture.getBytes(&got, bytesPerRow: 960 * 8, from: MTLRegionMake2D(0, 0, 960, 640), mipmapLevel: 0)
        #expect(orig == got)
    }

    /// `FastUTCDate` writes and reads a recipe's dates to the bit as Foundation's ISO 8601 styles do, near the reference date
    /// too, and leaves every other shape and year to them.
    @Test func fastUTCDateMatchesFoundation() throws {
        let whole = Date.ISO8601FormatStyle(includingFractionalSeconds: false)
        let fractional = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
        var state: UInt64 = 0x9E37_79B9_7F4A_7C15
        func next(_ range: ClosedRange<Int64>) -> Int64 {
            state ^= state << 13; state ^= state >> 7; state ^= state << 17
            return range.lowerBound + Int64(state % UInt64(range.upperBound - range.lowerBound + 1))
        }
        var samples: [Int64] = [0, -1, -999, -1000, -1001, 951_782_400_999, 1_709_164_800_456, -86_400_123, 978_307_199_999,
                                978_307_200_000, 978_307_200_001, 253_402_300_799_999, -11_676_096_000_000]
        for _ in 0..<4000 { samples.append(next(-11_676_096_000_000...253_402_300_799_999)) }
        for _ in 0..<4000 { samples.append(next(977_000_000_000...980_000_000_000)) }
        for _ in 0..<4000 { samples.append(next(1_500_000_000_000...2_000_000_000_000)) }
        for ms in samples {
            var seconds = ms / 1000, fraction = ms % 1000
            if fraction < 0 { seconds -= 1; fraction += 1000 }
            let reference = String(Date(timeIntervalSince1970: Double(seconds)).formatted(whole).dropLast())
                + String(format: ".%03lldZ", fraction)
            let written = try #require(FastUTCDate.string(seconds: seconds, milliseconds: fraction))
            #expect(written == reference)
            for text in [reference, String(reference.prefix(19)) + "Z"] {
                let foundation = try (try? Date(text, strategy: fractional)) ?? Date(text, strategy: .iso8601)
                let read = try #require(FastUTCDate.date(text))
                #expect(read.timeIntervalSinceReferenceDate.bitPattern == foundation.timeIntervalSinceReferenceDate.bitPattern, "\(text)")
            }
        }
        #expect(FastUTCDate.string(seconds: -12_219_292_801, milliseconds: 999) == nil)
        for text in ["2024-02-30T00:00:00.000Z", "2023-02-29T00:00:00.000Z", "2024-01-01T24:00:00.000Z", "2024-01-01T23:59:60.000Z",
                     "2024-01-01T00:00:00.000z", "2024-01-01T00:00:00.000+00:00", "2024-01-01T00:00:00.00Z", "1599-12-31T23:59:59.999Z",
                     "2024-1-01T00:00:00.000Z", "2024-01-01 00:00:00.000Z", "+2024-01-01T00:00:00.000Z"] {
            #expect(FastUTCDate.date(text) == nil, "\(text)")
        }
    }

    /// A stock's digests hash its tables as they stand, without copying them out, to the same bytes as `LUT3D.binaryData`.
    @Test func streamedLUTDigestMatchesBinaryData() throws {
        var luts = [LUT3D.identity(size: 3), LUT3D.identity(size: 17)]
        let cube = "LUT_3D_SIZE 2\nDOMAIN_MIN -2 -2 -2\nDOMAIN_MAX 3 3 3\n"
            + (0..<8).map { "\(Float($0) / 7) \(Float($0) / 9) \(Float($0) / 11)" }.joined(separator: "\n")
        luts.append(try LUT3D.parseCube(cube))
        if FileManager.default.fileExists(atPath: Self.stocksDir.path) {
            for stock in StockLibrary.load(from: Self.stocksDir).stocks.prefix(2) { luts += [stock.negative, stock.print] }
        }
        for lut in luts {
            #expect(lut.binarySHA256Digest() == SHA256.hash(data: lut.binaryData()))
        }
    }

    @Test func recipeFastDateRoundTripMatchesMilliseconds() throws {
        let stock = Stock(id: "toy", displayName: "Toy", status: "synthetic", boxSpeed: 400, densityRange: 2.5,
                          exposurePerUnit: SIMD3(0.8, 0.85, 0.8), negative: LUT3D.identity(size: 3), print: LUT3D.identity(size: 3))
        let testDates: [Date] = [
            Date(timeIntervalSince1970: 0.0),
            Date(timeIntervalSince1970: -86_400.123),
            Date(timeIntervalSince1970: 951_782_400.999),  // 2000-02-29T00:00:00.999Z
            Date(timeIntervalSince1970: 1_709_164_800.456), // 2024-02-29T00:00:00.456Z
            Date(timeIntervalSince1970: 1_796_800_123.789), // 2026-12-09
        ]
        for date in testDates {
            let frame = Frame(id: 0, url: URL(fileURLWithPath: "/tmp/DSC00001.ARW"), info: ARWFrameInfo(captureDate: date))
            let recipe = Recipe(frame: frame, byteCount: 1000, stock: stock, stockDigest: stock.digest,
                                roll: RollControls(), own: FrameControls(), outputGamut: .current)
            let data = try recipe.encoded()
            let decoded = try Recipe.decodeStrict(data)
            let originalMs = Int64((date.timeIntervalSince1970 * 1000).rounded())
            let decodedMs = Int64((try #require(decoded.raw.captureDate).timeIntervalSince1970 * 1000).rounded())
            #expect(decodedMs == originalMs)
        }
    }
}

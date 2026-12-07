import ArgentCore
import CoreGraphics
import Foundation
import Metal
import QuartzCore
import Testing
@testable import ArgentRoll

/// Interactive Crop-tab drag latency at 2560 px and full-resolution 33 MP (7008 × 4672) develop peak memory
/// verification for `GeometryStage`, `FilmPreviews`, and `RollDeveloper` (Phase 6 verification).
///
/// Run in release mode with testing enabled:
///
///     ARGENT_MEASURE=1 DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift test -c release -Xswiftc -enable-testing --filter GeometryMeasureTests
@Suite(.serialized) struct GeometryMeasureTests {
    static var enabled: Bool { FrameViewMeasureTests.enabled }

    private static func makeDNG(width: Int, height: Int) -> Data {
        precondition(width % 2 == 0 && height % 2 == 0)
        func short(_ values: UInt16...) -> Data { words(values) }
        func long(_ values: UInt32...) -> Data { words(values) }
        func words<T: FixedWidthInteger>(_ values: [T]) -> Data {
            values.reduce(into: Data()) { bytes, value in
                withUnsafeBytes(of: value.littleEndian) { bytes.append(contentsOf: $0) }
            }
        }
        let w = UInt32(width), h = UInt32(height), count = width * height
        let tags: [(UInt16, UInt16, UInt32, Data)] = [
            (254, 4, 1, long(0)), (256, 4, 1, long(w)), (257, 4, 1, long(h)),
            (258, 3, 1, short(16)), (259, 3, 1, short(1)), (262, 3, 1, short(32803)),
            (271, 2, 7, Data("Argent\0".utf8)), (272, 2, 8, Data("Fixture\0".utf8)),
            (273, 4, 1, Data()), (274, 3, 1, short(1)), (277, 3, 1, short(1)),
            (278, 4, 1, long(h)), (279, 4, 1, long(UInt32(count * 2))), (284, 3, 1, short(1)),
            (33421, 3, 2, short(2, 2)), (33422, 1, 4, Data([0, 1, 1, 2])),
            (50706, 1, 4, Data([1, 4, 0, 0])), (50707, 1, 4, Data([1, 1, 0, 0])),
            (50708, 2, 15, Data("Argent Fixture\0".utf8)), (50710, 1, 3, Data([0, 1, 2])),
            (50711, 3, 1, short(1)), (50714, 3, 1, short(0)), (50717, 4, 1, long(4095)),
            (50721, 10, 9, long(1, 1, 0, 1, 0, 1, 0, 1, 1, 1, 0, 1, 0, 1, 0, 1, 1, 1)),
            (50728, 5, 3, long(1, 1, 1, 1, 1, 1)), (50778, 3, 1, short(21))
        ]
        let extraStart = 8 + 2 + 12 * tags.count + 4
        let stripStart = extraStart + tags.reduce(0) { $0 + ($1.3.count > 4 ? $1.3.count : 0) }
        var header = Data("II".utf8) + short(42) + long(8) + short(UInt16(tags.count))
        var extra = Data()
        for (tag, type, count, value) in tags {
            header += short(tag, type) + long(count)
            if tag == 273 {
                header += long(UInt32(stripStart))
            } else if value.count > 4 {
                header += long(UInt32(extraStart + extra.count))
                extra += value
            } else {
                header += value + Data(count: 4 - value.count)
            }
        }
        header += long(0) + extra
        var data = Data(capacity: header.count + count * 2)
        data.append(header)
        var strip = Data(count: count * 2)
        strip.withUnsafeMutableBytes { raw in
            let ptr = raw.bindMemory(to: UInt16.self)
            for y in 0..<height {
                let rowBase = y * width
                let yBand = (y >> 5) & 1
                let yRamp = (y * 1500) / max(1, height)
                for x in 0..<width {
                    let checker = (((x >> 5) & 1) ^ yBand) == 0 ? 0 : 320
                    let xRamp = (x * 1200) / max(1, width)
                    ptr[rowBase + x] = UInt16(450 + xRamp + yRamp + checker).littleEndian
                }
            }
        }
        data.append(strip)
        return data
    }

    private static func p95(_ values: [Double]) -> Double {
        let s = values.sorted()
        guard !s.isEmpty else { return 0 }
        let idx = min(s.count - 1, Int(ceil(Double(s.count) * 0.95)) - 1)
        return s[idx]
    }

    private static func makeStock() -> Stock {
        Stock(id: "toy", displayName: "Toy", status: "synthetic", boxSpeed: 400, densityRange: 2.5,
              exposurePerUnit: SIMD3(0.8, 0.85, 0.8), negative: LUT3D.identity(size: 17), print: LUT3D.identity(size: 17))
    }

    @Test(.enabled(if: enabled))
    func cropTabDragLatency2560() async throws {
        let dir = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let width = 2560, height = 1708
        let rawURL = dir.appendingPathComponent("Crop2560.dng")
        try Self.makeDNG(width: width, height: height).write(to: rawURL)
        let frame = try Frame(id: 0, url: rawURL, info: ARWFrameInfo.read(from: rawURL))
        let stock = Self.makeStock()
        let digests = SourceDigests(settle: 0)
        let clock = ContinuousClock()

        // 1. Direct GeometryStage.apply latency (warp vs exact-copy fast path) at 2560 x 1708.
        let gpu = try GPU(maxIdlePoolBytes: 300 << 20)
        let stage = try GeometryStage(gpu: gpu)
        let input = try gpu.texturePool.acquire(width: width, height: height)
        var warpTimes: [Double] = []
        var copyTimes: [Double] = []
        // Warmup pipelines
        let warmWarp = try ResolvedGeometry(try GeometrySettings(straighten: 3.0, perspective: .init(vertical: -12)),
                                            sourceWidth: width, sourceHeight: height, applyCrop: false)
        _ = try stage.apply(input, resolved: warmWarp)
        let warmCopy = try ResolvedGeometry(try GeometrySettings(crop: .init(x: 0.1, y: 0.1, width: 0.8, height: 0.8),
                                                                 orientation: .init(quarterTurns: 1)),
                                            sourceWidth: width, sourceHeight: height, applyCrop: true)
        _ = try stage.apply(input, resolved: warmCopy)

        for i in 0..<30 {
            let angle = Float(i - 15) * 0.7
            let vertical = Float((i % 10) - 5) * 4.0
            let horizontal = Float((i % 7) - 3) * 3.0
            let settings = try GeometrySettings(straighten: angle,
                                                perspective: .init(vertical: vertical, horizontal: horizontal))
            let resolved = try ResolvedGeometry(settings, sourceWidth: width, sourceHeight: height, applyCrop: false)
            let t0 = clock.now
            let out = try stage.apply(input, resolved: resolved)
            let dt = FrameViewMeasureTests.ms(clock.now - t0)
            withExtendedLifetime(out) {}
            warpTimes.append(dt)
        }
        for i in 0..<30 {
            let x = Float(i % 5) * 0.02
            let settings = try GeometrySettings(crop: .init(x: x, y: 0.05, width: 0.8, height: 0.8),
                                                orientation: .init(quarterTurns: i % 4))
            let resolved = try ResolvedGeometry(settings, sourceWidth: width, sourceHeight: height, applyCrop: true)
            let t0 = clock.now
            let out = try stage.apply(input, resolved: resolved)
            let dt = FrameViewMeasureTests.ms(clock.now - t0)
            withExtendedLifetime(out) {}
            copyTimes.append(dt)
        }
        print(String(format: "MEASURE GeometryStage warp 2560x1708: %@, p95 %.2f ms", FrameViewMeasureTests.summary(warpTimes), Self.p95(warpTimes)))
        print(String(format: "MEASURE GeometryStage copy 2560x1708: %@, p95 %.2f ms", FrameViewMeasureTests.summary(copyTimes), Self.p95(copyTimes)))

        // 2. End-to-end FilmPreviews Crop-tab drag frames (cropSessionFilm hit + GeometryStage + displayImage -> CGImage).
        let films = try FilmPreviews(stocks: [stock], frameImageBytes: 64 << 20, decoderChoices: DecoderChoices(route: .apple), digests: digests)
        let baseEdit = DevelopSettings(grain: 0.5, grainSeed: 7, halation: true, sharpen: true,
                                       manual: try ManualRenderSettings(adjustments: .identity.settingGeometry(try GeometrySettings(straighten: 0.5)), referenceStops: 0))
        let warmed = try #require(await films.frameFilm(frame, stock: 0, settings: baseEdit, space: .sRGB, pixels: 2560, cropped: false))
        #expect(warmed.width == width && warmed.height == height)
        #expect(films.hasCropSessionFilm)
        // Warm second pass so CIContext + Metal texture pool are fully warm
        let warm2 = DevelopSettings(grain: 0.5, grainSeed: 7, halation: true, sharpen: true,
                                    manual: try ManualRenderSettings(adjustments: .identity.settingGeometry(try GeometrySettings(straighten: 1.0, perspective: .init(vertical: -8))), referenceStops: 0))
        _ = try #require(await films.frameFilm(frame, stock: 0, settings: warm2, space: .sRGB, pixels: 2560, cropped: false))

        let dragStartMediaTime = CACurrentMediaTime()
        var endToEndTimes: [Double] = []
        for i in 0..<30 {
            let angle = Float(i - 15) * 0.65 + 0.13
            let vertical = Float((i % 11) - 5) * 3.5
            let horizontal = Float((i % 9) - 4) * 2.5
            let g = try GeometrySettings(crop: .init(x: 0.05, y: 0.05, width: 0.9, height: 0.9),
                                         straighten: angle,
                                         perspective: .init(vertical: vertical, horizontal: horizontal))
            let s = DevelopSettings(grain: 0.5, grainSeed: 7, halation: true, sharpen: true,
                                    manual: try ManualRenderSettings(adjustments: .identity.settingGeometry(g), referenceStops: 0))
            let t0 = clock.now
            let img = try #require(await films.frameFilm(frame, stock: 0, settings: s, space: .sRGB, pixels: 2560, cropped: false))
            let dt = FrameViewMeasureTests.ms(clock.now - t0)
            #expect(img.width == width && img.height == height)
            endToEndTimes.append(dt)
        }
        let renderWholeMs = films.renderTimes(since: dragStartMediaTime).map { $0.whole * 1000 }
        let stats = films.cropSessionStatistics
        print(String(format: "MEASURE Crop-tab end-to-end 2560x1708 (frameFilm async): %@, p95 %.2f ms (hits=%d, misses=%d)",
                     FrameViewMeasureTests.summary(endToEndTimes), Self.p95(endToEndTimes), stats.hits, stats.misses))
        print(String(format: "MEASURE Crop-tab renderFrame 2560x1708 (GeometryStage+displayImage): %@, p95 %.2f ms",
                     FrameViewMeasureTests.summary(renderWholeMs), Self.p95(renderWholeMs)))
        #expect(stats.misses == 1 && stats.hits >= 31)
        #expect(Self.p95(endToEndTimes) <= 8.0, "Crop-tab 2560px p95 drag latency exceeded 8 ms target")
    }

    @Test(.enabled(if: enabled))
    func develop33MPPeakMemory() async throws {
        let dir = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let library = dir.appendingPathComponent("library", isDirectory: true)
        let width = 7008, height = 4672 // 32.74 MP (Sony A7 IV full-res)
        let rawURL = dir.appendingPathComponent("Full33MP.dng")
        try autoreleasepool {
            try Self.makeDNG(width: width, height: height).write(to: rawURL)
        }
        let frame = try Frame(id: 0, url: rawURL, info: ARWFrameInfo.read(from: rawURL))
        let stock = Self.makeStock()
        let digests = SourceDigests(settle: 0)
        let writer = RecipeWriter(digests: digests)
        let geometry = try GeometrySettings(
            crop: .init(x: 0.08, y: 0.08, width: 0.84, height: 0.84),
            straighten: 4.5,
            perspective: .init(vertical: -18, horizontal: 6)
        )
        let resolved = try ResolvedGeometry(geometry, sourceWidth: width, sourceHeight: height, applyCrop: true)

        // 1. Stage-by-stage peak physical footprint matching RollDeveloper's renderLock sequence (inPlace FilmRenderer + decoded=nil + GeometryStage + ImageEncoder).
        let gpu = try GPU(maxIdlePoolBytes: 300 << 20)
        let decoder = AppleRawDecoder(gpu: gpu, contextPerDecode: true)
        let lensStage = try LensStage(gpu: gpu)
        let renderer = try FilmRenderer(gpu: gpu, stock: stock)
        let geometryStage = try GeometryStage(gpu: gpu)
        let encoder = try ImageEncoder(gpu: gpu)
        let settings = DevelopSettings(
            grain: 1, grainSeed: 7, halation: true, sharpen: true,
            manual: try ManualRenderSettings(adjustments: .identity.settingGeometry(geometry), referenceStops: 0)
        )
        var decodeOptions = DecodeOptions()
        decodeOptions.tileSize = RollDeveloper.decodeTile
        decodeOptions.lensCorrection = false
        let stageOut = dir.appendingPathComponent("stages", isDirectory: true)
        try FileManager.default.createDirectory(at: stageOut, withIntermediateDirectories: true)

        for format in [OutputFormat.jpeg(quality: 0.92), .heic(quality: 0.9), .tiff16] {
            for pass in 0..<2 {
                gpu.texturePool.trim()
                try await Task.sleep(for: .milliseconds(250))
                let base = physicalFootprint()
                func mb(_ bytes: Int) -> Int { bytes >> 20 }
                func deltaMB(_ bytes: Int) -> Int { (bytes - base) >> 20 }
                var stages: [String] = []
                func step<T>(_ label: String, _ work: () throws -> T) rethrows -> T {
                    resetFootprintPeak()
                    let t0 = ContinuousClock.now
                    let val = try work()
                    let ms = FrameViewMeasureTests.ms(ContinuousClock.now - t0)
                    stages.append(String(format: "%@ peak +%dMB (abs %dMB) held +%dMB (%.0f ms)",
                                         label, deltaMB(footprintPeakSinceReset()), mb(footprintPeakSinceReset()),
                                         deltaMB(physicalFootprint()), ms))
                    return val
                }
                resetFootprintPeak()
                var overallPeak = base
                try autoreleasepool {
                    let picture: CGImage = try autoreleasepool {
                        var decoded: LinearFrame? = try step("decode") { try decoder.decode(rawURL, options: decodeOptions) }
                        overallPeak = max(overallPeak, footprintPeakSinceReset())
                        let (scene, spare) = try step("lens") {
                            try lensStage.correct(decoded!, with: .identity, reusingDecode: true)
                        }
                        overallPeak = max(overallPeak, footprintPeakSinceReset())
                        var rendered: PooledTexture? = try step("film") {
                            try renderer.render(scene, settings: settings, inPlace: true, densities: spare).image
                        }
                        overallPeak = max(overallPeak, footprintPeakSinceReset())
                        decoded = nil
                        let transformed = try step("geometry") {
                            let out = try geometryStage.apply(rendered!, resolved: resolved)
                            rendered = nil
                            return out
                        }
                        overallPeak = max(overallPeak, footprintPeakSinceReset())
                        let pic = try step("picture") {
                            try encoder.picture(transformed.texture, colorSpace: gpu.workingColorSpace, format: format, space: .sRGB)
                        }
                        overallPeak = max(overallPeak, footprintPeakSinceReset())
                        return pic
                    }
                    #expect(picture.width == resolved.outputWidth && picture.height == resolved.outputHeight)
                    let fileURL = stageOut.appendingPathComponent("pass-\(pass).\(format.fileExtension)")
                    try step("write") {
                        try encoder.write(picture, to: fileURL, format: format, metadataFrom: rawURL, software: "Argent measure")
                    }
                    overallPeak = max(overallPeak, footprintPeakSinceReset())
                }
                if pass == 1 {
                    print("MEASURE 33MP stage-by-stage (\(format.fileExtension)): base \(mb(base)) MB, overall peak \(mb(overallPeak)) MB (+\(deltaMB(overallPeak)) MB); " + stages.joined(separator: "; "))
                    #expect(overallPeak < 2_048 << 20, "33MP \(format.fileExtension) peak footprint \(mb(overallPeak)) MB exceeded 2048 MB ceiling")
                }
            }
        }

        // 2. End-to-end RollDeveloper.develop on the 33 MP frame with warp + straighten + crop across JPEG, HEIC, TIFF-16.
        let developer = try RollDeveloper(stocks: [stock], software: "Argent measure", library: library, digests: digests,
                                          decoderChoices: DecoderChoices(route: .apple), recipeWriter: writer)
        let digest = try RecipeStore.sha256(of: rawURL)
        let rollControls = RollControls()
        let baseline = AutomaticBaseline(sourceSHA256: digest, stockID: stock.id, stockDigest: stock.digest,
                                           controls: rollControls, aim: PrintAim(), analysisVersion: ExposureAnalysis.currentVersion,
                                           baseRender: Recipe.Render(settings: DevelopSettings(), grain: .off))
        let edit = ManualEdit(adjustments: .identity.settingGeometry(geometry), baseline: baseline)
        let recipe = try Recipe.make(frame: frame, byteCount: RecipeStore.byteCount(of: rawURL), stock: stock,
                                     stockDigest: stock.digest, roll: rollControls, own: FrameControls(), manual: edit)
        let saved = try await writer.commit(recipe: recipe, for: frame, library: library)
        let job = RollDeveloper.Job(frame: frame, recipe: saved)

        for format in [OutputSettings.Format.jpeg, .heic, .tiff16] {
            developer.trim()
            try await Task.sleep(for: .milliseconds(250))
            let dest = dir.appendingPathComponent("dev-\(format.title)", isDirectory: true)
            var outcomes: [RollDeveloper.Outcome] = []
            let clock = ContinuousClock()
            let t0 = clock.now
            let (startBytes, peakBytes) = await peakFootprint {
                outcomes = await developer.develop([job], to: dest, output: OutputSettings(format: format, grain: .natural))
            }
            let elapsedMs = FrameViewMeasureTests.ms(clock.now - t0)
            let outFile = try #require(outcomes.first?.file, "\(outcomes)")
            #expect(outcomes == [.developed(outFile)])
            let peakMB = peakBytes >> 20
            let deltaMB = (peakBytes - startBytes) >> 20
            print(String(format: "MEASURE RollDeveloper 33MP warped (%@): peak %d MB (+%d MB above %d MB start) in %.0f ms; output %dx%d",
                         format.title, peakMB, deltaMB, startBytes >> 20, elapsedMs, resolved.outputWidth, resolved.outputHeight))
            #expect(peakBytes < 2_048 << 20, "RollDeveloper 33MP \(format.title) peak \(peakMB) MB exceeded 2048 MB ceiling")
        }
    }
}

@testable import ArgentCore
@testable import ArgentRoll
import Foundation
import Metal
import simd
import Testing

@Suite(.serialized) struct SequencePerfTests {
    private static var benchEnabled: Bool {
        ProcessInfo.processInfo.environment["ARGENT_PERF_BENCH"] == "1"
    }

    private static var repoRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    private static var bakedStockDirs: [URL] {
        let dir = repoRoot.appendingPathComponent("build/stocks")
        guard let items = try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]
        ) else { return [] }
        return items.filter {
            FileManager.default.fileExists(atPath: $0.appendingPathComponent(Stock.manifestName).path)
        }.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    private static func ms(_ d: Duration) -> Double {
        let c = d.components
        return Double(c.seconds) * 1000.0 + Double(c.attoseconds) * 1e-15
    }

    private static func bench(_ label: String, warmup: Int = 1, runs: Int = 5, _ body: () throws -> Void) rethrows -> Double {
        for _ in 0..<warmup { try body() }
        var times: [Double] = []
        times.reserveCapacity(runs)
        let clock = ContinuousClock()
        for _ in 0..<runs {
            let t0 = clock.now
            try body()
            times.append(ms(clock.now - t0))
        }
        let sorted = times.sorted()
        let med = sorted[sorted.count / 2]
        let minT = sorted.first!
        print(String(format: "BENCH %-48s median=%8.2f ms  min=%8.2f ms  (n=%d)", (label as NSString).utf8String!, med, minT, runs))
        return med
    }

    private static func loadCorpusRoll(relative: String, stock: Stock, gpu: GPU) async throws -> SequenceAims.Input {
        let folder = repoRoot.appendingPathComponent(relative)
        let roll = await RollScanner.scan(folder)
        // A folder without its raws (not fetched, or emptied) would time no work and print it as a result.
        try #require(!roll.frames.isEmpty, "no raw frames in \(folder.path)")
        let decoder = AppleRawDecoder(gpu: gpu)
        var options = DecodeOptions()
        options.maxLongSide = FilmPreviews.previewLongSide
        var analyses: [URL: ExposureAnalysis] = [:]
        var descriptors: [URL: SequenceDescriptor] = [:]
        for frame in roll.frames {
            let decoded = try decoder.decode(frame.url, options: options)
            let measured = ExposureAnalyzer.measure(decoded, info: frame.info)
            analyses[frame.url] = measured.analysis
            descriptors[frame.url] = measured.descriptor
        }
        return SequenceAims.Input(
            frames: roll.frames,
            analyses: analyses,
            descriptors: descriptors,
            stock: stock,
            controls: RollControls()
        )
    }

    @Test(.enabled(if: SequencePerfTests.benchEnabled))
    func releaseBenchmarks() async throws {
        let stockDirs = Self.bakedStockDirs
        #expect(!stockDirs.isEmpty, "build/stocks must exist for benchmarks")
        let gpu = try GPU()

        // 1. Stock.load (all 15 baked stocks)
        // Each run's stocks are let go after its clock stops, so no run holds the last run's LUTs while it loads or
        // counts their release; the last run's are kept for the benchmarks below.
        var stocks: [Stock] = []
        do {
            let clock = ContinuousClock()
            let runs = 5
            var times: [Double] = []
            for run in 0...runs { // Run 0 is the warmup.
                let start = clock.now
                let loaded = try stockDirs.map { try Stock.load(from: $0) }
                let end = withExtendedLifetime(loaded) { clock.now }
                if run > 0 { times.append(Self.ms(end - start)) }
                if run == runs { stocks = loaded }
            }
            times.sort()
            let label = "Stock.load (all \(stockDirs.count) stocks)"
            print(String(format: "BENCH %-48s median=%8.2f ms  min=%8.2f ms  (n=%d)",
                         (label as NSString).utf8String!, times[runs / 2], times[0], runs))
        }

        // Every .lut3d of the stocks, read two ways, each file once: as `Stock.load` reads one, parsed from its
        // descriptor with the SHA-256 taken in the same pass, and the same without the hash, so the difference is the
        // hash's share; then apart, as separate steps `Stock.load` does not take: a `Data` read, a SHA-256 of it and
        // a parse from memory. The two ways are not a split of the `Stock.load` time above, which also reads the
        // manifests and loads the LUTs side by side.
        var totalLutBytes = 0
        var lutCount = 0
        var fdHashedMs = 0.0, fdPlainMs = 0.0
        var totalReadMs = 0.0
        var totalShaMs = 0.0
        var totalParseMs = 0.0
        let clock = ContinuousClock()
        for dir in stockDirs {
            let files = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
                .filter { $0.pathExtension == "lut3d" }
            for file in files {
                for hashed in [true, false] {
                    let fd = open(file.path, O_RDONLY)
                    try #require(fd >= 0)
                    defer { close(fd) }
                    var st = stat()
                    try #require(fstat(fd, &st) == 0)
                    let t0 = clock.now
                    _ = try LUT3D.parseBinary(fd: fd, fileSize: Int(st.st_size), computeDigest: hashed)
                    let t1 = clock.now
                    if hashed { fdHashedMs += Self.ms(t1 - t0) } else { fdPlainMs += Self.ms(t1 - t0) }
                }
                let t0 = clock.now
                let data = try Data(contentsOf: file)
                let t1 = clock.now
                _ = Stock.sha256Hex(data)
                let t2 = clock.now
                _ = try LUT3D.parseBinary(data)
                let t3 = clock.now
                totalReadMs += Self.ms(t1 - t0)
                totalShaMs += Self.ms(t2 - t1)
                totalParseMs += Self.ms(t3 - t2)
                totalLutBytes += data.count
                lutCount += 1
            }
        }
        print(String(format: "  .lut3d reads (%d files, %.1f MB), one by one: as Stock.load reads them, descriptor parse+sha256=%.2f ms, "
                     + "without sha256=%.2f ms; as separate steps, Data read=%.2f ms, sha256=%.2f ms, parseBinary(Data)=%.2f ms",
                     lutCount, Double(totalLutBytes) / (1024 * 1024), fdHashedMs, fdPlainMs, totalReadMs, totalShaMs, totalParseMs))

        // 2. LUT3D.makeTexture (all 15 stocks, 30 LUTs)
        _ = try Self.bench("LUT3D.makeTexture (\(stocks.count) stocks, \(stocks.count * 2) LUTs)", warmup: 1, runs: 5) {
            for stock in stocks {
                _ = try stock.negative.makeTexture(device: gpu.device)
                _ = try stock.print.makeTexture(device: gpu.device)
            }
        }

        // 3. LUT3D.sample & storedSample (100k tetrahedral calls)
        let portra = try #require(stocks.first { $0.id == "kodak-portra-400" })
        let sampleInputs: [SIMD3<Float>] = (0..<100_000).map { i in
            let fi = Float(i)
            return SIMD3(
                (fi * 0.61803399).truncatingRemainder(dividingBy: 1.0),
                (fi * 0.75487767).truncatingRemainder(dividingBy: 1.0),
                (fi * 0.56984029).truncatingRemainder(dividingBy: 1.0)
            )
        }
        var sampleSink = SIMD3<Float>.zero
        _ = Self.bench("LUT3D.sample (100k tetrahedral calls)", warmup: 2, runs: 7) {
            var acc = SIMD3<Float>.zero
            let lut = portra.print
            for p in sampleInputs {
                acc += lut.sample(encoded: p)
            }
            sampleSink += acc
        }
        _ = Self.bench("LUT3D.storedSample (100k calls)", warmup: 2, runs: 7) {
            var acc = SIMD3<Float>.zero
            let lut = portra.print
            for p in sampleInputs {
                acc += lut.storedSample(p)
            }
            sampleSink += acc
        }
        let negInputs: [SIMD3<Float>] = sampleInputs.map { $0 * 23.0 - 12.0 }
        _ = Self.bench("LUT3D.sample non-unit domain (100k calls)", warmup: 2, runs: 7) {
            var acc = SIMD3<Float>.zero
            let lut = portra.negative
            for p in negInputs {
                acc += lut.sample(encoded: p)
            }
            sampleSink += acc
        }

        // 4. PrintTone.table (all 15 stocks)
        let toneSettings = DevelopSettings(labBalance: SIMD3(0.05, 0, -0.05), printExposure: 0.2,
                                           tone: PrintTone(burn: 0.8, dodge: 0.3, referenceStops: -0.2))
        var toneSink: Float = 0
        _ = try Self.bench("PrintTone.table (all \(stocks.count) stocks)", warmup: 1, runs: 5) {
            for stock in stocks {
                let t = try toneSettings.tone.table(stock: stock, settings: toneSettings)
                toneSink += t[36].x
            }
        }

        // 5. ManualToneTables (all 15 stocks)
        let manualAdj = try ManualAdjustments(exposureEV: 0.4, contrast: 35, highlights: -50, shadows: 45, whites: 20, blacks: -15)
        _ = Self.bench("ManualToneTables (all \(stocks.count) stocks)", warmup: 1, runs: 5) {
            for stock in stocks {
                let mt = ManualToneTables(adjustments: manualAdj, referenceStops: 0.25, stock: stock, settings: toneSettings)
                toneSink += mt.global[256] + mt.local[256]
            }
        }

        // 6. LocalScene (all 15 stocks)
        _ = Self.bench("LocalScene (all \(stocks.count) stocks)", warmup: 1, runs: 5) {
            for stock in stocks {
                let ls = LocalScene(referenceStops: 0.25, stock: stock, settings: toneSettings)
                toneSink += ls.tables[100]
            }
        }

        // 7-9. Hybrid Auto on real corpus rolls
        let corpora: [(String, String)] = [
            ("photographyblog-a7iv", "references/corpus/photographyblog-a7iv"),
            ("imaging-resource-gallery", "references/corpus/imaging-resource-a7iv-gallery"),
            ("13-same-scene-wayback", "references/corpus/imaging-resource-a7iv-wayback"),
        ]
        for (name, rel) in corpora {
            let folder = Self.repoRoot.appendingPathComponent(rel)
            guard FileManager.default.fileExists(atPath: folder.path) else {
                print("SKIP \(name): missing \(folder.path)")
                continue
            }
            var input = try await Self.loadCorpusRoll(relative: rel, stock: portra, gpu: gpu)
            if name == "13-same-scene-wayback" {
                // Force nearby timestamps on the 13 still-life ISO-ladder frames if needed so they form full links
                let baseDate = Date(timeIntervalSince1970: 1_700_000_000)
                let origLinks = SequenceEvidence.consistentLinks(input, parameters: .frozenRender)
                if origLinks.isEmpty {
                    for i in input.frames.indices {
                        var info = input.frames[i].info
                        info.captureDate = baseDate.addingTimeInterval(Double(i) * 3.0)
                        info.flashFired = false
                        input.frames[i] = input.frames[i].reading(info)
                    }
                }
            }

            let params = SequenceAims.Parameters.frozenRender
            var lastLinks: [SequenceAims.Link] = []
            _ = Self.bench("Hybrid Auto \(name) (\(input.frames.count) fr)", warmup: 1, runs: 5) {
                let res = SequenceAims.resolve(input, method: .hybrid, parameters: params)
                lastLinks = res.links
                toneSink += res.aims.values.first?.level ?? 0
            }

            // Stage breakdown, each stage given what `SequenceAims.hybrid` gives it in its first round: the usable links,
            // the protected baseline with the links' shared colour and each frame's own level, edges built and solved
            // against those own levels, `linkedPrior` only as the solver's prior.
            var links: [SequenceAims.Link] = []
            _ = Self.bench("  -> consistentLinks \(name) (\(lastLinks.count) links)", warmup: 1, runs: 5) {
                links = SequenceEvidence.consistentLinks(input, parameters: params)
            }
            let original = input.frames.map { input.analyses[$0.url].map(AutoPrint.levelStops) }
            links = SequenceAims.usableLinks(links, own: original, parameters: params)
            if !links.isEmpty {
                let move = min(0.75, max(0, params.maximumMove))
                var baseline = RollSmoothing.aims(input.frames, analyses: input.analyses)
                SequenceAims.protectAll(in: input, aims: &baseline, allowLevelMove: true)
                var responseAims = SequenceAims.sharedColor(input, links: links, own: baseline)
                for (frame, level) in zip(input.frames, original) {
                    if let level { responseAims[frame.url]?.level = level }
                }
                var rendered: [SequenceAims.RenderedLink] = []
                _ = Self.bench("  -> renderedLinks \(name) (\(links.count) links)", warmup: 1, runs: 5) {
                    rendered = SequenceAims.renderedLinks(input, links: links, aims: responseAims, maximumMove: move)
                }
                let own = input.frames.map { input.analyses[$0.url].map { SequenceAims.ownLevel($0, parameters: params) } }
                _ = Self.bench("  -> SequenceSolver.renderedLevels \(name)", warmup: 1, runs: 5) {
                    let out = SequenceAims.renderedLevels(own, links: rendered, parameters: params)
                    toneSink += out.levels.compactMap { $0 }.reduce(0, +)
                }
                let ev = input.frames.map(\.info.sceneEV100)
                let prior = input.frames.map { input.analyses[$0.url].map(SequenceAims.linkedPrior) }
                let edges = rendered.compactMap { SequenceAims.BalancedEdge($0, exposure: ev, prior: original, move: move) }
                _ = Self.bench("  -> SequenceSolver.balancedLevels \(name) (\(edges.count) edges)", warmup: 1, runs: 5) {
                    let out = SequenceAims.balancedLevels(prior: prior, original: original, edges: edges,
                                                          keys: input.frames.map(\.url.path), move: move)
                    toneSink += out.compactMap { $0 }.reduce(0, +)
                }
            }
            _ = Self.bench("  -> SequenceEvidence.links \(name)", warmup: 1, runs: 5) {
                let l = SequenceEvidence.links(input, parameters: params)
                toneSink += Float(l.count)
            }
        }

        // 10. SceneColorFeatures extraction + matching
        let rasters: [SequenceRaster] = (0..<8).compactMap { seed in
            let w = 240, h = 160
            var light = [Float](repeating: 0, count: w * h)
            for y in 0..<h {
                for x in 0..<w {
                    let p = SIMD2(Float(x) / 4, Float(y) / 4)
                    light[y * w + x] = 0.65 * SequenceScenes.noise(p / 1.5, UInt64(seed + 1))
                        + 0.42 * SequenceScenes.noise(p / 0.8, UInt64(seed + 11))
                }
            }
            return SequenceRaster(width: w, height: h, light: light)
        }
        var feats: [SceneColorFeatures] = []
        _ = Self.bench("SceneColorFeatures init (8x 240x160)", warmup: 1, runs: 5) {
            feats = rasters.map { SceneColorFeatures(sequence: $0) }
        }
        _ = Self.bench("SceneColorFeatures matches (28 pairs)", warmup: 1, runs: 5) {
            var count = 0
            for i in 0..<feats.count {
                for j in (i + 1)..<feats.count {
                    count += feats[i].matches(feats[j], ratio: 0.84).count
                }
            }
            toneSink += Float(count)
        }

        #expect(sampleSink.x.isFinite && toneSink.isFinite)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["ARGENT_PERF_PROFILE"] == "1"))
    func profileHotspots() async throws {
        let stockDirs = Self.bakedStockDirs
        let portra = try Stock.load(from: try #require(stockDirs.first { $0.lastPathComponent == "kodak-portra-400" }))
        let gpu = try GPU()
        let clock = ContinuousClock()
        let params = SequenceAims.Parameters.frozenRender

        // Profile 13-same-scene-wayback
        var input = try await Self.loadCorpusRoll(relative: "references/corpus/imaging-resource-a7iv-wayback", stock: portra, gpu: gpu)
        let baseDate = Date(timeIntervalSince1970: 1_700_000_000)
        for i in input.frames.indices {
            var info = input.frames[i].info
            info.captureDate = baseDate.addingTimeInterval(Double(i) * 3.0)
            info.flashFired = false
            input.frames[i] = input.frames[i].reading(info)
        }

        let links = SequenceEvidence.consistentLinks(input, parameters: params)
        let baseline = RollSmoothing.aims(input.frames, analyses: input.analyses)
        print("PROFILE wayback: \(input.frames.count) frames, \(links.count) links")
        for f in input.frames.prefix(3) {
            if let aim = baseline[f.url] {
                print("  sample aim: level=\(aim.level) burn=\(aim.burn) dodge=\(aim.dodge) cast=\(aim.cast)")
            }
        }

        // Breakdown of renderedLinks: FramePrint vs Response
        // Prints for the frames the links join, as `renderedLinks` builds them, so the serial time is the same work.
        var framePrints: [Int: SequenceAims.FramePrint] = [:]
        let linked = Set(links.flatMap { [$0.earlier, $0.later] }).sorted()
        let t0 = clock.now
        for i in linked {
            let url = input.frames[i].url
            let aim = baseline[url]!
            let reachable = max(-AutoPrint.bound, aim.level - 0.75)...min(AutoPrint.darkenLimit, aim.level + 0.75)
            framePrints[i] = SequenceAims.FramePrint(stock: portra, controls: input.controls(for: url),
                                                     cast: aim.cast, burn: aim.burn, dodge: aim.dodge,
                                                     indoorBalance: aim.indoorBalance, reachable: reachable)
        }
        let t1 = clock.now
        var respCount = 0
        for link in links {
            if let pts = SequenceAims.RenderedLink.points(link), let e = framePrints[link.earlier], let l = framePrints[link.later] {
                _ = SequenceAims.Response(samples: pts.earlier, weights: pts.weights, print: e, baseStops: pts.earlierBases)
                _ = SequenceAims.Response(samples: pts.later, weights: pts.weights, print: l, baseStops: pts.laterBases)
                respCount += 2
            }
        }
        let t2 = clock.now
        let tPar0 = clock.now
        _ = SequenceAims.renderedLinks(input, links: links, aims: baseline, maximumMove: 0.75)
        let tPar1 = clock.now
        print(String(format: "PROFILE renderedLinks (wayback): seq FramePrint=%.2f ms (%d frames, %d levels/fr), seq Response=%.2f ms (%d resps), total seq=%.2f ms vs current parallel=%.2f ms",
                     Self.ms(t1 - t0), framePrints.count, linked.first.flatMap { framePrints[$0]?.levelCount } ?? 0, Self.ms(t2 - t1), respCount, Self.ms(t2 - t0), Self.ms(tPar1 - tPar0)))

        // Profile photographyblog and gallery dense vs sparse
        for (name, rel) in [("photographyblog", "references/corpus/photographyblog-a7iv"),
                            ("gallery", "references/corpus/imaging-resource-a7iv-gallery")] {
            let roll = try await Self.loadCorpusRoll(relative: rel, stock: portra, gpu: gpu)
            let p0 = clock.now
            let pyrs = roll.frames.map { f in roll.descriptors[f.url].flatMap { SequenceEvidence.Pyramid($0, minimumDetail: params.minimumDetail) } }
            let p1 = clock.now
            var matchCount = 0, matchHits = 0
            for j in roll.frames.indices {
                guard let b = pyrs[j] else { continue }
                for i in max(0, j - 6)..<j {
                    guard let a = pyrs[i] else { continue }
                    matchCount += 1
                    if SequenceEvidence.match(a, b, parameters: params, tuning: .standard) != nil { matchHits += 1 }
                }
            }
            let p2 = clock.now
            var previewCount = 0
            let prev0 = clock.now
            var rasters: [SequenceRaster] = []
            for f in roll.frames {
                if let r = SequenceRaster.preview(f) { rasters.append(r); previewCount += 1 }
            }
            let prev1 = clock.now
            for r in rasters { _ = SceneColorFeatures(sequence: r) }
            let prev2 = clock.now
            print(String(format: "PROFILE %@: pyramids=%.2f ms (%d), seq match=%.2f ms (%d pairs, %d hits), seq preview=%.2f ms (%d), seq features=%.2f ms",
                         name, Self.ms(p1 - p0), pyrs.compactMap { $0 }.count, Self.ms(p2 - p1), matchCount, matchHits, Self.ms(prev1 - prev0), previewCount, Self.ms(prev2 - prev1)))
        }
    }
}

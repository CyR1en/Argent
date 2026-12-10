import Foundation
import Metal
import simd
import Testing
@testable import ArgentCore

@Suite(.serialized) struct DecodePerfBenchmarks {
    static var enabled: Bool { ProcessInfo.processInfo.environment["ARGENT_PERF_BENCH"] == "1" }
    static let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    static let samples = root.appendingPathComponent("samples")
    static let lossless = samples.appendingPathComponent("ILCE-7M4_DSC06674_FullFrame-LossLess-Compressed-Large.ARW")
    static let uncompressed = samples.appendingPathComponent("ILCE-7M4_DSC06673_FullFrame-Raw-Uncompressed.ARW")
    /// The Apple-decoder run reads the lossless sample only; the full run reads both.
    static var hasSamples: Bool {
        let files = FileManager.default
        guard files.fileExists(atPath: lossless.path) else { return false }
        return ProcessInfo.processInfo.environment["ARGENT_PERF_ONLY"] == "appleraw" || files.fileExists(atPath: uncompressed.path)
    }

    private static func median(_ values: [Double]) -> Double {
        let s = values.sorted()
        return s[s.count / 2]
    }

    private static func measureMS(warmup: Int = 1, runs: Int = 5, _ body: () throws -> Void) throws -> Double {
        let clock = ContinuousClock()
        for _ in 0..<warmup { try body() }
        var times: [Double] = []
        times.reserveCapacity(runs)
        for _ in 0..<runs {
            let t0 = clock.now
            try body()
            times.append((clock.now - t0).seconds * 1000.0)
        }
        return median(times)
    }

    @Test(.enabled(if: DecodePerfBenchmarks.enabled && DecodePerfBenchmarks.hasSamples))
    func benchmarkAll() throws {
        let gpu = try GPU()
        let inHouse = try InHouseDecoder(gpu: gpu)
        if ProcessInfo.processInfo.environment["ARGENT_PERF_ONLY"] == "appleraw" {
            try benchmarkAppleRaw(gpu: gpu)
            return
        }

        // 1. Metadata / TIFF parsing
        let layoutMS = try Self.measureMS(warmup: 3, runs: 21) {
            for _ in 0..<10 { _ = try ARWLayout.read(from: Self.lossless) }
        } / 10.0
        let frameInfoMS = try Self.measureMS(warmup: 3, runs: 21) {
            for _ in 0..<10 { _ = try ARWFrameInfo.read(from: Self.lossless) }
        } / 10.0
        let checkLosslessMS = try Self.measureMS(warmup: 3, runs: 21) {
            for _ in 0..<10 { _ = try InHouseDecoder.check(Self.lossless) }
        } / 10.0
        let checkUncompMS = try Self.measureMS(warmup: 3, runs: 21) {
            for _ in 0..<10 { _ = try InHouseDecoder.check(Self.uncompressed) }
        } / 10.0
        print(String(format: "BENCH TIFF ARWLayout.read:         %7.3f ms", layoutMS))
        print(String(format: "BENCH TIFF ARWFrameInfo.read:      %7.3f ms", frameInfoMS))
        print(String(format: "BENCH TIFF InHouse.check lossless: %7.3f ms", checkLosslessMS))
        print(String(format: "BENCH TIFF InHouse.check uncomp:   %7.3f ms", checkUncompMS))

        // 2. Lossless tiles alone + FNV-1a hash
        let losslessRaw = try SonyLosslessRaw.read(from: Self.lossless)
        let mapped = try InHouseDecoder.contents(of: Self.lossless)
        let mosaicBuf = gpu.device.makeBuffer(length: losslessRaw.width * losslessRaw.height * 2, options: .storageModeShared)!
        let mosaicPtr = mosaicBuf.contents().bindMemory(to: UInt16.self, capacity: losslessRaw.width * losslessRaw.height)
        let tilesMS = try Self.measureMS(warmup: 2, runs: 9) {
            try mapped.withUnsafeBytes { bytes in
                try losslessRaw.decodeTiles(bytes, into: mosaicPtr)
            }
        }
        var hash: UInt64 = 14695981039346656037
        for i in 0..<(losslessRaw.width * losslessRaw.height) {
            let v = mosaicPtr[i]
            hash ^= UInt64(v & 0xFF); hash &*= 1099511628211
            hash ^= UInt64(v >> 8); hash &*= 1099511628211
        }
        print(String(format: "BENCH SonyLosslessRaw.decodeTiles: %7.3f ms (FNV-1a %016llx)", tilesMS, hash))

        // 3. Uncompressed readSamples alone
        let uncompRaw = try SonyUncompressedRaw.read(from: Self.uncompressed)
        let uncompBuf = gpu.device.makeBuffer(length: uncompRaw.width * uncompRaw.height * 2, options: .storageModeShared)!
        let uncompReadMS = try Self.measureMS(warmup: 2, runs: 9) {
            let fd = open(Self.uncompressed.path, O_RDONLY)
            defer { close(fd) }
            try uncompRaw.readSamples(from: fd, into: uncompBuf.contents())
        }
        print(String(format: "BENCH SonyUncomp.readSamples:      %7.3f ms", uncompReadMS))

        // 4. SensorNoise.estimate alone
        var noiseOut = SensorNoise(shot: 0, read: 0)
        let noiseMS = try Self.measureMS(warmup: 2, runs: 9) {
            noiseOut = SensorNoise.estimate(mosaicPtr, layout: losslessRaw.mosaicLayout)
        }
        print(String(format: "BENCH SensorNoise.estimate:        %7.3f ms (shot=%.5f read=%.4f)", noiseMS, noiseOut.shot, noiseOut.read))

        // 5. InHouseDecoder end-to-end (Lossless-L, Uncompressed, Lossless-L + Lens)
        func benchInHouse(_ label: String, url: URL, lens: Bool) throws {
            var opt = DecodeOptions()
            opt.lensCorrection = lens
            _ = try inHouse.decodeTimed(url, options: opt)
            var reads: [Double] = [], tiles: [Double] = [], noises: [Double] = [], gpus: [Double] = [], totals: [Double] = []
            for _ in 0..<7 {
                let (_, t) = try inHouse.decodeTimed(url, options: opt)
                reads.append(t.read * 1000)
                tiles.append(t.tiles * 1000)
                noises.append(t.noise * 1000)
                gpus.append(t.gpu * 1000)
                totals.append(t.total * 1000)
            }
            print(String(format: "BENCH InHouse %-18s total=%6.2f ms (read=%5.2f, tiles=%5.2f, noise=%5.2f, gpu=%5.2f)",
                         (label as NSString).utf8String!,
                         Self.median(totals), Self.median(reads), Self.median(tiles), Self.median(noises), Self.median(gpus)))
        }
        try benchInHouse("Lossless-L 33MP", url: Self.lossless, lens: false)
        try benchInHouse("Uncomp 33MP", url: Self.uncompressed, lens: false)
        try benchInHouse("Lossless-L+Lens", url: Self.lossless, lens: true)

        // 6. BayerDemosaic GPU kernel breakdown (plain, NR ISO250, NR ISO3200 gain, NR ISO12800 impulse, +Lens)
        try benchmarkDemosaicKernels(gpu: gpu, mosaic: mosaicBuf, raw: losslessRaw)

        // 7. ExposureAnalyzer + SequenceDescriptor (960px frame)
        var opt960 = DecodeOptions()
        opt960.maxLongSide = 960
        let frame960 = try inHouse.decode(Self.lossless, options: opt960)
        let info960 = try ARWFrameInfo.read(from: Self.lossless)
        var measOut: (ExposureAnalysis, SequenceDescriptor)?
        let measureMS = try Self.measureMS(warmup: 3, runs: 15) {
            measOut = ExposureAnalyzer.measure(frame960, workingSpace: nil, info: info960)
        }
        let pixelsMS = try Self.measureMS(warmup: 3, runs: 15) {
            _ = ExposureAnalyzer.pixels(of: frame960.texture)
        }
        let pix960 = ExposureAnalyzer.pixels(of: frame960.texture)
        let noise960 = DecodedNoise.appleDecode(model: info960.model, iso: info960.iso, pins: frame960.pins)
        var grid960: ExposureAnalyzer.Grid?
        let gridMS = try Self.measureMS(warmup: 3, runs: 15) {
            grid960 = ExposureAnalyzer.grid(pixels: pix960, width: frame960.width, height: frame960.height, noise: noise960)
        }
        let analyzeMS = try Self.measureMS(warmup: 3, runs: 15) {
            _ = ExposureAnalyzer.analyze(grid: grid960!)
        }
        let descMS = try Self.measureMS(warmup: 3, runs: 15) {
            _ = SequenceDescriptor(grid: grid960!, noise: noise960)
        }
        print(String(format: "BENCH ExposureAnalyzer 960px:      %7.3f ms (pixels=%.3f, grid=%.3f, analyze=%.3f, desc=%.3f) [mean=%.4f gray=%@]",
                     measureMS, pixelsMS, gridMS, analyzeMS, descMS,
                     measOut!.0.meanStops, measOut!.0.grayEstimate.map { String(format: "%.4f", $0) }.joined(separator: ",")))

        // 8. BracketMerge (3 members at 2048x1365, identity and homography)
        try benchmarkBracketMerge(gpu: gpu, baseURL: Self.lossless, inHouse: inHouse)

        // 9. AppleRawDecoder (RAW 8 & RAW 9 scaled + tiled area-resized)
        try benchmarkAppleRaw(gpu: gpu)
    }

    private func benchmarkDemosaicKernels(gpu: GPU, mosaic: MTLBuffer, raw: SonyLosslessRaw) throws {
        let demosaic = try BayerDemosaic(device: gpu.device)
        let pool = TexturePool(device: gpu.device, maxIdleBytes: 240_000_000)
        let layout = raw.mosaicLayout
        let samples = mosaic.contents().bindMemory(to: UInt16.self, capacity: mosaic.length / 2)
        let noise = SensorNoise.estimate(samples, layout: layout)
        let out = try gpu.texturePool.acquire(width: layout.cropSize.width, height: layout.cropSize.height)

        func timeGPU(warmup: Int = 2, runs: Int = 7, _ encode: (MTLCommandBuffer) throws -> [PooledTexture]) throws -> Double {
            var times: [Double] = []
            for i in 0..<(warmup + runs) {
                let cb = gpu.queue.makeCommandBuffer()!
                let held = try encode(cb)
                cb.commit()
                withExtendedLifetime((mosaic, out, held)) { cb.waitUntilCompleted() }
                if let err = cb.error { throw err }
                if i >= warmup { times.append((cb.gpuEndTime - cb.gpuStartTime) * 1000.0) }
            }
            return Self.median(times)
        }

        // Plain demosaic
        let pPlain = InHouseDecoder.parameters(for: layout, orientation: 1, gainStops: ExposureAnchor.gainStops(iso: 250))
        let plainMS = try timeGPU { cb in
            try demosaic.encode(mosaic: mosaic, parameters: pPlain, output: out.texture, into: cb)
            return []
        }

        // NR ISO 250 (no colour gain, no impulse)
        var p250 = pPlain
        let t250 = InHouseNoiseReduction.tuning(luminance: NoiseReduction.luminanceAmount(iso: 250), colour: 0.5, iso: 250)
        InHouseNoiseReduction.apply(t250, noise: noise, to: &p250)
        let l250 = InHouseNoiseReduction.levels(t250, noise: noise, parameters: p250)!
        let nr250MS = try timeGPU { cb in
            try demosaic.encode(mosaic: mosaic, parameters: p250, levels: l250, colourGain: nil, output: out.texture, pool: pool, into: cb)
        }

        // NR ISO 3200 (with colour gain)
        var p3200 = pPlain
        let t3200 = InHouseNoiseReduction.tuning(luminance: NoiseReduction.luminanceAmount(iso: 3200), colour: 0.5, iso: 3200)
        InHouseNoiseReduction.apply(t3200, noise: noise, to: &p3200)
        let l3200 = InHouseNoiseReduction.levels(t3200, noise: noise, parameters: p3200)!
        let g3200 = InHouseNoiseReduction.colourGain(t3200)
        let nr3200MS = try timeGPU { cb in
            try demosaic.encode(mosaic: mosaic, parameters: p3200, levels: l3200, colourGain: g3200, output: out.texture, pool: pool, into: cb)
        }

        // NR ISO 12800 (with impulse + colour gain)
        var p12800 = pPlain
        let t12800 = InHouseNoiseReduction.tuning(luminance: NoiseReduction.luminanceAmount(iso: 12800), colour: 0.5, iso: 12800)
        InHouseNoiseReduction.apply(t12800, noise: noise, to: &p12800)
        let l12800 = InHouseNoiseReduction.levels(t12800, noise: noise, parameters: p12800)!
        let g12800 = InHouseNoiseReduction.colourGain(t12800)
        let nr12800MS = try timeGPU { cb in
            try demosaic.encode(mosaic: mosaic, parameters: p12800, levels: l12800, colourGain: g12800, output: out.texture, pool: pool, into: cb)
        }

        // NR ISO 250 + Lens warp
        var lensMS: Double?
        if let lens = raw.lens, let corr = InHouseDecoder.lensWarp(lens, layout: layout) {
            var region = layout
            region.cropOrigin = .init(x: layout.cropOrigin.x - corr.margin.x, y: layout.cropOrigin.y - corr.margin.y)
            region.cropSize = .init(width: layout.cropSize.width + 2 * corr.margin.x, height: layout.cropSize.height + 2 * corr.margin.y)
            var pLens = InHouseDecoder.parameters(for: region, orientation: 1, gainStops: ExposureAnchor.gainStops(iso: 250))
            InHouseNoiseReduction.apply(t250, noise: noise, to: &pLens)
            let lLens = InHouseNoiseReduction.levels(t250, noise: noise, parameters: pLens)!
            lensMS = try timeGPU { cb in
                try demosaic.encode(mosaic: mosaic, parameters: pLens, levels: lLens, colourGain: nil,
                                    warp: corr.warp, margin: corr.margin, output: out.texture, pool: pool, into: cb)
            }
        }

        // Individual stages of ISO 250 NR
        let sizes = BayerDemosaic.pyramidSizes(width: Int(p250.width), height: Int(p250.height), levels: l250.count)
        let reduced = try sizes.map { try pool.acquire(width: $0.width, height: $0.height) }
        let rebuilt = try sizes.dropLast().map { try pool.acquire(width: $0.width, height: $0.height) }
        let drPipe = try gpu.device.makeComputePipelineState(function: demosaic.library.makeFunction(name: "nr_demosaic_reduce")!)
        let rPipe = try gpu.device.makeComputePipelineState(function: demosaic.library.makeFunction(name: "nr_reduce")!)
        let rbPipe = try gpu.device.makeComputePipelineState(function: demosaic.library.makeFunction(name: "nr_rebuild")!)
        // The last pass's pipeline as the decoder compiled it, for the tile it dispatches below.
        let drbPipe = demosaic.demosaicRebuild
        let tile = BayerDemosaic.tile
        let threads = MTLSize(width: tile, height: tile, depth: 1)
        func groups(_ w: Int, _ h: Int) -> MTLSize { MTLSize(width: (w + tile - 1) / tile, height: (h + tile - 1) / tile, depth: 1) }

        let stageDR = try timeGPU { cb in
            let enc = cb.makeComputeCommandEncoder()!
            var p = p250
            enc.setComputePipelineState(drPipe)
            enc.setBuffer(mosaic, offset: 0, index: 0)
            enc.setBytes(&p, length: MemoryLayout<BayerDemosaic.Parameters>.size, index: 1)
            enc.setTexture(reduced[0].texture, index: 0)
            // A square tile a group, a thread a pixel, as BayerDemosaic dispatches it.
            enc.dispatchThreadgroups(groups(sizes[0].width, sizes[0].height), threadsPerThreadgroup: threads)
            enc.endEncoding()
            return reduced
        }
        let stageReduce = try timeGPU { cb in
            let enc = cb.makeComputeCommandEncoder()!
            enc.setComputePipelineState(rPipe)
            for l in 1..<sizes.count {
                enc.setTexture(reduced[l - 1].texture, index: 0)
                enc.setTexture(reduced[l].texture, index: 1)
                enc.dispatchPixels(rPipe, width: sizes[l].width, height: sizes[l].height)
            }
            enc.endEncoding()
            return reduced
        }
        let stageRebuild = try timeGPU { cb in
            let enc = cb.makeComputeCommandEncoder()!
            enc.setComputePipelineState(rbPipe)
            for l in stride(from: sizes.count - 1, through: 1, by: -1) {
                var lv = l250[l]
                enc.setTexture(reduced[l - 1].texture, index: 0)
                enc.setTexture(reduced[l].texture, index: 1)
                enc.setTexture(l == sizes.count - 1 ? reduced[l].texture : rebuilt[l].texture, index: 2)
                enc.setTexture(rebuilt[l - 1].texture, index: 3)
                enc.setBytes(&lv, length: MemoryLayout<BayerDemosaic.NoiseLevel>.size, index: 0)
                enc.dispatchThreadgroups(groups(sizes[l - 1].width, sizes[l - 1].height), threadsPerThreadgroup: threads)
            }
            enc.endEncoding()
            return reduced + rebuilt
        }
        let stageDRB = try timeGPU { cb in
            let enc = cb.makeComputeCommandEncoder()!
            var p = p250, lv = l250[0]
            enc.setComputePipelineState(drbPipe)
            enc.setBuffer(mosaic, offset: 0, index: 0)
            enc.setBytes(&p, length: MemoryLayout<BayerDemosaic.Parameters>.size, index: 1)
            enc.setBytes(&lv, length: MemoryLayout<BayerDemosaic.NoiseLevel>.size, index: 2)
            enc.setTexture(reduced[0].texture, index: 0)
            enc.setTexture(rebuilt[0].texture, index: 1)
            enc.setTexture(out.texture, index: 2)
            enc.dispatchThreadgroups(demosaic.rebuildGroups(Int(p.width), Int(p.height)),
                                     threadsPerThreadgroup: demosaic.rebuildThreads)
            enc.endEncoding()
            return reduced + rebuilt
        }

        print(String(format: "BENCH GPU demosaic_bayer (plain):  %7.3f ms", plainMS))
        print(String(format: "BENCH GPU NR ISO250 total:         %7.3f ms (demosaic_reduce=%.3f, reduce=%.3f, rebuild=%.3f, demosaic_rebuild=%.3f)",
                     nr250MS, stageDR, stageReduce, stageRebuild, stageDRB))
        print(String(format: "BENCH GPU NR ISO3200 (gain):       %7.3f ms", nr3200MS))
        print(String(format: "BENCH GPU NR ISO12800 (impulse):   %7.3f ms", nr12800MS))
        if let lensMS {
            print(String(format: "BENCH GPU NR ISO250 + lens_warp:   %7.3f ms (lens overhead=%.3f)", lensMS, lensMS - nr250MS))
        } else {
            print("BENCH GPU NR ISO250 + lens_warp:   skipped (the frame has no lens correction)")
        }
    }

    private func benchmarkBracketMerge(gpu: GPU, baseURL: URL, inHouse: InHouseDecoder) throws {
        var opt = DecodeOptions()
        opt.maxLongSide = 2048
        opt.lensCorrection = false
        let base = try inHouse.decode(baseURL, options: opt)
        let merger = try BracketMerge(gpu: gpu)
        let clip = BracketMerge.neutralClip
        let idMembers = [
            BracketMerge.Member(stops: -1, isIdentity: true, iso: 250, clip: clip),
            BracketMerge.Member(stops: 0, isIdentity: true, iso: 250, clip: clip),
            BracketMerge.Member(stops: 1, isIdentity: true, iso: 250, clip: clip),
        ]
        let idMS = try Self.measureMS(warmup: 2, runs: 7) {
            _ = try merger.merge(base: 1, members: idMembers, wantsMoved: true) { _ in base }
        }
        let shiftH: [Double] = [1, 0, 0.002, 0, 1, -0.001, 0, 0, 1]
        let warpMembers = [
            BracketMerge.Member(stops: -1, toMember: shiftH, isIdentity: false, iso: 250, clip: clip),
            BracketMerge.Member(stops: 0, isIdentity: true, iso: 250, clip: clip),
            BracketMerge.Member(stops: 1, toMember: shiftH, isIdentity: false, iso: 250, clip: clip),
        ]
        let warpMS = try Self.measureMS(warmup: 2, runs: 7) {
            _ = try merger.merge(base: 1, members: warpMembers, wantsMoved: true) { _ in base }
        }
        print(String(format: "BENCH BracketMerge 2048 identity:  %7.3f ms", idMS))
        print(String(format: "BENCH BracketMerge 2048 warped:    %7.3f ms", warpMS))
    }

    private func benchmarkAppleRaw(gpu: GPU) throws {
        let apple = AppleRawDecoder(gpu: gpu, contextPerDecode: true)
        let resize = try AreaResize(gpu: gpu)
        var opt8 = DecodeOptions()
        opt8.appleDecoder = .classic
        opt8.maxLongSide = 960
        let raw8ScaledMS = try Self.measureMS(warmup: 1, runs: 3) {
            _ = try apple.decode(Self.lossless, options: opt8)
        }
        var opt8Tiled = DecodeOptions()
        opt8Tiled.appleDecoder = .classic
        opt8Tiled.tileSize = 768
        let raw8TiledMS = try Self.measureMS(warmup: 1, runs: 3) {
            _ = try apple.decode(Self.lossless, options: opt8Tiled, areaResizedTo: (2048, 1365), using: resize, stopped: { false })
        }
        var opt9 = DecodeOptions()
        opt9.appleDecoder = .learned
        opt9.maxLongSide = 960
        let raw9ScaledMS = try Self.measureMS(warmup: 1, runs: 3) {
            _ = try apple.decode(Self.lossless, options: opt9)
        }
        var opt9Tiled = DecodeOptions()
        opt9Tiled.appleDecoder = .learned
        opt9Tiled.learnedTileSize = 768
        let raw9TiledMS = try Self.measureMS(warmup: 1, runs: 2) {
            _ = try apple.decode(Self.lossless, options: opt9Tiled, areaResizedTo: (2048, 1365), using: resize, stopped: { false })
        }
        print(String(format: "BENCH AppleRaw RAW8 960px:         %7.3f ms", raw8ScaledMS))
        print(String(format: "BENCH AppleRaw RAW8 tiled 2048px:  %7.3f ms", raw8TiledMS))
        print(String(format: "BENCH AppleRaw RAW9 960px:         %7.3f ms", raw9ScaledMS))
        print(String(format: "BENCH AppleRaw RAW9 tiled 2048px:  %7.3f ms", raw9TiledMS))
    }
}

/// The faster `ExposureAnalyzer` and `SequenceDescriptor` against `ReferenceAnalyzer`, the code they replaced, bit for bit:
/// frames with clipped light, light that is not finite, light past the frame, noise taken out, and every option of the analysis.
@Suite struct ExposureAnalysisParityTests {
    /// A deterministic generator, so a failure repeats.
    struct Mix {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
        mutating func unit() -> Float { Float(next() >> 40) / Float(1 << 24) }
    }

    /// A frame of `kind`: 0 smooth light in log space, 1 a palette of a few tones (equal levels in the sort), 2 the same with
    /// clipped highlights and light that is not finite, 3 dark noise about black with negatives, 4 one flat clipped field.
    static func frame(_ width: Int, _ height: Int, kind: Int, seed: UInt64, extra: Int = 0) -> [Float16] {
        var mix = Mix(state: seed)
        var pixels = [Float16](repeating: 0, count: (width * height + extra) * 4)
        let palette: [SIMD3<Float>] = [SIMD3(0.18, 0.18, 0.18), SIMD3(0.04, 0.045, 0.05), SIMD3(0.2, 0.18, 0.16),
                                       SIMD3(0.09, 0.3, 0.06), SIMD3(0.82, 0.7, 0.65), SIMD3(0.5, 0.25, 0.04), .zero]
        for p in 0..<(width * height + extra) {
            let x = p % max(width, 1), y = p / max(width, 1)
            var v: SIMD3<Float>
            switch kind {
            case 0:
                let level = -9 + 13 * (Float(x) / Float(max(width, 1)) * 0.6 + Float(y) / Float(max(height, 1)) * 0.4) + mix.unit() - 0.5
                let cast = SIMD3<Float>(mix.unit() - 0.5, mix.unit() - 0.5, mix.unit() - 0.5) * 1.5
                v = SIMD3(exp2(level + cast.x), exp2(level + cast.y), exp2(level + cast.z))
            case 1:
                v = palette[Int(mix.next() % UInt64(palette.count))]
            case 2:
                v = palette[(x / 3 + y / 5) % palette.count] * (1 + 0.01 * Float(mix.next() % 4))
                let r = mix.next() % 1000
                if r < 40 { v = SIMD3(repeating: 30) }
                else if r < 45 { v = SIMD3(31, 29.5, 30.25) }
                else if r < 48 { v.x = .nan }
                else if r < 50 { v.y = .infinity }
                else if r < 51 { v.z = -.infinity }
                else if r < 53 { v = SIMD3(repeating: 65504) }
            case 3:
                v = SIMD3(mix.unit() - 0.4, mix.unit() - 0.45, mix.unit() - 0.5) * 0.004
            default:
                v = SIMD3(repeating: 4)
            }
            pixels[4 * p] = Float16(v.x); pixels[4 * p + 1] = Float16(v.y); pixels[4 * p + 2] = Float16(v.z)
            pixels[4 * p + 3] = mix.next() % 7 == 0 ? .nan : 1
        }
        return pixels
    }

    static let sizes: [(Int, Int)] = [(960, 640), (640, 960), (961, 643), (480, 320), (241, 3), (3, 241),
                                      (1000, 3), (7, 5), (1, 1), (2, 1), (16, 16), (239, 161)]
    static let noise = DecodedNoise(read: SIMD3(2e-6, 1e-6, 3e-6), shot: SIMD3(2e-4, 1e-4, 3e-4))

    func expectSame(_ a: ExposureAnalyzer.Grid, _ b: ExposureAnalyzer.Grid, _ label: String) {
        #expect(a.width == b.width && a.height == b.height && a.step == b.step, "\(label)")
        #expect(a.frameWidth == b.frameWidth && a.frameHeight == b.frameHeight, "\(label)")
        #expect(a.light.map { $0.x.bitPattern } == b.light.map { $0.x.bitPattern }, "\(label) light r")
        #expect(a.light.map { $0.y.bitPattern } == b.light.map { $0.y.bitPattern }, "\(label) light g")
        #expect(a.light.map { $0.z.bitPattern } == b.light.map { $0.z.bitPattern }, "\(label) light b")
        #expect(a.all.map { $0.x.bitPattern } == b.all.map { $0.x.bitPattern }, "\(label) all r")
        #expect(a.all.map { $0.y.bitPattern } == b.all.map { $0.y.bitPattern }, "\(label) all g")
        #expect(a.all.map { $0.z.bitPattern } == b.all.map { $0.z.bitPattern }, "\(label) all b")
        #expect(a.unclipped.map(\.bitPattern) == b.unclipped.map(\.bitPattern), "\(label) unclipped")
        #expect(a.weight.map(\.bitPattern) == b.weight.map(\.bitPattern), "\(label) weight")
    }

    func expectSame(_ a: ExposureAnalysis, _ b: ExposureAnalysis, _ label: String) {
        #expect(a.meanStops.bitPattern == b.meanStops.bitPattern, "\(label) mean \(a.meanStops) \(b.meanStops)")
        #expect(a.validWeight.bitPattern == b.validWeight.bitPattern, "\(label) valid")
        #expect(a.histogram.map(\.bitPattern) == b.histogram.map(\.bitPattern), "\(label) histogram")
        #expect(a.grayEstimate.map(\.bitPattern) == b.grayEstimate.map(\.bitPattern), "\(label) gray \(a.grayEstimate) \(b.grayEstimate)")
        #expect(a.version == b.version && a.faces == b.faces, "\(label)")
    }

    func expectSame(_ a: SequenceDescriptor, _ b: (width: Int, height: Int, rgb: [Float], unclipped: [Float], detail: [Float]),
                    _ label: String) {
        #expect(a.width == b.width && a.height == b.height, "\(label)")
        #expect(a.rgb.map(\.bitPattern) == b.rgb.map(\.bitPattern), "\(label) rgb")
        #expect(a.unclipped.map(\.bitPattern) == b.unclipped.map(\.bitPattern), "\(label) unclipped")
        #expect(a.detail.map(\.bitPattern) == b.detail.map(\.bitPattern), "\(label) detail")
    }

    @Test(arguments: 0..<5)
    func gridsAnalysesAndDescriptorsKeepTheirBits(kind: Int) {
        for (n, (width, height)) in Self.sizes.enumerated() {
            for extra in n % 3 == 0 ? [0, 3] : [0] {
                let pixels = Self.frame(width, height, kind: kind, seed: UInt64(1000 * kind + n), extra: extra)
                for noise in [nil, Self.noise] as [DecodedNoise?] {
                    for clipFloor in [ExposureAnalyzer.clipFloorStops, -2, 9] as [Float] {
                        let label = "kind \(kind) \(width)x\(height)+\(extra) noise \(noise != nil) clip \(clipFloor)"
                        let fast = ExposureAnalyzer.grid(pixels: pixels, width: width, height: height, noise: noise, clipFloorStops: clipFloor)
                        let slow = ReferenceAnalyzer.grid(pixels: pixels, width: width, height: height, noise: noise, clipFloorStops: clipFloor)
                        expectSame(fast, slow, label)
                        let expectedAnalysis = ReferenceAnalyzer.analyze(grid: slow)
                        let expectedDescriptor = ReferenceAnalyzer.descriptor(grid: slow)
                        expectSame(ExposureAnalyzer.analyze(grid: fast), expectedAnalysis, label)
                        expectSame(SequenceDescriptor(grid: fast), expectedDescriptor, label)
                        let stops = ExposureAnalyzer.luminanceStops(fast)
                        expectSame(ExposureAnalyzer.analyze(grid: fast, allStops: stops), expectedAnalysis, "\(label) shared")
                        expectSame(SequenceDescriptor(grid: fast, noise: noise, stops: stops), expectedDescriptor, "\(label) shared")
                    }
                }
                let points = ExposureAnalyzer.grid(pixels: pixels, width: width, height: height, sampling: .points)
                expectSame(points, ReferenceAnalyzer.grid(pixels: pixels, width: width, height: height, sampling: .points), "points")
            }
        }
    }

    @Test(arguments: 0..<5)
    func everyAnalysisOptionKeepsItsBits(kind: Int) {
        let gamuts: [GrayGamut?] = [.plausibleLight, nil, GrayGamut(redBlue: -0.5...0.5, greenMagenta: 0.2)]
        for (width, height) in [(960, 640), (241, 3), (16, 16)] {
            let pixels = Self.frame(width, height, kind: kind, seed: UInt64(77 + kind))
            let grid = ExposureAnalyzer.grid(pixels: pixels, width: width, height: height)
            for floorStops: Float in [-5, -3, -8, 2] {
                for gamut in gamuts {
                    for fallback in [true, false] {
                        let label = "kind \(kind) \(width)x\(height) floor \(floorStops) gamut \(String(describing: gamut)) \(fallback)"
                        expectSame(ExposureAnalyzer.analyze(grid: grid, floorStops: floorStops, grayGamut: gamut, grayGamutFallback: fallback),
                                   ReferenceAnalyzer.analyze(grid: grid, floorStops: floorStops, grayGamut: gamut, grayGamutFallback: fallback),
                                   label)
                    }
                }
            }
        }
    }

    /// Hand-made grids: levels that tie, that are not a number, minus zero and infinite light, cells without weight.
    @Test func handMadeGridsKeepTheirBits() {
        var mix = Mix(state: 5)
        for count in [0, 1, 255, 256, 257, 5000, 38_400] {
            for variant in 0..<4 {
                var light: [SIMD3<Float>] = [], all: [SIMD3<Float>] = [], unclipped: [Float] = [], weight: [Float] = []
                for i in 0..<count {
                    let tone = Float(1 + Int(mix.next() % 5)) * 0.03
                    var v = variant == 1 ? SIMD3(repeating: tone) : SIMD3(mix.unit(), mix.unit(), mix.unit()) * 0.5
                    if variant == 2 && i % 97 == 0 { v = SIMD3(.nan, 0.1, 0.1) }
                    if variant == 3 && i % 89 == 0 { v = SIMD3(.infinity, .infinity, .infinity) }
                    if variant == 3 && i % 83 == 0 { v = SIMD3(-0.0, -0.0, -0.0) }
                    if variant == 3 && i % 79 == 0 { v = SIMD3(0.18 * exp2(-5), 0.18 * exp2(-5), 0.18 * exp2(-5)) }
                    light.append(v); all.append(v * (variant == 0 ? 1.02 : 1))
                    unclipped.append(i % 11 == 0 ? 0 : i % 7 == 0 ? 0.5 : 1)
                    weight.append(i % 13 == 0 ? 0 : [1, 0.5, 0.25][i % 3])
                }
                let side = max(1, Int(Double(count).squareRoot()))
                let width = count == 0 ? 0 : side, height = count == 0 ? 0 : count / side
                let used = width * height
                let grid = ExposureAnalyzer.Grid(width: width, height: height, step: 4, frameWidth: 4 * width, frameHeight: 4 * height,
                                                 light: Array(light.prefix(count)), all: Array(all.prefix(count)),
                                                 unclipped: Array(unclipped.prefix(count)), weight: Array(weight.prefix(count)))
                expectSame(ExposureAnalyzer.analyze(grid: grid), ReferenceAnalyzer.analyze(grid: grid), "hand \(count) \(variant)")
                let square = ExposureAnalyzer.Grid(width: width, height: height, step: 4, frameWidth: 4 * width, frameHeight: 4 * height,
                                                   light: Array(light.prefix(used)), all: Array(all.prefix(used)),
                                                   unclipped: Array(unclipped.prefix(used)), weight: Array(weight.prefix(used)))
                expectSame(SequenceDescriptor(grid: square), ReferenceAnalyzer.descriptor(grid: square), "hand descriptor \(count) \(variant)")
            }
        }
    }

    /// `measure`, which reads its texture in bands at once, gives what the reference gives of the texture's pixels.
    @Test func measureReadsWhatTheReferenceReads() throws {
        let gpu = try GPU()
        for (kind, (width, height)) in [(0, (960, 640)), (2, (640, 960)), (2, (961, 643)), (1, (7, 5)), (4, (2048, 1365))] {
            let pixels = Self.frame(width, height, kind: kind, seed: UInt64(31 + kind))
            let texture = try gpu.texturePool.acquire(width: width, height: height)
            pixels.withUnsafeBytes { texture.texture.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0,
                                                             withBytes: $0.baseAddress!, bytesPerRow: width * 8) }
            let linear = LinearFrame(image: texture, decoderVersion: "test", scale: 1)
            let read = ExposureAnalyzer.pixels(of: linear.texture)
            #expect(read.map(\.bitPattern) == pixels.map(\.bitPattern))
            let measured = ExposureAnalyzer.measure(linear)
            let grid = ReferenceAnalyzer.grid(pixels: pixels, width: width, height: height)
            expectSame(ExposureAnalyzer.grid(texture: linear.texture), grid, "texture \(kind)")
            for noise in [nil, Self.noise] as [DecodedNoise?] {
                let made = ExposureAnalyzer.gridAndStops(texture: linear.texture, noise: noise, clipFloorStops: ExposureAnalyzer.clipFloorStops)
                expectSame(made.grid, ReferenceAnalyzer.grid(pixels: pixels, width: width, height: height, noise: noise), "stops grid \(kind)")
                #expect(made.stops.map(\.bitPattern) == ExposureAnalyzer.luminanceStops(made.grid).map(\.bitPattern), "stops \(kind)")
            }
            expectSame(measured.analysis, ReferenceAnalyzer.analyze(grid: grid), "measure \(kind)")
            expectSame(measured.descriptor, ReferenceAnalyzer.descriptor(grid: grid), "measure \(kind)")
        }
    }

    @Test func theLevelSortIsTheStableSort() {
        var mix = Mix(state: 9)
        for n in [0, 1, 255, 256, 300, 4096, 40_000] {
            for distinct in [1, 3, 50, 1 << 20] {
                var samples = (0..<n).map { i in
                    ExposureAnalyzer.LevelSample(value: Float(Int(mix.next() % UInt64(distinct))) * 0.37 - 3, weight: Float(i))
                }
                if n > 10 { samples[3].value = -0.0; samples[4].value = 0; samples[5].value = .infinity; samples[6].value = -.infinity }
                var expected = samples
                expected.sort { $0.value < $1.value }
                ExposureAnalyzer.sortByLevel(&samples)
                #expect(samples.map(\.value.bitPattern) == expected.map(\.value.bitPattern), "\(n) \(distinct)")
                #expect(samples.map(\.weight) == expected.map(\.weight), "\(n) \(distinct)")
            }
        }
    }
}
/// `ExposureAnalyzer` and `SequenceDescriptor` as they were before they were made faster (c4850806), verbatim:
/// the oracle the faster ones must match bit for bit.
enum ReferenceAnalyzer {
    static func grid(pixels: [Float16], width: Int, height: Int, sampling: ExposureAnalyzer.Sampling = .cells,
                            noise: DecodedNoise? = nil,
                            clipFloorStops: Float = ExposureAnalyzer.clipFloorStops) -> ExposureAnalyzer.Grid {
        let step = max(1, max(width, height) / ExposureAnalyzer.samplesOnLongSide)
        // Only pixels with finite RGB contribute to a cell's light and exposure weight.
        func finite(_ v: SIMD3<Float>) -> Bool { v.x.isFinite && v.y.isFinite && v.z.isFinite }
        var brightest: Float = 0
        for index in stride(from: 0, to: pixels.count, by: 4) {
            let v = SIMD3(Float(pixels[index]), Float(pixels[index + 1]), Float(pixels[index + 2]))
            if finite(v) { brightest = max(brightest, v.max()) }
        }
        // A frame whose brightest light could not have clipped keeps all of it.
        let clip = brightest >= 0.18 * exp2(clipFloorStops) ? brightest * 0.97 : .infinity
        // The samples sit at step / 2 and every step after, as many as fit, and one at least on a
        // side narrower than half a step.
        let columns = width < 1 ? 0 : max(1, width > step / 2 ? (width - step / 2 + step - 1) / step : 0)
        let rows = height < 1 ? 0 : max(1, height > step / 2 ? (height - step / 2 + step - 1) / step : 0)
        var grid = ExposureAnalyzer.Grid(width: columns, height: rows, step: step, frameWidth: width, frameHeight: height,
                        light: [], all: [], unclipped: [], weight: [])
        let count = columns * rows
        grid.light.reserveCapacity(count); grid.all.reserveCapacity(count)
        grid.unclipped.reserveCapacity(count); grid.weight.reserveCapacity(count)
        let cx = Float(width - 1) / 2, cy = Float(height - 1) / 2
        func rgb(_ x: Int, _ y: Int) -> SIMD3<Float> {
            let i = (y * width + x) * 4
            return SIMD3(Float(pixels[i]), Float(pixels[i + 1]), Float(pixels[i + 2]))
        }
        for row in 0..<rows {
            for column in 0..<columns {
                let x = min(column * step + step / 2, width - 1), y = min(row * step + step / 2, height - 1)
                let dx = (Float(x) - cx) / max(cx, 1), dy = (Float(y) - cy) / max(cy, 1)
                let radius = (dx * dx + dy * dy).squareRoot()
                let weight: Float = radius < 1.0 / 3 ? 1 : radius < 2.0 / 3 ? 0.5 : 0.25
                var all = SIMD3<Float>(repeating: 0), kept = SIMD3<Float>(repeating: 0), n: Float = 0, k: Float = 0
                switch sampling {
                case .points:
                    let v = rgb(x, y)
                    if finite(v) {
                        all = v; n = 1
                        if v.max() < clip { kept = v; k = 1 }
                    }
                case .cells:
                    for yy in (row * step)..<min(row * step + step, height) {
                        for xx in (column * step)..<min(column * step + step, width) {
                            let v = rgb(xx, yy)
                            guard finite(v) else { continue }
                            all += v; n += 1
                            if v.max() < clip { kept += v; k += 1 }
                        }
                    }
                }
                var light = k > 0 ? kept / k : SIMD3<Float>(repeating: 0)
                grid.weight.append(n > 0 ? weight : 0)
                n = max(n, 1)
                all /= n
                if let noise {
                    if k > 0 { light = noise.unlifted(light) }
                    all = noise.unlifted(all)
                }
                grid.light.append(light)
                grid.all.append(all)
                grid.unclipped.append(k / n)
            }
        }
        return grid
    }

    static func analyze(grid: ExposureAnalyzer.Grid, floorStops: Float = ExposureAnalyzer.floorStops,
                               grayGamut: GrayGamut? = .plausibleLight,
                               grayGamutFallback: Bool = true) -> ExposureAnalysis {
        let floor = 0.18 * exp2(floorStops)
        struct Sample { var value: Float; var weight: Float }
        var histogram = [Float](repeating: 0, count: ExposureAnalysis.histogramBins)
        let midLow: Float = 0.18 * exp2(-4), midHigh: Float = 0.18 * exp2(3)
        var samples: [Sample] = []
        samples.reserveCapacity(grid.light.count)
        var totalWeight: Float = 0
        for index in grid.light.indices {
            let weight = grid.weight[index]
            guard weight > 0 else { continue }
            totalWeight += weight
            let lowest = 0.18 * exp2(ExposureAnalysis.histogramLowStops)
            let stops = log2(max((grid.all[index] * Rec2020.luma).sum(), lowest)) - log2(0.18)
            let bin = stops.isFinite ? Int((stops - ExposureAnalysis.histogramLowStops) / ExposureAnalysis.histogramBinStops)
                : ExposureAnalysis.histogramBins - 1
            histogram[min(max(bin, 0), ExposureAnalysis.histogramBins - 1)] += weight
            let share = grid.unclipped[index]
            guard share > 0 else { continue }
            let rgb = grid.light[index]
            let luminance = (rgb * Rec2020.luma).sum()
            samples.append(Sample(value: log2(max(luminance, floor)), weight: weight * share))
        }
        // A frame clipped everywhere is measured from all its finite light.
        var used = samples
        if used.isEmpty {
            used = zip(grid.all, grid.weight).compactMap { rgb, weight in
                guard weight > 0 else { return nil }
                return Sample(value: log2(max((rgb * Rec2020.luma).sum(), floor)), weight: 1)
            }
        }
        let usedWeight = used.reduce(0) { $0 + $1.weight }
        guard usedWeight > 0 else { return ExposureAnalysis(meanStops: 0, validWeight: 0) }

        used.sort { $0.value < $1.value }
        let lower = usedWeight * ExposureAnalyzer.darkTrim, upper = usedWeight * (1 - ExposureAnalyzer.brightTrim)
        var cumulative: Float = 0, sum: Float = 0, kept: Float = 0
        let midLowLog2 = log2(midLow)
        var litWeight: Float = 0
        for sample in used {
            // The part of this sample's weight that lies between the two trims.
            let start = max(cumulative, lower), end = min(cumulative + sample.weight, upper)
            if end > start {
                sum += sample.value * (end - start)
                kept += end - start
            }
            cumulative += sample.weight
            if sample.value > midLowLog2 { litWeight += sample.weight }
        }
        let mean = kept > 0 ? sum / kept : used[used.count / 2].value
        let histogramTotal = histogram.reduce(0, +)
        let capTarget = (litWeight > 0 ? litWeight : usedWeight) * 0.90
        var capCumulative: Float = 0
        var capLog2 = used[used.count - 1].value
        for sample in used where litWeight == 0 || sample.value > midLowLog2 {
            capCumulative += sample.weight
            if capCumulative >= capTarget {
                capLog2 = sample.value
                break
            }
        }
        let brightCap = min(midHigh, exp2(capLog2))
        let useDeepWarm = grayGamut == .plausibleLight && grayGamutFallback
        let logMidGray = log2(0.18 as Double)
        func accumulate(low: Float) -> (gamutSum: SIMD3<Double>, gamutLum: Double, gamutArea: Double,
                                        deepSum: SIMD3<Double>, deepLum: Double, deepArea: Double,
                                        allSum: SIMD3<Double>, allLum: Double, allArea: Double) {
            var gamutSum = SIMD3<Double>(repeating: 0), gamutLum: Double = 0, gamutArea: Double = 0
            var deepSum = SIMD3<Double>(repeating: 0), deepLum: Double = 0, deepArea: Double = 0
            var allSum = SIMD3<Double>(repeating: 0), allLum: Double = 0, allArea: Double = 0
            for index in grid.light.indices {
                let cellWeight = grid.weight[index], share = grid.unclipped[index]
                guard cellWeight > 0, share > 0 else { continue }
                let rgb = grid.light[index]
                let luminance = (rgb * Rec2020.luma).sum()
                guard luminance > low && luminance < midHigh && rgb.min() > 0 else { continue }
                let area = Double(cellWeight * share)
                let lumWeight = area * Double(min(luminance, brightCap)).squareRoot()
                let logRGB = SIMD3<Double>(log2(Double(rgb.x)) - logMidGray,
                                           log2(Double(rgb.y)) - logMidGray,
                                           log2(Double(rgb.z)) - logMidGray)
                allSum += logRGB * lumWeight
                allLum += lumWeight
                allArea += area
                if grayGamut?.contains(rgb) ?? true {
                    gamutSum += logRGB * lumWeight
                    gamutLum += lumWeight
                    gamutArea += area
                }
                if useDeepWarm && GrayGamut.containsDeepWarm(rgb) {
                    deepSum += logRGB * lumWeight
                    deepLum += lumWeight
                    deepArea += area
                }
            }
            return (gamutSum, gamutLum, gamutArea, deepSum, deepLum, deepArea, allSum, allLum, allArea)
        }
        var acc = accumulate(low: midLow)
        let darkFloor = min(midLow, 0.18 * exp2(floorStops))
        if !samples.isEmpty && darkFloor < midLow && acc.allArea < 0.15 * Double(usedWeight) {
            let extended = accumulate(low: darkFloor)
            if extended.allArea > acc.allArea { acc = extended }
        }
        var gray: [Float] = []
        if acc.gamutLum > 0 {
            var estimate = acc.gamutSum / acc.gamutLum
            if useDeepWarm && acc.deepLum > 0 && acc.deepArea > 1.5 * acc.gamutArea && acc.allArea > 0 {
                let share = acc.gamutArea / acc.allArea
                let t = min(max((0.20 - share) / (0.20 - 0.10), 0), 1)
                let blend = t * t * (3 - 2 * t)
                if blend > 0 {
                    let deep = acc.deepSum / acc.deepLum
                    estimate += (deep - estimate) * blend
                }
            }
            gray = [Float(estimate.x), Float(estimate.y), Float(estimate.z)]
        } else if grayGamutFallback && acc.allLum > 0 {
            let estimate = useDeepWarm && acc.deepLum > 0 ? acc.deepSum / acc.deepLum : acc.allSum / acc.allLum
            gray = [Float(estimate.x), Float(estimate.y), Float(estimate.z)]
        }
        if !gray.allSatisfy(\.isFinite) { gray = [] }
        return ExposureAnalysis(meanStops: mean - log2(0.18), validWeight: samples.isEmpty ? 0 : usedWeight / totalWeight,
                                histogram: histogramTotal > 0 ? histogram.map { $0 / histogramTotal } : histogram,
                                grayEstimate: gray)
    }

    static func descriptor(grid: ExposureAnalyzer.Grid) -> (width: Int, height: Int, rgb: [Float], unclipped: [Float], detail: [Float]) {
        var width = 0, height = 0
        var rgb: [Float], unclipped: [Float], detail: [Float]
        let gridWidth = grid.width, gridHeight = grid.height
        if gridWidth < 1 || gridHeight < 1 {
            (width, height) = (0, 0)
        } else if max(gridWidth, gridHeight) <= SequenceDescriptor.longSide {
            (width, height) = (gridWidth, gridHeight)
        } else {
            // The short side, rounded half up in integers.
            let long = max(gridWidth, gridHeight), short = min(gridWidth, gridHeight)
            let side = max(1, (2 * SequenceDescriptor.longSide * short + long) / (2 * long))
            (width, height) = gridWidth >= gridHeight ? (SequenceDescriptor.longSide, side) : (side, SequenceDescriptor.longSide)
        }
        let count = width * height
        rgb = []; unclipped = []; detail = []
        rgb.reserveCapacity(count * 3); unclipped.reserveCapacity(count); detail.reserveCapacity(count)
        let floor = 0.18 * exp2(ExposureAnalyzer.floorStops)
        let stops = grid.all.map { log2(max(($0 * Rec2020.luma).sum(), floor)) }
        for v in 0..<height {
            let rows = SequenceDescriptor.gridSpan(v, of: height, over: gridHeight)
            for u in 0..<width {
                let columns = SequenceDescriptor.gridSpan(u, of: width, over: gridWidth)
                let n = Float(rows.count * columns.count)
                var light = SIMD3<Float>(repeating: 0), share: Float = 0, offset: Float = 0
                // The spread is taken about the block's first cell, so a flat block's is exactly zero.
                let first = stops[rows.lowerBound * gridWidth + columns.lowerBound]
                for row in rows {
                    for column in columns {
                        let index = row * gridWidth + column
                        light += grid.all[index]
                        share += grid.unclipped[index]
                        offset += stops[index] - first
                    }
                }
                let mean = offset / n
                var spread: Float = 0
                for row in rows {
                    for column in columns {
                        let d = stops[row * gridWidth + column] - first - mean
                        spread += d * d
                    }
                }
                light /= n
                rgb.append(light.x); rgb.append(light.y); rgb.append(light.z)
                unclipped.append(share / n)
                detail.append((spread / n).squareRoot())
            }
        }
        return (width, height, rgb, unclipped, detail)
    }
}

/// `ARWFrameInfo.captureDate`'s integer path against the calendar it stands in for.
@Suite struct CaptureDateParityTests {
    static func calendarDate(_ text: String, subseconds: String?) -> Date? {
        let parts = text.split(whereSeparator: { $0 == ":" || $0 == " " }).compactMap { Int($0) }
        guard parts.count == 6 else { return nil }
        var components = DateComponents(year: parts[0], month: parts[1], day: parts[2],
                                         hour: parts[3], minute: parts[4], second: parts[5])
        components.timeZone = TimeZone(secondsFromGMT: 0)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        guard let date = calendar.date(from: components) else { return nil }
        guard let digits = subseconds?.trimmingCharacters(in: .whitespaces), !digits.isEmpty,
              digits.utf8.allSatisfy({ (0x30...0x39).contains($0) }),
              let fraction = Double("0." + digits), (0..<1).contains(fraction) else { return date }
        return date.addingTimeInterval(fraction)
    }

    @Test func theIntegerPathIsTheCalendars() {
        var mix = ExposureAnalysisParityTests.Mix(state: 3)
        var texts = ["2023:10:19 16:13:48", "1600:01:01 00:00:00", "1599:12:31 23:59:59", "2000:02:29 12:00:00",
                     "1900:02:29 12:00:00", "2023:02:29 00:00:00", "2023:13:01 00:00:00", "2023:00:10 00:00:00",
                     "2023:10:00 00:00:00", "2023:10:19 24:00:00", "2023:10:19 16:60:00", "2023:10:19 16:13:60",
                     "2023:10:19  16:13:48", " 2023:10:19 16:13:48", "2023:10:19 16:13:48 ", "2023:10:19 16:13:48Z",
                     "2023:10:19 16:13", "2023:10:19 16:13:48:00", "+2023:10:19 16:13:48", "2023:-1:19 16:13:48",
                     "0000:00:00 00:00:00", "    :  :     :  :  ", "", "9999:12:31 23:59:59", "10000:01:01 00:00:00",
                     "2023:10:19 16:13:48 abc", "1582:10:10 00:00:00", "2023:1:2 3:4:5", "00002023:10:19 16:13:48"]
        for _ in 0..<3_000 {
            let year = 1590 + Int(mix.next() % 500), month = Int(mix.next() % 14), day = Int(mix.next() % 33)
            let hour = Int(mix.next() % 25), minute = Int(mix.next() % 61), second = Int(mix.next() % 61)
            texts.append(String(format: "%04d:%02d:%02d %02d:%02d:%02d", year, month, day, hour, minute, second))
        }
        let fractions: [String?] = [nil, "776", "0", " 5 ", "99999999999999999999", "12a", "", "\u{00A0}3"]
        for text in texts {
            for fraction in fractions {
                let fast = ARWFrameInfo.captureDate(text, subseconds: fraction)
                let slow = Self.calendarDate(text, subseconds: fraction)
                #expect(fast?.timeIntervalSinceReferenceDate.bitPattern == slow?.timeIntervalSinceReferenceDate.bitPattern,
                        "\(text) \(String(describing: fraction))")
            }
        }
    }
}


/// Writes every decode, analysis and merge this pass touches, hashed and as raw bytes, to `ARGENT_OUTPUT_DUMP`, so two
/// builds' outputs can be compared bit for bit. Uses only what both builds have.
@Suite(.serialized) struct OutputDump {
    static var directory: String? { ProcessInfo.processInfo.environment["ARGENT_OUTPUT_DUMP"] }
    static let samples = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent("samples")
    static let names = ["ILCE-7M4_DSC06673_FullFrame-Raw-Uncompressed.ARW", "ILCE-7M4_DSC06674_FullFrame-LossLess-Compressed-Large.ARW",
                        "ILCE-7M4_DSC06675_FullFrame-LossLess-Compressed-Medium.ARW", "ILCE-7M4_DSC06676_FullFrame-LossLess-Compressed-Small.ARW",
                        "ILCE-7M4_DSC06677_FullFrame-Raw-Compressed.ARW"]

    static func fnv(_ bytes: UnsafeRawBufferPointer) -> String {
        var hash: UInt64 = 14695981039346656037
        for b in bytes { hash ^= UInt64(b); hash &*= 1099511628211 }
        return String(format: "%016llx", hash)
    }

    static func bytes(_ texture: MTLTexture) -> [UInt8] {
        let bpp = texture.pixelFormat == .r8Unorm ? 1 : texture.pixelFormat == .r16Float ? 2 : 8
        var out = [UInt8](repeating: 0, count: texture.width * texture.height * bpp)
        out.withUnsafeMutableBytes {
            texture.getBytes($0.baseAddress!, bytesPerRow: texture.width * bpp,
                             from: MTLRegionMake2D(0, 0, texture.width, texture.height), mipmapLevel: 0)
        }
        return out
    }

    @Test(.enabled(if: OutputDump.directory != nil))
    func dump() throws {
        let dir = URL(fileURLWithPath: Self.directory!)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var lines: [String] = []
        func record(_ key: String, _ value: String) { lines.append("\(key) = \(value)") }
        func save(_ key: String, _ bytes: [UInt8], keep: Bool) throws {
            record(key, bytes.withUnsafeBytes { Self.fnv($0) } + " (\(bytes.count) bytes)")
            if keep { try Data(bytes).write(to: dir.appendingPathComponent(key + ".bin")) }
        }
        let gpu = try GPU()
        let inHouse = try InHouseDecoder(gpu: gpu)
        for name in Self.names {
            let url = Self.samples.appendingPathComponent(name)
            record("layout \(name)", String(describing: try? ARWLayout.read(from: url)))
            let info = try? ARWFrameInfo.read(from: url)
            record("info \(name)", String(describing: info))
            record("info date \(name)", String(describing: info?.captureDate?.timeIntervalSinceReferenceDate.bitPattern))
            record("supports \(name)", "\(InHouseDecoder.supports(url))")
        }
        let lossless = Self.samples.appendingPathComponent(Self.names[1]), uncompressed = Self.samples.appendingPathComponent(Self.names[0])
        let raw = try SonyLosslessRaw.read(from: lossless)
        record("lossless raw", String(describing: raw))
        var mosaic = [UInt16](repeating: 0, count: raw.width * raw.height)
        let file = try Data(contentsOf: lossless, options: .alwaysMapped)
        try file.withUnsafeBytes { bytes in try mosaic.withUnsafeMutableBufferPointer { try raw.decodeTiles(bytes, into: $0.baseAddress!) } }
        record("lossless mosaic", mosaic.withUnsafeBytes { Self.fnv($0) })
        let noise = mosaic.withUnsafeBufferPointer { SensorNoise.estimate($0.baseAddress!, layout: raw.mosaicLayout) }
        record("lossless noise", "\(noise.shot.bitPattern) \(noise.read.bitPattern)")
        let uraw = try SonyUncompressedRaw.read(from: uncompressed)
        record("uncompressed raw", String(describing: uraw))
        var samples = [UInt16](repeating: 0, count: uraw.width * uraw.height)
        let fd = open(uncompressed.path, O_RDONLY)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(fd) }
        try samples.withUnsafeMutableBytes { try uraw.readSamples(from: fd, into: $0.baseAddress!) }
        record("uncompressed mosaic", samples.withUnsafeBytes { Self.fnv($0) })
        let unoise = samples.withUnsafeBufferPointer { SensorNoise.estimate($0.baseAddress!, layout: uraw.mosaicLayout) }
        record("uncompressed noise", "\(unoise.shot.bitPattern) \(unoise.read.bitPattern)")

        // The in-house decode under every option that picks another path.
        var configs: [(String, DecodeOptions)] = []
        var o = DecodeOptions(); configs.append(("default", o))
        o = DecodeOptions(); o.lensCorrection = false; configs.append(("nolens", o))
        o = DecodeOptions(); o.maxLongSide = 960; configs.append(("960", o))
        o = DecodeOptions(); o.maxLongSide = 2048; o.lensCorrection = false; configs.append(("2048nolens", o))
        o = DecodeOptions(); o.luminanceNoiseReduction = 0; o.colorNoiseReduction = 0; configs.append(("nonr", o))
        o = DecodeOptions(); o.luminanceNoiseReduction = 1; o.colorNoiseReduction = 1; configs.append(("strongnr", o))
        o = DecodeOptions(); o.luminanceNoiseReduction = 0.4; o.colorNoiseReduction = 0; o.lensCorrection = false; configs.append(("midnr", o))
        for (label, options) in configs {
            for (kind, url) in [("L", lossless), ("U", uncompressed)] {
                let frame = try inHouse.decode(url, options: options)
                try save("inhouse \(kind) \(label)", Self.bytes(frame.texture), keep: true)
            }
        }
        // The analysis, as the sheet measures.
        var sheet = DecodeOptions(); sheet.maxLongSide = 960
        let info = try ARWFrameInfo.read(from: lossless)
        for (kind, decoder) in [("inhouse", inHouse as RawDecoder), ("raw8", AppleRawDecoder(gpu: gpu) as RawDecoder)] {
            let frame = try decoder.decode(lossless, options: sheet)
            let measured = ExposureAnalyzer.measure(frame, workingSpace: nil, info: info)
            let a = measured.analysis, d = measured.descriptor
            record("measure \(kind)", "\(a.meanStops.bitPattern) \(a.validWeight.bitPattern) \(a.histogram.map(\.bitPattern)) \(a.grayEstimate.map(\.bitPattern))")
            record("descriptor \(kind)", "\(d.width)x\(d.height) \(d.rgb.withUnsafeBytes { Self.fnv($0) }) \(d.unclipped.withUnsafeBytes { Self.fnv($0) }) \(d.detail.withUnsafeBytes { Self.fnv($0) })")
            let faces = ExposureAnalyzer.measure(frame, workingSpace: gpu.workingColorSpace, info: info).analysis
            record("faces \(kind)", "\(faces.faces)")
        }
        // Apple's decodes.
        let apple = AppleRawDecoder(gpu: gpu, contextPerDecode: true)
        let resize = try AreaResize(gpu: gpu)
        for version in [AppleDecoderVersion.classic, .learned] {
            var scaled = DecodeOptions(); scaled.appleDecoder = version; scaled.maxLongSide = 960
            try save("apple \(version.rawValue) 960", Self.bytes(try apple.decode(lossless, options: scaled).texture), keep: false)
            var tiled = DecodeOptions(); tiled.appleDecoder = version; tiled.tileSize = 768; tiled.learnedTileSize = 768
            let frame = try apple.decode(lossless, options: tiled, areaResizedTo: (2048, 1365), using: resize, stopped: { false })
            try save("apple \(version.rawValue) tiled", Self.bytes(frame.texture), keep: false)
        }
        // Merges.
        var mergeOptions = DecodeOptions(); mergeOptions.maxLongSide = 2048; mergeOptions.lensCorrection = false
        let base = try inHouse.decode(lossless, options: mergeOptions)
        let other = try inHouse.decode(uncompressed, options: mergeOptions)
        let merger = try BracketMerge(gpu: gpu)
        let clip = BracketMerge.neutralClip
        let shift: [Double] = [1, 0, 0.002, 0, 1, -0.001, 0, 0, 1]
        let sets: [(String, [BracketMerge.Member])] = [
            ("identity", [BracketMerge.Member(stops: -1, isIdentity: true, iso: 250, clip: clip),
                          BracketMerge.Member(stops: 0, isIdentity: true, iso: 250, clip: clip),
                          BracketMerge.Member(stops: 1, isIdentity: true, iso: 250, clip: clip)]),
            ("warped", [BracketMerge.Member(stops: -1, toMember: shift, isIdentity: false, iso: 250, clip: clip),
                        BracketMerge.Member(stops: 0, isIdentity: true, iso: 250, clip: clip),
                        BracketMerge.Member(stops: 1, toMember: shift, isIdentity: false, iso: 800, clip: clip)]),
            ("dark", [BracketMerge.Member(stops: -2, isIdentity: true, iso: 100, clip: clip * 0.5),
                      BracketMerge.Member(stops: 0, isIdentity: true, iso: 250, clip: clip)]),
        ]
        for (label, members) in sets {
            let result = try merger.merge(base: label == "dark" ? 1 : 1, members: members, wantsMoved: true) { i in i % 2 == 0 ? other : base }
            try save("merge \(label)", Self.bytes(result.frame.texture), keep: false)
            try save("merge \(label) moved", result.moved.map { Self.bytes($0.texture) } ?? [], keep: false)
            record("merge \(label) regions", "\(result.movedRegions) \(result.ceilingStops.bitPattern)")
        }
        try lines.joined(separator: "\n").write(to: dir.appendingPathComponent("dump.txt"), atomically: true, encoding: .utf8)
    }
}

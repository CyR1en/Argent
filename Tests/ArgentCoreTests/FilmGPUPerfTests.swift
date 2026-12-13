import Foundation
import Metal
import Testing
import simd
@testable import ArgentCore

@Suite(.serialized) struct FilmGPUPerfTests {
    private static let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    private static let sampleURL = root.appendingPathComponent("samples/ILCE-7M4_DSC06674_FullFrame-LossLess-Compressed-Large.ARW")
    private static let portraURL = root.appendingPathComponent("build/stocks/kodak-portra-400")
    private static let cineURL = root.appendingPathComponent("build/stocks/cinestill-800t")

    private static var runPerf: Bool {
        ProcessInfo.processInfo.environment["ARGENT_GPU_PERF"] == "1"
            && FileManager.default.fileExists(atPath: sampleURL.path)
            && FileManager.default.fileExists(atPath: portraURL.appendingPathComponent(Stock.manifestName).path)
            && FileManager.default.fileExists(atPath: cineURL.appendingPathComponent(Stock.manifestName).path)
    }

    @Test(.enabled(if: FilmGPUPerfTests.runPerf))
    func benchmarkReleaseSuite() throws {
        let gpu = try GPU()
        let portra = try Stock.load(from: Self.portraURL)
        let cine = try Stock.load(from: Self.cineURL)
        let renderer = try FilmRenderer(gpu: gpu, stock: portra)
        let cineRenderer = try FilmRenderer(gpu: gpu, stock: cine)
        let resize = try AreaResize(gpu: gpu)

        let full = try AppleRawDecoder(gpu: gpu).decode(Self.sampleURL, options: DecodeOptions())
        let fullLong = max(full.width, full.height)
        print("Decoded sample: \(full.width)x\(full.height) (scale=\(full.scale))")

        func resized(_ targetLong: Int) throws -> LinearFrame {
            if targetLong >= fullLong { return full }
            let scale = Double(targetLong) / Double(fullLong)
            let tex = try resize.resized(full.texture, scale: scale)
            return LinearFrame(image: tex, decoderVersion: full.decoderVersion, scale: Float(scale),
                               pins: full.pins, picture: full.picture)
        }

        func measure(_ label: String, warmup: Int = 2, iters: Int = 5, _ body: () throws -> Double) throws {
            for _ in 0..<warmup { _ = try body() }
            var walls: [Double] = []
            var gpus: [Double] = []
            for _ in 0..<iters {
                let t0 = CFAbsoluteTimeGetCurrent()
                let g = try body()
                let t1 = CFAbsoluteTimeGetCurrent()
                walls.append((t1 - t0) * 1000)
                gpus.append(g * 1000)
            }
            walls.sort()
            gpus.sort()
            let wm = walls[walls.count / 2]
            let gm = gpus[gpus.count / 2]
            print(String(format: "PERF %-46s wall=%7.2f ms  gpu=%7.2f ms", (label as NSString).utf8String!, wm, gm))
        }

        let standard = DevelopSettings(grain: 1, grainSeed: 42, halation: true, sharpen: true)

        // Each size as a preview renders it, structural grain from strips held from the pool (`mayHoldGrainStrips`), once the strip
        // kernels have compiled; until then a preview takes the per-tile kernels, which the second label measures.
        _ = try gpu.filmPipelines().cloudStrips.kernels()
        for target in [960, 1440, 2190, 3500, 5000, 7008] {
            gpu.texturePool.trim()
            let f = try resized(target)
            try measure("FilmRenderer \(f.width)x\(f.height) (P400 std, preview)") {
                let r = try renderer.render(f, settings: standard, mayHoldGrainStrips: true)
                return r.gpuSeconds
            }
            try measure("FilmRenderer \(f.width)x\(f.height) (P400 std, per-tile)") {
                let r = try renderer.render(f, settings: standard)
                return r.gpuSeconds
            }
        }
        gpu.texturePool.trim()

        let combos: [(String, DevelopSettings)] = [
            ("33MP grain=0 halo=0 sharp=0", DevelopSettings(grain: 0, halation: false, sharpen: false)),
            ("33MP grain=0 halo=0 sharp=1", DevelopSettings(grain: 0, halation: false, sharpen: true)),
            ("33MP grain=0 halo=1 sharp=0", DevelopSettings(grain: 0, halation: true, sharpen: false)),
            ("33MP grain=0 halo=1 sharp=1", DevelopSettings(grain: 0, halation: true, sharpen: true)),
            ("33MP grain=1 halo=0 sharp=0", DevelopSettings(grain: 1, grainSeed: 42, halation: false, sharpen: false)),
            ("33MP grain=1 halo=0 sharp=1", DevelopSettings(grain: 1, grainSeed: 42, halation: false, sharpen: true)),
            ("33MP grain=1 halo=1 sharp=1", DevelopSettings(grain: 1, grainSeed: 42, halation: true, sharpen: true)),
        ]
        for (name, s) in combos {
            try measure(name) {
                let r = try renderer.render(full, settings: s)
                return r.gpuSeconds
            }
        }

        var optSettings = DevelopSettings(grain: 1, grainSeed: 42, halation: true, sharpen: true)
        optSettings.spatialOptics = true
        try measure("33MP grain=1 halo=1 opt=1") {
            let r = try renderer.render(full, settings: optSettings)
            return r.gpuSeconds
        }

        try measure("CineStill 800T 33MP std") {
            let r = try cineRenderer.render(full, settings: standard)
            return r.gpuSeconds
        }

        let heavyPresence = try Presence([.dehaze: 20, .clarity: 25, .texture: 15, .vibrance: 10, .saturation: 5])
        let heavyAdj = try ManualAdjustments(exposureEV: 0.35, contrast: 20, highlights: -40, shadows: 35,
                                             whites: 10, blacks: -15, presence: heavyPresence)
        let heavyManual = try ManualRenderSettings(adjustments: heavyAdj, referenceStops: 0)
        let heavySettings = DevelopSettings(grain: 1, grainSeed: 42, halation: true, sharpen: true,
                                            manual: heavyManual, tone: PrintTone(burn: 0.4, dodge: 0.3))
        try measure("33MP heavy (cold ToneBase)", warmup: 1, iters: 4) {
            renderer.clearToneBase()
            let r = try renderer.render(full, settings: heavySettings, reuseToneBase: false)
            return r.gpuSeconds
        }
        try measure("33MP heavy (cached ToneBase)", warmup: 2, iters: 5) {
            let r = try renderer.render(full, settings: heavySettings, reuseToneBase: true)
            return r.gpuSeconds
        }

        try measure("33MP heavy (strips, cold ToneBase)") {
            renderer.clearToneBase()
            return try renderer.render(full, settings: heavySettings, mayHoldGrainStrips: true).gpuSeconds
        }

        // Time the last colour conversion on a real print. Each pass reads the
        // same source, so an earlier profile cannot hide work for the next one.
        let printImage = try renderer.render(full, settings: standard, mayHoldGrainStrips: true).image
        let gamut = try gpu.outputGamutStage()
        for space in OutputSpace.allCases {
            try measure("33MP output gamut (\(space.rawValue))") {
                guard let command = gpu.queue.makeCommandBuffer() else { throw GPUError.noCommandQueue }
                let mapped = try gamut.encode(printImage.texture, into: space, gamut: .current,
                                              inPlace: false, commandBuffer: command)
                command.commit()
                command.waitUntilCompleted()
                if let error = command.error { throw error }
                return withExtendedLifetime((printImage, mapped)) { command.gpuEndTime - command.gpuStartTime }
            }
        }

        let toneField = try ToneBaseField(gpu: gpu)
        try measure("ToneBaseField 33MP") {
            let t = try toneField.field(for: full, parameters: .compiler2026_10_29_1)
            withExtendedLifetime(t) {}
            return toneField.lastGPUSeconds
        }
    }

    @Test func toneBaseTiledAndFusedMatchesCPUReference() throws {
        let gpu = try GPU()
        let field = try ToneBaseField(gpu: gpu)
        let w = 1025, h = 683
        let tex = try gpu.makeTexture(width: w, height: h)
        var halves = [Float16](repeating: 1, count: w * h * 4)
        var pixels: [SIMD3<Float>] = []
        pixels.reserveCapacity(w * h)
        for y in 0..<h {
            for x in 0..<w {
                let u = Float(x) / Float(w), v = Float(y) / Float(h)
                let stops: Float = (x < w / 3 ? -3.5 : 2.0) + 0.4 * sin(Float(x) * 0.09) * cos(Float(y) * 0.07)
                let val = 0.18 * exp2(stops)
                let i = (y * w + x) * 4
                halves[i] = Float16(val * (1 + 0.2 * u))
                halves[i + 1] = Float16(val)
                halves[i + 2] = Float16(val * (1 - 0.2 * v))
                pixels.append(SIMD3(Float(halves[i]), Float(halves[i + 1]), Float(halves[i + 2])))
            }
        }
        halves.withUnsafeBytes {
            tex.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: $0.baseAddress!, bytesPerRow: w * 8)
        }
        let frame = LinearFrame(image: PooledTexture(unpooled: tex), decoderVersion: "perf-test", scale: 1)
        let params = ToneBaseParameters(radiusFraction: 0.03, epsilon: 0.7, fieldLongSide: 256, coefficientRadiusShare: 0.5)
        let standalone = try field.field(for: frame, parameters: params)
        let cb = try #require(gpu.queue.makeCommandBuffer())
        let fused = try field.encodeOrReuse(for: frame, parameters: params, reuse: false, into: cb)
        cb.commit()
        withExtendedLifetime((frame, fused.keepAlive)) { cb.waitUntilCompleted() }
        if let err = cb.error { throw err }
        let a = ToneBaseField.coefficients(of: standalone)
        let b = ToneBaseField.coefficients(of: fused.field)
        #expect(a == b)
        let ref = ToneBaseField.referenceField(luminance: pixels.map(ToneBaseField.luminance), width: w, height: h, parameters: params)
        let worstA = zip(a, ref.coefficients).map { abs($0.x - $1.x) }.max() ?? 0
        let worstB = zip(a, ref.coefficients).map { abs($0.y - $1.y) }.max() ?? 0
        #expect(worstA < 5e-5 && worstB < 5e-5, "worstA=\(worstA) worstB=\(worstB)")
    }

    @Test func emulsionFilterHandlesSmallMediumAndHugeHalos() throws {
        let gpu = try GPU()
        let w = 313, h = 197
        for (floats, wideUm) in [(false, Float(35.0)), (true, Float(35.0)), (false, Float(250.0))] {
            let fmt: MTLPixelFormat = floats ? .rgba32Float : .rgba16Float
            let tex = try GPU.makeTexture(device: gpu.device, width: w, height: h, usage: [.shaderRead, .shaderWrite], pixelFormat: fmt)
            if floats {
                let vals = [SIMD4<Float>](repeating: SIMD4(0.5, 0.4, 0.3, 1), count: w * h)
                vals.withUnsafeBytes { tex.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: $0.baseAddress!, bytesPerRow: w * 16) }
            } else {
                var vals = [Float16](repeating: 0, count: w * h * 4)
                for i in 0..<(w * h) {
                    vals[i * 4] = 0.5; vals[i * 4 + 1] = 0.4; vals[i * 4 + 2] = 0.3; vals[i * 4 + 3] = 1
                }
                vals.withUnsafeBytes { tex.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: $0.baseAddress!, bytesPerRow: w * 8) }
            }
            let cb = try #require(gpu.queue.makeCommandBuffer())
            try EmulsionFilter.apply(narrow: SIMD3(repeating: 10), wide: SIMD3(repeating: wideUm),
                                     mixture: SIMD4(0.3, 0.3, 0.3, 0), pitch: 2.0, to: tex, gpu: gpu, into: cb)
            cb.commit(); cb.waitUntilCompleted()
            if let err = cb.error { throw err }
            if floats {
                var out = [SIMD4<Float>](repeating: .zero, count: w * h)
                out.withUnsafeMutableBytes { tex.getBytes($0.baseAddress!, bytesPerRow: w * 16, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0) }
                let worst = out.map { max(abs($0.x - 0.5), abs($0.y - 0.4), abs($0.z - 0.3)) }.max() ?? 0
                #expect(worst < 1e-4, "float flat error \(worst)")
            } else {
                let px = ExposureAnalyzer.pixels(of: tex)
                var worst: Float = 0
                for i in 0..<(w * h) {
                    worst = max(worst, abs(Float(px[i * 4]) - 0.5), abs(Float(px[i * 4 + 1]) - 0.4), abs(Float(px[i * 4 + 2]) - 0.3))
                }
                #expect(worst < 2e-3, "half flat error \(worst) wideUm=\(wideUm)")
            }
        }
    }

    @Test func schema3StripGrainMatchesCroppedNativeAndReducedRMS() throws {
        guard FileManager.default.fileExists(atPath: Self.portraURL.appendingPathComponent(Stock.manifestName).path) else { return }
        let gpu = try GPU()
        let portra = try Stock.load(from: Self.portraURL)
        let renderer = try FilmRenderer(gpu: gpu, stock: portra)
        // Wider than 1,024 fine columns, on native and reduced sizes.
        let fw = 1280, fh = 320
        func flatFrame(_ w: Int, _ h: Int, scale: Float) throws -> LinearFrame {
            let t = try gpu.makeTexture(width: w, height: h)
            var vals = [Float16](repeating: Float16(0.18), count: w * h * 4)
            for i in stride(from: 3, to: vals.count, by: 4) { vals[i] = 1 }
            vals.withUnsafeBytes { t.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: $0.baseAddress!, bytesPerRow: w * 8) }
            return LinearFrame(image: PooledTexture(unpooled: t), decoderVersion: "strip-test", scale: scale)
        }
        let settings = DevelopSettings(grain: 1, grainSeed: 12345, halation: true, sharpen: true)
        // The whole frame from strips, as a preview prints it once the strip kernels have compiled.
        _ = try gpu.filmPipelines().cloudStrips.kernels()
        let fullStrips = DyeCloudPrint.Strips()
        let full = try renderer.render(try flatFrame(fw, fh, scale: 1), settings: settings, presence: nil, grainStrips: fullStrips)
        #expect(fullStrips.route == .native)
        let fullPx = ExposureAnalyzer.pixels(of: full.image.texture)
        // A crop, which a grain window prints by the per-tile kernels, must be bit-identical to the whole frame's strips.
        let cropW = 192, cropH = 64, cx = 317, cy = 141
        let roi = try FilmGrainWindow(x: cx, y: cy, width: cropW, height: cropH, fullLongSide: fw)
        let crop = try renderer.render(try flatFrame(cropW, cropH, scale: 1), settings: settings, grainWindow: roi)
        let cropPx = ExposureAnalyzer.pixels(of: crop.image.texture)
        var mismatches = 0
        for y in 0..<cropH {
            for x in 0..<cropW {
                let ci = (y * cropW + x) * 4
                let fi = ((cy + y) * fw + (cx + x)) * 4
                if cropPx[ci] != fullPx[fi] || cropPx[ci + 1] != fullPx[fi + 1] || cropPx[ci + 2] != fullPx[fi + 2] {
                    mismatches += 1
                }
            }
        }
        #expect(mismatches == 0, "crop mismatches: \(mismatches)")

        // Reduced pictures across three scale ratios match the area-resized native RMS: from strips (the output tile at 0.7 and 0.5, the
        // 2-pixel fine reduce at 0.2), and by the per-tile kernels a full-frame grain window takes.
        let resize = try AreaResize(gpu: gpu)
        func lumaRMS(_ tex: MTLTexture) -> Double {
            let p = ExposureAnalyzer.pixels(of: tex)
            var vals: [Double] = []
            vals.reserveCapacity(tex.width * tex.height)
            for i in stride(from: 0, to: p.count, by: 4) {
                let y = 0.2627 * Double(p[i]) + 0.6780 * Double(p[i + 1]) + 0.0593 * Double(p[i + 2])
                vals.append(116 * cbrt(max(y, 0)) - 16)
            }
            let mean = vals.reduce(0, +) / Double(vals.count)
            return sqrt(vals.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / Double(vals.count))
        }
        for scale in [0.7, 0.5, 0.2] as [Double] {
            let sz = AreaResize.size(width: fw, height: fh, scale: scale)
            let ref = try resize.resized(full.image.texture, scale: scale)
            let strips = DyeCloudPrint.Strips()
            let reduced = try renderer.render(try flatFrame(sz.width, sz.height, scale: Float(scale)), settings: settings, presence: nil,
                                              grainStrips: strips)
            #expect(strips.route == (scale > 0.3 ? .outputTile : .fineReduce(tile: 2)), "scale \(scale): route \(String(describing: strips.route))")
            let ratio = lumaRMS(reduced.image.texture) / lumaRMS(ref.texture)
            #expect((0.955...1.047).contains(ratio), "scale \(scale): strips' RMS ratio \(ratio)")
            let win = try FilmGrainWindow(x: 0, y: 0, width: fw, height: fh, fullLongSide: fw)
            let windowedStrips = DyeCloudPrint.Strips()
            let windowed = try renderer.render(try flatFrame(sz.width, sz.height, scale: Float(scale)), settings: settings, presence: nil,
                                               grainWindow: win, grainStrips: windowedStrips)
            #expect(windowedStrips.route == nil)
            let windowedRatio = lumaRMS(windowed.image.texture) / lumaRMS(ref.texture)
            #expect((0.955...1.047).contains(windowedRatio), "scale \(scale): per-tile RMS ratio \(windowedRatio)")
        }
    }
}

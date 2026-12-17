import Foundation
import Metal
import Testing
@testable import ArgentCore

enum MaskRender {
    static func report(_ line: @autoclosure () -> String) {
        if ProcessInfo.processInfo.environment["ARGENT_MASK_EVIDENCE"] != nil { print("[evidence] " + line()) }
    }

    static func stocks() throws -> [Stock] {
        try [LightCompilerBaselineTests.toyStock()] + LightCompilerBaselineTests.bakedStocks.map { try Stock.load(from: $0) }
    }

    static let everywhere = MaskComponent(shape: .linear(.init(full: MaskPoint(x: 0, y: 3), zero: MaskPoint(x: 0, y: 4))))
    static let nowhere = MaskComponent(shape: .linear(.init(full: MaskPoint(x: 0, y: -4), zero: MaskPoint(x: 0, y: -3))))

    static func linear(_ fx: Float, _ fy: Float, _ zx: Float, _ zy: Float) -> MaskComponent {
        MaskComponent(shape: .linear(.init(full: MaskPoint(x: fx, y: fy), zero: MaskPoint(x: zx, y: zy))))
    }

    static func radial(_ x: Float, _ y: Float, _ a: Float, _ b: Float, feather: Float = 50) -> MaskComponent {
        MaskComponent(shape: .radial(.init(center: MaskPoint(x: x, y: y), semiAxisA: a, semiAxisB: b, feather: feather)))
    }

    static func mask(_ component: MaskComponent, _ adjustments: ManualAdjustments, amount: Float = 1, isEnabled: Bool = true,
                     balance: MaskBalance = .neutral) -> Mask {
        Mask(isEnabled: isEnabled, components: [component], amount: amount, adjustments: adjustments, balance: balance)
    }

    static func pixel(_ texture: MTLTexture, x: Int, y: Int) -> SIMD3<Float> {
        var values = [Float16](repeating: 0, count: 4)
        values.withUnsafeMutableBytes { texture.getBytes($0.baseAddress!, bytesPerRow: 8, from: MTLRegionMake2D(x, y, 1, 1), mipmapLevel: 0) }
        return SIMD3(Float(values[0]), Float(values[1]), Float(values[2]))
    }

    static func manual(_ panel: ManualAdjustments = .identity, masks: [Mask] = [], reference: Float = 0) throws -> ManualRenderSettings {
        try ManualRenderSettings(adjustments: panel.settingMasks(try MaskSet(masks: masks)), referenceStops: reference)
    }

    static func frame(_ gpu: GPU, _ pixels: [SIMD3<Float>], width: Int, picture: MaskSpace? = nil) throws -> LinearFrame {
        let height = pixels.count / width
        let texture = try gpu.makeTexture(width: width, height: height)
        var values = [Float16](repeating: 1, count: pixels.count * 4)
        for (i, rgb) in pixels.enumerated() {
            values[i * 4] = Float16(rgb.x); values[i * 4 + 1] = Float16(rgb.y); values[i * 4 + 2] = Float16(rgb.z)
        }
        values.withUnsafeBytes {
            texture.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0, withBytes: $0.baseAddress!, bytesPerRow: width * 8)
        }
        return LinearFrame(image: PooledTexture(unpooled: texture), decoderVersion: "mask-test", scale: 1, picture: picture)
    }

    static func bits(_ texture: MTLTexture) -> [UInt16] {
        var out = [UInt16](repeating: 0, count: texture.width * texture.height * 4)
        out.withUnsafeMutableBytes {
            texture.getBytes($0.baseAddress!, bytesPerRow: texture.width * 8, from: MTLRegionMake2D(0, 0, texture.width, texture.height), mipmapLevel: 0)
        }
        return out
    }

    static func read(_ texture: MTLTexture) -> [SIMD3<Float>] {
        let values = ExposureAnalyzer.pixels(of: texture)
        return stride(from: 0, to: values.count, by: 4).map { SIMD3(Float(values[$0]), Float(values[$0 + 1]), Float(values[$0 + 2])) }
    }

    static func half(_ rgb: SIMD3<Float>) -> SIMD3<Float> { SIMD3(Float(Float16(rgb.x)), Float(Float16(rgb.y)), Float(Float16(rgb.z))) }

    static func apart(_ a: SIMD3<Float>, _ b: SIMD3<Float>) -> Float { max(abs(a.x - b.x), abs(a.y - b.y), abs(a.z - b.z)) }

    static func lightness(_ rgb: SIMD3<Float>) -> Float { ManualToneTables.lightness(ManualRenderSettings.luminance(rgb)) }

    static func ordered(_ value: UInt16) -> Int {
        value & 0x8000 == 0 ? Int(value & 0x7fff) : -Int(value & 0x7fff)
    }

    static func difference(_ a: [UInt16], _ b: [UInt16]) -> (count: Int, worst: Int) {
        var count = 0, worst = 0
        a.withUnsafeBytes { first in
            b.withUnsafeBytes { second in
                let block = 4096
                var start = 0
                while start < a.count {
                    let end = min(start + block, a.count)
                    if memcmp(first.baseAddress! + start * 2, second.baseAddress! + start * 2, (end - start) * 2) != 0 {
                        for i in start..<end where a[i] != b[i] {
                            count += 1
                            worst = max(worst, abs(ordered(a[i]) - ordered(b[i])))
                        }
                    }
                    start = end
                }
            }
        }
        return (count, worst)
    }

    static func reference(_ pixels: [SIMD3<Float>], width: Int, stock: Stock, settings: DevelopSettings,
                          sliders: (Int) -> LocalSliders, exposedBase: Bool = false) throws -> [SIMD3<Float>] {
        let input = pixels.map(half)
        let tables = try settings.manual.toneTables(stock: stock, settings: settings)
        let scene = LocalScene(referenceStops: settings.manual.referenceStops, stock: stock, settings: settings)
        let panel = try LocalScene.Panel(settings.manual, tables: tables)
        let bases = ToneBaseField.reference(pixels: input, width: width, height: input.count / width, parameters: ToneBaseParameters.compiler2026_10_29_1)
        let encoding = stock.negative.encoding, rated = settings.exposureStops(boxSpeed: stock.boxSpeed)
        let offset = settings.printOffset(for: stock)
        return input.indices.map { i in
            let s = sliders(i)
            let adjusted = GamutCompression.compress(scene.applying(to: input[i], baseLog2: bases[i] + (exposedBase ? s.exposureEV : 0), sliders: s, panel: panel))
            func encode(_ v: Float) -> Float {
                min(max((log2(max(v, 1e-6) / encoding.midGray) + rated + encoding.stopsBelowMidGray) / encoding.range, 0), 1)
            }
            let negative = half(stock.negativeCoordinateSpace == .layerLog
                ? stock.negativeAmounts(exposed: adjusted * exp2(rated), filter: settings.monochromeFilter,
                                        illuminantID: settings.captureIlluminantID)
                : stock.negative.sample(encoded: SIMD3(encode(adjusted.x), encode(adjusted.y), encode(adjusted.z))))
            let density = (negative + offset).clamped(lowerBound: .zero, upperBound: SIMD3(repeating: 1))
            return stock.print.sample(encoded: density)
        }
    }

    final class Negative {
        let gpu: GPU
        let renderer: FilmRenderer
        private let lut: MTLTexture
        private let pass: LUTPass
        private let halation: HalationField

        init(_ gpu: GPU, stock: Stock) throws {
            self.gpu = gpu
            renderer = try FilmRenderer(gpu: gpu, stock: stock)
            lut = try stock.negative.makeTexture(device: gpu.device)
            pass = try LUTPass(gpu: gpu)
            halation = try HalationField(gpu: gpu)
        }

        func run(_ frame: LinearFrame, settings: DevelopSettings, field given: MTLTexture? = nil,
                 adjust: (inout ManualSceneInputs) -> Void = { _ in }) throws -> (densities: [UInt16], field: [UInt16]?, texture: PooledTexture?) {
            let stock = renderer.stock
            var params = stock.negative.params
            params.exposureStops = settings.exposureStops(boxSpeed: stock.boxSpeed)
            let offset = settings.printOffset(for: stock)
            var (scene, base) = try renderer.sceneInputs(frame, settings: settings, exposureStops: params.exposureStops, printOffset: offset)
            adjust(&scene)
            var field: PooledTexture?
            if settings.halation, let stockHalation = stock.halation {
                field = try halation.field(for: frame, exposureStops: params.exposureStops, halation: stockHalation, scene: scene)
            }
            let output = try gpu.makeTexture(width: frame.width, height: frame.height)
            let table = settings.tone.isActive ? try settings.tone.table(stock: stock, settings: settings) : nil
            let commandBuffer = try #require(gpu.queue.makeCommandBuffer())
            try pass.encode(input: frame.texture, output: output, lut: lut, params: params, halation: given ?? field?.texture, scene: scene,
                            toneTable: table, into: commandBuffer)
            commandBuffer.commit()
            withExtendedLifetime((frame, field, base, scene)) { commandBuffer.waitUntilCompleted() }
            return (bits(output), field.map { bits($0.texture) }, field)
        }
    }
}

@Suite struct LocalMaskKernelTests {
    @Test func theParameterBlocksHaveTheKernelsLayout() {
        #expect(MemoryLayout<LocalMaskParameters>.stride == 592)
        #expect(MemoryLayout<LocalMaskParameters>.offset(of: \.maskCount) == 384)
        #expect(MemoryLayout<LocalMaskParameters>.offset(of: \.toneAny) == 424)
        #expect(MemoryLayout<LocalMaskRefinement>.stride == 32)
    }

    @Test func everyGeneratedKernelCompilesAndKeepsItsThreadgroup() throws {
        let gpu = try GPU()
        let library = try gpu.device.makeLibrary(source: try ShaderSource.localMaskLibrary(), options: nil)
        let today = try gpu.shaderLibrary()
        for name in ShaderSource.localMaskKernels {
            let masked = try #require(library.makeFunction(name: ShaderSource.localMaskName(name)), "\(name)")
            let state = try gpu.device.makeComputePipelineState(function: masked)
            let plain = try gpu.device.makeComputePipelineState(function: try #require(today.makeFunction(name: name)))
            #expect(state.maxTotalThreadsPerThreadgroup == plain.maxTotalThreadsPerThreadgroup, "\(name)")
            #expect(state.maxTotalThreadsPerThreadgroup == 1024, "\(name)")
            #expect(state.threadExecutionWidth == plain.threadExecutionWidth, "\(name)")
        }
        let pipelines = try gpu.localMaskPipelines()
        for state in [pipelines.negative, pipelines.negativeHalation, pipelines.negativeToned, pipelines.negativeHalationToned,
                      pipelines.halationSource, pipelines.halationMix] {
            #expect(state.maxTotalThreadsPerThreadgroup == 1024)
        }
        #expect(try PrintPass(gpu: gpu).canSharpen)
    }

    @Test func todaysKernelsAreNotTouched() {
        for text in [ShaderSource.lut3D, ShaderSource.printTone, ShaderSource.toneBase] {
            #expect(!text.contains("masked") && !text.contains("LocalMask") && !text.contains("maskCoverage"))
        }
    }

    @Test func anEditThatStopsApplyingFailsLoudly() throws {
        for name in ["apply_lut3d", "apply_lut3d_halation", "halation_source"] {
            let kernel = try ShaderSource.localMaskKernel(name, in: ShaderSource.lut3D)
            #expect(kernel.contains("maskCoverage [[texture(5)]]") && kernel.contains("maskRefined3 [[texture(9)]]"))
            #expect(kernel.contains("scene_masked_at(") && !kernel.contains("scene_at("))
        }
        let toned = try ShaderSource.localMaskKernel("apply_lut3d_toned", in: ShaderSource.printTone)
        #expect(toned.contains("print_tone_colour(scene_masked_at("))
        #expect(try ShaderSource.localMaskKernel("halation_mix", in: ShaderSource.lut3D).contains("65504"))
        let balance = "if (masks.balanceAny != 0u && params.silverR == 0.0f) { rgb += local_balance_at(float3(pixel.rgb), uv, maskCoverage, masks, maskRefinement,"
        for (name, source) in [("apply_lut3d", ShaderSource.lut3D), ("apply_lut3d_halation", ShaderSource.lut3D),
                               ("apply_lut3d_toned", ShaderSource.printTone), ("apply_lut3d_halation_toned", ShaderSource.printTone)] {
            #expect(try ShaderSource.localMaskKernel(name, in: source).components(separatedBy: balance).count == 2, "\(name)")
        }
        for name in ["halation_source", "halation_mix"] {
            #expect(!(try ShaderSource.localMaskKernel(name, in: ShaderSource.lut3D)).contains("local_balance_at"), "\(name)")
        }

        #expect(throws: LocalMaskShaderError.kernelMissing("apply_lut3d")) { try ShaderSource.localMaskKernel("apply_lut3d", in: "nothing") }
        let call = "scene_at(float3(pixel.rgb), \(ShaderSource.sceneArguments))"
        let signature = "device const float *toneTables [[buffer(2)]],"
        func kernel(_ body: String) -> String { "kernel void apply_lut3d(\(body)) {\n}\n" }
        #expect(throws: LocalMaskShaderError.editDidNotApply(kernel: "apply_lut3d", text: signature, count: 0)) {
            try ShaderSource.localMaskKernel("apply_lut3d", in: kernel(call))
        }
        #expect(throws: LocalMaskShaderError.editDidNotApply(kernel: "apply_lut3d", text: call, count: 0)) {
            try ShaderSource.localMaskKernel("apply_lut3d", in: kernel(signature + " other_call()"))
        }
        let sample = "float3 rgb = sample_tetrahedral(lut, encoded, params.lutSize);"
        #expect(throws: LocalMaskShaderError.editDidNotApply(kernel: "apply_lut3d", text: sample, count: 0)) {
            try ShaderSource.localMaskKernel("apply_lut3d", in: kernel(signature + call))
        }
        #expect(throws: LocalMaskShaderError.editDidNotApply(kernel: "apply_lut3d", text: call, count: 2)) {
            try ShaderSource.localMaskKernel("apply_lut3d", in: kernel(signature + call + call))
        }
        #expect(throws: LocalMaskShaderError.unmaskedRead(kernel: "apply_lut3d")) {
            try ShaderSource.localMaskKernel("apply_lut3d", in: kernel(signature + call + " float3 rgb = sample_tetrahedral(lut, encoded, params.lutSize); manual_scene_at(other)"))
        }
        let changed = ShaderSource.lut3D.replacingOccurrences(of: "float3 encoded = encode_log(scene_at(float3(pixel.rgb), uv,",
                                                              with: "float3 encoded = encode_log(scene_at(float3(pixel.bgr), uv,")
        #expect(throws: (any Error).self) { try ShaderSource.localMaskKernel("apply_lut3d", in: changed) }
    }

    @Test func theSecondLibraryHoldsOnlyItsOwnKernels() throws {
        let gpu = try GPU()
        let library = try gpu.device.makeLibrary(source: try ShaderSource.localMaskLibrary(), options: nil)
        let names = Set(library.functionNames)
        #expect(names == Set(ShaderSource.localMaskKernels.map(ShaderSource.localMaskName) + ["local_mask_core", "local_mask_coverage_probe", "local_mask_coverage_region"]))
    }
}

@Suite struct LocalMaskBypassTests {
    private func expectToday(_ edits: [ManualRenderSettings], against plain: [ManualRenderSettings], tone: PrintTone = .identity) throws {
        let gpu = try GPU()
        for stock in try MaskRender.stocks() {
            let masked = try LightCompilerBaselineTests.digest(stock: stock, gpu: gpu, edits: edits, tone: tone)
            #expect(masked == (try LightCompilerBaselineTests.digest(stock: stock, gpu: gpu, edits: plain, tone: tone)), "\(stock.id)")
        }
        #expect(!gpu.hasLocalMaskPipelines && !gpu.maskFields.hasPipelines)
    }

    @Test func aFrameWithNoMasksCompilesNothingOfThem() throws {
        let gpu = try GPU()
        let renderer = try FilmRenderer(gpu: gpu, stock: LightCompilerBaselineTests.toyStock())
        let panel = try MaskRender.manual(ManualAdjustments(exposureEV: 0.5, contrast: 30, highlights: -40), reference: 0.3)
        _ = try renderer.render(try LightCompilerBaselineTests.frame(gpu), settings: DevelopSettings(halation: true, sharpen: true, manual: panel))
        _ = try renderer.render(try LightCompilerBaselineTests.frame(gpu), settings: DevelopSettings())
        #expect(!gpu.hasLocalMaskPipelines && !gpu.maskFields.hasPipelines)
    }

    @Test(arguments: [false, true])
    func masksThatChangeNothingTakeTodaysKernels(toned: Bool) throws {
        let tone = toned ? LightCompilerBaselineTests.toneStep : .identity
        let panel = try ManualAdjustments(exposureEV: 0.65, contrast: 40, highlights: -70, shadows: 55, whites: -30, blacks: 20)
        let values = try ManualAdjustments(exposureEV: -2, contrast: 50, highlights: 60, shadows: -70, whites: 80, blacks: -90)
        let idle = [
            [MaskRender.mask(MaskRender.everywhere, .identity)],
            [MaskRender.mask(MaskRender.everywhere, values, amount: 0)],
            [MaskRender.mask(MaskRender.everywhere, values, isEnabled: false)],
            [MaskRender.mask(MaskRender.radial(0.5, 0.3, 0.2, 0.2), values, amount: 0), MaskRender.mask(MaskRender.linear(0, 0, 1, 0), .identity),
             MaskRender.mask(MaskRender.everywhere, values, isEnabled: false)],
            [MaskRender.mask(MaskRender.everywhere, .identity, amount: 0, balance: MaskBalance(warmth: 80, magenta: -40))],
            [MaskRender.mask(MaskRender.everywhere, values, isEnabled: false, balance: MaskBalance(warmth: -100, magenta: 100))],
        ]
        for masks in idle {
            let edits = [try MaskRender.manual(panel, masks: masks, reference: 1.25), try MaskRender.manual(.identity, masks: masks)]
            let plain = [try MaskRender.manual(panel, reference: 1.25), try MaskRender.manual(.identity)]
            #expect(!edits[0].hasEffectiveMasks)
            try expectToday(edits, against: plain, tone: tone)
        }
    }

    @Test func aSmartMaskWithNoSliderTakesTodaysKernelsAndWithOneRefuses() throws {
        let gpu = try GPU()
        let renderer = try FilmRenderer(gpu: gpu, stock: LightCompilerBaselineTests.toyStock())
        let smart = MaskComponent(shape: .smart(SmartSelection(kind: .sky)))
        let idle = try MaskRender.manual(masks: [MaskRender.mask(smart, .identity)])
        _ = try renderer.render(try LightCompilerBaselineTests.frame(gpu), settings: DevelopSettings(manual: idle))
        let active = try MaskRender.manual(masks: [MaskRender.mask(smart, ManualAdjustments(exposureEV: -1))])
        #expect(throws: MaskRefinerError.selectionPending(.sky)) {
            try renderer.render(try LightCompilerBaselineTests.frame(gpu), settings: DevelopSettings(manual: active))
        }
        let seed = try MaskRaster(width: 16, height: 16, plane: [UInt8](repeating: 200, count: 256))
        let frame = try MaskFrame(orientation: 1, width: 64, height: 48, decoder: .raw9, lensCorrection: true)
        let seeded = MaskComponent(shape: .smart(SmartSelection(kind: .sky, raster: seed.ref, frame: frame)))
        let unstored = try MaskRender.manual(masks: [MaskRender.mask(seeded, ManualAdjustments(exposureEV: -1))])
        #expect(throws: MaskRefinerError.noSeedStore) {
            try renderer.render(try LightCompilerBaselineTests.frame(gpu), settings: DevelopSettings(manual: unstored))
        }
    }

    private static let panelWithTone = try! ManualAdjustments(exposureEV: 0.65, contrast: 40, highlights: -70, shadows: 55, whites: -30, blacks: 20)

    private func coverageZero(_ gpu: GPU, frame: LinearFrame, stock: Stock, reference: Float, name: String) throws -> (untoned: Double, toned: Double, worst: Int) {
        let values = try ManualAdjustments(exposureEV: -1.5, contrast: 60, highlights: -40, shadows: 30, whites: 50, blacks: -60)
        let zero = [MaskRender.mask(MaskRender.nowhere, values), MaskRender.mask(MaskRender.nowhere, values, amount: 2)]
        let negative = try MaskRender.Negative(gpu, stock: stock)
        var shares = [false: 0.0, true: 0.0], worst = 0
        for (halation, toned) in [(false, false), (true, false), (false, true), (true, true)] {
            func settings(_ manual: ManualRenderSettings) -> DevelopSettings {
                DevelopSettings(ratedAt: 200, labBalance: SIMD3(0.1, -0.05, 0.03), printExposure: 0.3, halation: halation && stock.halation != nil,
                                manual: manual, tone: toned ? LightCompilerBaselineTests.toneStep : .identity)
            }
            let today = try negative.run(frame, settings: settings(try MaskRender.manual(Self.panelWithTone, reference: reference)))
            let masked = try negative.run(frame, settings: settings(try MaskRender.manual(Self.panelWithTone, masks: zero, reference: reference)), field: today.texture?.texture)
            let densities = MaskRender.difference(today.densities, masked.densities)
            let part = Double(densities.count) / Double(today.densities.count)
            MaskRender.report("coverage 0, \(name), \(stock.id), halation \(halation) toned \(toned): \(densities.count) of \(today.densities.count), \(part * 100) %, worst \(densities.worst) half-ulp")
            shares[toned] = max(shares[toned] ?? 0, part); worst = max(worst, densities.worst)
        }
        return (shares[false] ?? 0, shares[true] ?? 0, worst)
    }

    @Test func coverageZeroIsTodaysToOneHalfUlp() throws {
        let gpu = try GPU()
        let width = 1536, height = 1024
        let pattern = LightCompilerBaselineTests.pixels(), w = LightCompilerBaselineTests.width, h = LightCompilerBaselineTests.height
        let pixels = (0..<(width * height)).map { i -> SIMD3<Float> in
            let x = i % width, y = i / width
            let drift = exp2(Float(x) / Float(width) * 2 - 1 + Float(y) / Float(height))
            return pattern[(y % h) * w + (x % w)] * drift
        }
        let frame = try MaskRender.frame(gpu, pixels, width: width)
        for stock in try MaskRender.stocks() {
            let found = try coverageZero(gpu, frame: frame, stock: stock, reference: 1.25, name: "synthetic")
            #expect(found.worst <= 1, "\(stock.id): \(found)")
            #expect(max(found.untoned, found.toned) <= 0.0001, "\(stock.id): \(found)")
        }
    }

    private static let sample = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("samples/ILCE-7M4_DSC06674_FullFrame-LossLess-Compressed-Large.ARW")
    private static var hasSample: Bool { FileManager.default.fileExists(atPath: sample.path) }

    @Test(.enabled(if: Self.hasSample && ProcessInfo.processInfo.environment["ARGENT_MASK_EVIDENCE"] != nil))
    func coverageZeroByPanel() throws {
        let gpu = try GPU()
        var options = DecodeOptions()
        options.maxLongSide = 4912
        options.fillsMaxLongSide = true
        let frame = try AppleRawDecoder(gpu: gpu).decode(Self.sample, options: options)
        let stock = try #require(try MaskRender.stocks().first { $0.displayName == "Portra 400" })
        let negative = try MaskRender.Negative(gpu, stock: stock)
        let values = try ManualAdjustments(exposureEV: -1.5, contrast: 60, highlights: -40, shadows: 30, whites: 50, blacks: -60)
        let zero = [MaskRender.mask(MaskRender.nowhere, values)]
        let exposureOnly = try ManualAdjustments(exposureEV: -1.5)
        let panels: [(String, ManualAdjustments, [Mask])] = [
            ("no panel", .identity, zero),
            ("Exposure", try ManualAdjustments(exposureEV: 0.65), zero),
            ("Highlights", try ManualAdjustments(highlights: -70), zero),
            ("Whites", try ManualAdjustments(whites: -30), zero),
            ("Whites and Exposure", try ManualAdjustments(exposureEV: 0.65, whites: -30), zero),
            ("all but Exposure", try ManualAdjustments(contrast: 40, highlights: -70, shadows: 55, whites: -30, blacks: 20), zero),
            ("all", Self.panelWithTone, zero),
            ("L1c's panel", try ManualAdjustments(contrast: 20, highlights: -60, shadows: 30, whites: 25, blacks: -15), zero),
            ("all, Exposure-only mask", Self.panelWithTone, [MaskRender.mask(MaskRender.nowhere, exposureOnly)]),
        ]
        for (name, panel, masks) in panels {
            let plain = DevelopSettings(manual: try MaskRender.manual(panel, reference: 0.3))
            let masked = DevelopSettings(manual: try MaskRender.manual(panel, masks: masks, reference: 0.3))
            let today = try negative.run(frame, settings: plain)
            let found = MaskRender.difference(today.densities, try negative.run(frame, settings: masked).densities)
            MaskRender.report("coverage 0 by panel, \(name): \(found.count) of \(today.densities.count), \(Double(found.count) / Double(today.densities.count) * 100) %, worst \(found.worst)")
        }
    }

    @Test(.enabled(if: Self.hasSample && ProcessInfo.processInfo.environment["ARGENT_MASK_EVIDENCE"] != nil))
    func coverageZeroEndToEndWithARaisingMask() throws {
        let gpu = try GPU()
        var options = DecodeOptions()
        options.maxLongSide = 4912
        options.fillsMaxLongSide = true
        let frame = try AppleRawDecoder(gpu: gpu).decode(Self.sample, options: options)
        let values = try ManualAdjustments(exposureEV: 1.5, contrast: 60, highlights: -40, shadows: 30, whites: 50, blacks: -60)
        let zero = [MaskRender.mask(MaskRender.nowhere, values)]
        for stock in try MaskRender.stocks() where stock.halation != nil {
            let negative = try MaskRender.Negative(gpu, stock: stock)
            func settings(_ masks: [Mask]) throws -> DevelopSettings {
                DevelopSettings(halation: true, manual: try MaskRender.manual(Self.panelWithTone, masks: masks, reference: 0.3), tone: LightCompilerBaselineTests.toneStep)
            }
            let a = try negative.run(frame, settings: try settings([])), b = try negative.run(frame, settings: try settings(zero))
            let densities = MaskRender.difference(a.densities, b.densities)
            let first = MaskRender.read(try negative.renderer.render(frame, settings: try settings([])).image.texture)
            let second = MaskRender.read(try negative.renderer.render(frame, settings: try settings(zero)).image.texture)
            var worst: Float = 0
            for i in first.indices { worst = max(worst, abs(MaskRender.lightness(first[i]) - MaskRender.lightness(second[i]))) }
            MaskRender.report("coverage 0 end to end, raising mask, \(stock.id): densities \(densities.count) of \(a.densities.count), \(Double(densities.count) / Double(a.densities.count) * 100) %, worst \(densities.worst) half-ulp; print's largest |dL*| \(worst)")
        }
    }

    @Test(.enabled(if: Self.hasSample))
    func coverageZeroOnARealFrame() throws {
        let gpu = try GPU()
        var options = DecodeOptions()
        options.maxLongSide = 4912
        options.fillsMaxLongSide = true
        let frame = try AppleRawDecoder(gpu: gpu).decode(Self.sample, options: options)
        for stock in try MaskRender.stocks() {
            let found = try coverageZero(gpu, frame: frame, stock: stock, reference: 0.3, name: "real frame")
            #expect(found.worst <= 1, "\(stock.id): \(found)")
            #expect(found.toned <= 0.00002, "\(stock.id): \(found)")
            #expect(found.untoned <= 0.00003, "\(stock.id): \(found)")
        }
    }

    @Test func coverageZeroInTheHalationSourceIsTodaysToOneHalfUlpAtTheSameScale() throws {
        let gpu = try GPU()
        let width = LightToneFrame.width
        let frame = try MaskRender.frame(gpu, LightToneFrame.pixels(), width: width)
        let values = try ManualAdjustments(exposureEV: -1.5, highlights: -30)
        let zero = [MaskRender.mask(MaskRender.nowhere, values)]
        for stock in try MaskRender.stocks() where stock.halation != nil {
            let negative = try MaskRender.Negative(gpu, stock: stock), renderer = negative.renderer
            let plain = DevelopSettings(halation: true, manual: try MaskRender.manual(Self.panelWithTone, reference: 0.3))
            let masked = DevelopSettings(halation: true, manual: try MaskRender.manual(Self.panelWithTone, masks: zero, reference: 0.3))
            let a = try negative.run(frame, settings: plain)
            let b = try negative.run(frame, settings: masked)
            let same = try renderer.sceneInputs(frame, settings: plain, exposureStops: 0, printOffset: .zero).scene
            let other = try renderer.sceneInputs(frame, settings: masked, exposureStops: 0, printOffset: .zero).scene
            if HalationField.storageStops(exposureStops: 0, scene: same) == HalationField.storageStops(exposureStops: 0, scene: other),
               let f = a.field, let g = b.field {
                let difference = MaskRender.difference(f, g)
                MaskRender.report("coverage 0 field at the same scale \(stock.id): \(difference.count) of \(f.count), worst \(difference.worst)")
                #expect(difference.worst <= 1, "\(stock.id): \(difference)")
            }
        }
    }
}

@Suite struct LocalMaskCoreParityTests {
    private func masks(_ count: Int, _ rng: inout SplitMix64) throws -> [Mask] {
        func tone() -> Float {
            switch Int.random(in: 0..<5, using: &rng) {
            case 0: return 0
            case 1: return Float(Int.random(in: -8...8, using: &rng)) * 12.5
            case 2: return Float.random(in: -30...30, using: &rng)
            default: return Float.random(in: -100...100, using: &rng)
            }
        }
        return try (0..<count).map { _ in
            let adjustments = try ManualAdjustments(exposureEV: Bool.random(using: &rng) ? Float.random(in: -5...5, using: &rng) : 0, contrast: tone(),
                                                    highlights: tone(), shadows: tone(), whites: tone(), blacks: tone())
            return Mask(components: [MaskRender.everywhere], amount: [0.25, 1, 1, 1.5, 2].randomElement(using: &rng)!, adjustments: adjustments)
        }
    }

    private func sliders(_ mask: Mask) -> LocalSliders {
        LocalSliders(exposureEV: mask.adjustments.exposureEV, contrast: mask.adjustments.contrast, highlights: mask.adjustments.highlights,
                     shadows: mask.adjustments.shadows, whites: mask.adjustments.whites, blacks: mask.adjustments.blacks)
    }

    private static let levelUlps = 8

    private static func nudged(_ value: Float, by steps: Int) -> Float {
        var moved = value
        for _ in 0..<abs(steps) { moved = steps > 0 ? moved.nextUp : moved.nextDown }
        return moved
    }

    private func worst(_ gpu: GPU, stock: Stock, settings: DevelopSettings, panel adjustments: ManualAdjustments, masks: [Mask], samples: Int,
                       _ rng: inout SplitMix64) throws -> (t: Float, exposure: Float) {
        let reference: Float = settings.manual.referenceStops
        let manual = try ManualRenderSettings(adjustments: adjustments, referenceStops: reference)
        var withManual = settings
        withManual.manual = manual
        let tables = try manual.toneTables(stock: stock, settings: withManual)
        let scene = LocalScene(referenceStops: reference, stock: stock, settings: withManual)
        let panel = try LocalScene.Panel(manual, tables: tables)
        let set = try MaskSet(masks: masks)
        var block = LocalMaskParameters(masks: set, sliceCount: (masks.count + 3) / 4, start: scene.start, step: scene.step,
                                        referenceOffset: scene.referenceOffset, panel: panel)
        var p = try manual.parameters(tables: tables)

        var inputs: [Float] = []
        inputs.reserveCapacity(samples * 18)
        var sums: [(x: Float, xb: Float, sliders: LocalSliders)] = []
        sums.reserveCapacity(samples)
        for _ in 0..<samples {
            let x = Float.random(in: -22...12, using: &rng) - reference
            let xb = Bool.random(using: &rng) ? x : x + Float.random(in: -6...6, using: &rng)
            let coverage: [Float] = (0..<16).map { slot in
                guard slot < masks.count else { return 0 }
                switch Int.random(in: 0..<4, using: &rng) {
                case 0: return 0
                case 1: return 1
                default: return Float.random(in: 0...1, using: &rng)
                }
            }
            inputs += [x, xb] + coverage
            var sum = LocalSliders.zero
            for (slot, mask) in masks.enumerated() { sum.add(sliders(mask), coverage: coverage[slot], amount: mask.amount) }
            sums.append((x, xb, sum))
        }
        let device = gpu.device
        let input = try #require(device.makeBuffer(bytes: inputs, length: inputs.count * 4, options: .storageModeShared))
        let output = try #require(device.makeBuffer(length: samples * 8, options: .storageModeShared))
        let maskTables = try #require(scene.tables.withUnsafeBytes { device.makeBuffer(bytes: $0.baseAddress!, length: $0.count, options: .storageModeShared) })
        let panelTables = try #require(tables.map { ($0.global + $0.local) }.map { values in
            values.withUnsafeBytes { device.makeBuffer(bytes: $0.baseAddress!, length: $0.count, options: .storageModeShared) }
        } ?? device.makeBuffer(length: 8, options: .storageModeShared))
        let state = try gpu.localMaskPipelines().core
        let commandBuffer = try #require(gpu.queue.makeCommandBuffer())
        let encoder = try #require(commandBuffer.makeComputeCommandEncoder())
        encoder.setComputePipelineState(state)
        encoder.setBuffer(input, offset: 0, index: 0)
        encoder.setBuffer(output, offset: 0, index: 1)
        encoder.setBuffer(panelTables, offset: 0, index: 2)
        encoder.setBytes(&p, length: MemoryLayout<ManualCurveParameters>.stride, index: 3)
        encoder.setBuffer(maskTables, offset: 0, index: 5)
        encoder.setBytes(&block, length: MemoryLayout<LocalMaskParameters>.stride, index: 6)
        encoder.dispatchThreads(MTLSize(width: samples, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: state.threadExecutionWidth, height: 1, depth: 1))
        encoder.endEncoding()
        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()
        let values = output.contents().bindMemory(to: Float.self, capacity: samples * 2)
        var result: (t: Float, exposure: Float) = (0, 0)
        for (i, sample) in sums.enumerated() {
            var sliders = sample.sliders
            let exposure = min(max(sliders.exposureEV, -LocalScene.exposureLimit), LocalScene.exposureLimit)
            result.exposure = max(result.exposure, abs(values[i * 2 + 1] - exposure))
            sliders.exposureEV = values[i * 2 + 1]
            var apart = abs(values[i * 2] - scene.gain(x: sample.x, xb: sample.xb, sliders: sliders, panel: panel))
            if apart > 1e-4 {
                for pixel in -Self.levelUlps...Self.levelUlps {
                    for base in -Self.levelUlps...Self.levelUlps {
                        apart = min(apart, abs(values[i * 2] - scene.gain(x: Self.nudged(sample.x, by: pixel), xb: Self.nudged(sample.xb, by: base),
                                                                         sliders: sliders, panel: panel)))
                    }
                }
            }
            result.t = max(result.t, apart)
        }
        return result
    }

    @Test(arguments: [1, 2, 5, 16])
    func theCoreMatchesLocalSceneToATenThousandthOfAStop(count: Int) throws {
        let gpu = try GPU()
        var rng = SplitMix64(state: UInt64(count) &* 0x51ED)
        var worstT: Float = 0, worstE: Float = 0
        let panels: [ManualAdjustments] = [
            .identity,
            try ManualAdjustments(exposureEV: 0.75, contrast: 40, highlights: -50, shadows: 30, whites: -20, blacks: 15),
            try ManualAdjustments(highlights: -7, shadows: 7),
            try ManualAdjustments(exposureEV: -1.5, highlights: 100, shadows: -100),
        ]
        for stock in try MaskRender.stocks() {
            for var settings in [DevelopSettings(), DevelopSettings(ratedAt: 200, labBalance: SIMD3(0.1, -0.05, 0.03), printExposure: 0.3)] {
                for panel in panels {
                    settings.manual = try ManualRenderSettings(adjustments: panel, referenceStops: 0.4)
                    let found = try worst(gpu, stock: stock, settings: settings, panel: panel, masks: try masks(count, &rng), samples: 4000, &rng)
                    worstT = max(worstT, found.t)
                    worstE = max(worstE, found.exposure)
                }
            }
        }
        MaskRender.report("core parity N=\(count): t \(worstT) stops, summed Exposure \(worstE) stops")
        #expect(worstT <= 1e-4, "\(worstT)")
        #expect(worstE <= 1e-4, "\(worstE)")
    }

    @Test func theBlendBandAndTheFadeMatch() throws {
        let gpu = try GPU()
        var rng = SplitMix64(state: 0xB1E4D)
        var worstT: Float = 0
        for stock in try MaskRender.stocks() {
            for (whites, blacks, highlights, panelValue) in [(Float(40), Float(-10), Float(0), Float(0)), (10, -40, 0, 0), (24.9, -24.9, 0, 0), (25, -25, 0, 0),
                                                             (0, 0, -60, -7), (0, 0, 60, -7), (0, 0, -30, -50), (0, 0, 30, 50), (20, -5, -80, -100)] {
                let mask = Mask(components: [MaskRender.everywhere], adjustments: try ManualAdjustments(highlights: highlights, shadows: highlights / 2, whites: whites, blacks: blacks))
                let panel = try ManualAdjustments(highlights: panelValue, shadows: panelValue)
                var settings = DevelopSettings()
                settings.manual = try ManualRenderSettings(adjustments: panel, referenceStops: 0.2)
                worstT = max(worstT, try worst(gpu, stock: stock, settings: settings, panel: panel, masks: [mask], samples: 4000, &rng).t)
            }
        }
        MaskRender.report("core parity, blend band and fade: t \(worstT) stops")
        #expect(worstT <= 1e-4, "\(worstT)")
    }

    @Test func theClampsAreTheReferences() throws {
        let gpu = try GPU()
        var rng = SplitMix64(state: 0xC1A)
        let values = try ManualAdjustments(exposureEV: 5, contrast: 100, highlights: 100, shadows: 100, whites: 100, blacks: 100)
        let opposed = try ManualAdjustments(exposureEV: -5, contrast: -100, highlights: -100, shadows: -100, whites: 100, blacks: -100)
        for adjustments in [values, opposed] {
            let masks = (0..<16).map { _ in Mask(components: [MaskRender.everywhere], amount: 2, adjustments: adjustments) }
            let settings = DevelopSettings(manual: try ManualRenderSettings(adjustments: .identity, referenceStops: 0))
            let found = try worst(gpu, stock: LightCompilerBaselineTests.toyStock(), settings: settings, panel: .identity, masks: masks, samples: 4000, &rng)
            #expect(found.t <= 1e-4 && found.exposure <= 1e-4, "\(found)")
        }
    }
}

@Suite struct LocalMaskWholeFrameTests {
    private static let pixels = LightToneFrame.pixels()
    private static let width = LightToneFrame.width

    private func settings(_ manual: ManualRenderSettings, film: Bool = false) -> DevelopSettings {
        DevelopSettings(ratedAt: 200, labBalance: SIMD3(0.1, -0.05, 0.03), printExposure: 0.3, grain: film ? 1 : 0, grainSeed: 37,
                        halation: film, sharpen: film, manual: manual, tone: film ? LightCompilerBaselineTests.toneStep : .identity)
    }

    /// Exposure: the panel's own, through the whole film, halation and the tone step included, with the same storage scale in the source. The
    /// panel's gain is the CPU's exp2 and a mask's the GPU's, and at ±1.5 those two differ by one float ulp (measured), so a value can lie
    /// one half-ulp off at a stop that is not whole; at a whole stop both are exact.
    @Test func aWholeFrameMaskEqualsThePanelForExposure() throws {
        let gpu = try GPU()
        var worst = 0, values = 0
        for stock in try MaskRender.stocks() {
            let renderer = try FilmRenderer(gpu: gpu, stock: stock)
            for stops in [Float(-1.5), -1, 1, 1.5, 3, -4] {
                let panel = try MaskRender.manual(ManualAdjustments(exposureEV: stops), reference: 0.3)
                let mask = try MaskRender.manual(masks: [MaskRender.mask(MaskRender.everywhere, ManualAdjustments(exposureEV: stops))], reference: 0.3)
                for film in [false, true] {
                    let a = MaskRender.bits(try renderer.render(try MaskRender.frame(gpu, Self.pixels, width: Self.width), settings: settings(panel, film: film)).image.texture)
                    let b = MaskRender.bits(try renderer.render(try MaskRender.frame(gpu, Self.pixels, width: Self.width), settings: settings(mask, film: film)).image.texture)
                    let difference = MaskRender.difference(a, b)
                    MaskRender.report("whole frame Exposure \(stops) \(stock.id) film \(film): \(difference.count) of \(a.count) differ, worst \(difference.worst) half-ulp")
                    worst = max(worst, difference.worst); values += difference.count
                    if stops == stops.rounded() {
                        #expect(difference.count == 0, "\(stock.id) \(stops) film \(film): \(difference)")
                    } else {
                        #expect(difference.worst <= 8 && Double(difference.count) / Double(a.count) <= 0.002, "\(stock.id) \(stops) film \(film): \(difference)")
                    }
                }
            }
        }
        MaskRender.report("whole frame Exposure, all: \(values) differ, worst \(worst)")
    }

    @Test func aWholeFrameMaskEqualsThePanelForHighlightsAndShadowsAtTheEnds() throws {
        let gpu = try GPU()
        for stock in try MaskRender.stocks() {
            let renderer = try FilmRenderer(gpu: gpu, stock: stock)
            for (highlights, shadows) in [(Float(-100), Float(0)), (100, 0), (0, 100), (0, -100)] {
                let values = try ManualAdjustments(highlights: highlights, shadows: shadows)
                let panel = try MaskRender.manual(values, reference: 0.3)
                let mask = try MaskRender.manual(masks: [MaskRender.mask(MaskRender.everywhere, values)], reference: 0.3)
                let a = MaskRender.bits(try renderer.render(try MaskRender.frame(gpu, Self.pixels, width: Self.width), settings: settings(panel)).image.texture)
                let b = MaskRender.bits(try renderer.render(try MaskRender.frame(gpu, Self.pixels, width: Self.width), settings: settings(mask)).image.texture)
                let difference = MaskRender.difference(a, b)
                MaskRender.report("whole frame H \(highlights) S \(shadows) \(stock.id): \(difference.count) of \(a.count) differ, worst \(difference.worst)")
                #expect(difference.worst <= 4, "\(stock.id) \(highlights) \(shadows): \(difference)")
                #expect(Double(difference.count) / Double(a.count) <= 0.004, "\(stock.id) \(highlights) \(shadows): \(difference)")
            }
        }
    }

    @Test func aWholeFrameMasksEveryControlIsLocalScene() throws {
        let gpu = try GPU()
        var overall: Float = 0
        for stock in try MaskRender.stocks() {
            let renderer = try FilmRenderer(gpu: gpu, stock: stock)
            let cases: [LocalSliders] = [
                LocalSliders(highlights: -50), LocalSliders(highlights: 75), LocalSliders(shadows: 50), LocalSliders(shadows: -33),
                LocalSliders(contrast: 50), LocalSliders(contrast: -100), LocalSliders(whites: 50), LocalSliders(whites: -75), LocalSliders(blacks: 100), LocalSliders(blacks: -50),
                LocalSliders(whites: 40, blacks: -60), LocalSliders(whites: 20, blacks: -10),
                LocalSliders(exposureEV: -1, contrast: 25, highlights: -60, shadows: 40, whites: -20, blacks: -30),
            ]
            for s in cases {
                let values = try ManualAdjustments(exposureEV: s.exposureEV, contrast: s.contrast, highlights: s.highlights, shadows: s.shadows, whites: s.whites, blacks: s.blacks)
                let run = settings(try MaskRender.manual(masks: [MaskRender.mask(MaskRender.everywhere, values)], reference: 0.3))
                let gpuOut = MaskRender.read(try renderer.render(try MaskRender.frame(gpu, Self.pixels, width: Self.width), settings: run).image.texture)
                let cpuOut = try MaskRender.reference(Self.pixels, width: Self.width, stock: stock, settings: run, sliders: { _ in s })
                var worst: Float = 0
                for i in gpuOut.indices { worst = max(worst, MaskRender.apart(gpuOut[i], cpuOut[i])) }
                overall = max(overall, worst)
                #expect(worst <= 0.004, "\(stock.id) \(s): \(worst)")
            }
        }
        MaskRender.report("whole frame GPU against LocalScene through the film: \(overall)")
    }

    @Test func highlightsAndShadowsReadTheBaseBeforeExposure() throws {
        let gpu = try GPU()
        var crossed = false
        for stock in try MaskRender.stocks() {
            let renderer = try FilmRenderer(gpu: gpu, stock: stock)
            for stops in [Float(-1.5), 1.5] {
                for s in [LocalSliders(exposureEV: stops, highlights: -100), LocalSliders(exposureEV: stops, shadows: 100), LocalSliders(exposureEV: stops, highlights: -50, shadows: 50)] {
                    let values = try ManualAdjustments(exposureEV: s.exposureEV, highlights: s.highlights, shadows: s.shadows)
                    let run = settings(try MaskRender.manual(masks: [MaskRender.mask(MaskRender.everywhere, try ManualAdjustments(exposureEV: stops)),
                                                                     MaskRender.mask(MaskRender.everywhere, try values.setting(.exposure, to: 0))], reference: 0.3))
                    let gpuOut = MaskRender.read(try renderer.render(try MaskRender.frame(gpu, Self.pixels, width: Self.width), settings: run).image.texture)
                    let unexposed = try MaskRender.reference(Self.pixels, width: Self.width, stock: stock, settings: run, sliders: { _ in s })
                    let exposed = try MaskRender.reference(Self.pixels, width: Self.width, stock: stock, settings: run, sliders: { _ in s }, exposedBase: true)
                    var worst: Float = 0, across: Float = 0
                    for i in gpuOut.indices {
                        worst = max(worst, MaskRender.apart(gpuOut[i], unexposed[i]))
                        across = max(across, MaskRender.apart(gpuOut[i], exposed[i]))
                    }
                    #expect(worst <= 0.004, "\(stock.id) \(s): \(worst)")
                    if across > 0.01 { crossed = true }
                }
            }
        }
        #expect(crossed, "reading the base after Exposure should have shown")
    }
}

enum LightToneFrame {
    static let width = LightToneGPUTests.width
    static func pixels() -> [SIMD3<Float>] { LightToneGPUTests.pixels() }
}

@Suite struct LocalMaskLawTests {
    private let pixels = LightToneFrame.pixels(), width = LightToneFrame.width

    private func render(_ gpu: GPU, _ renderer: FilmRenderer, _ masks: [Mask], panel: ManualAdjustments = .identity, picture: MaskSpace? = nil) throws -> [UInt16] {
        let frame = try MaskRender.frame(gpu, pixels, width: width, picture: picture)
        let settings = DevelopSettings(halation: true, manual: try MaskRender.manual(panel, masks: masks, reference: 0.4))
        return MaskRender.bits(try renderer.render(frame, settings: settings).image.texture)
    }

    private static func overlapping() throws -> [Mask] {
        [MaskRender.mask(MaskRender.linear(0, 0, 0.9, 0.6), try ManualAdjustments(exposureEV: -1.5, whites: 30)),
         MaskRender.mask(MaskRender.radial(0.5, 0.33, 0.35, 0.3, feather: 60), try ManualAdjustments(contrast: 30, highlights: -60, blacks: -40), amount: 1.5)]
    }

    @Test func twoMasksInEitherOrderRenderTheSameBytes() throws {
        let gpu = try GPU()
        for stock in try MaskRender.stocks() {
            let renderer = try FilmRenderer(gpu: gpu, stock: stock)
            let masks = try Self.overlapping()
            for panel in [ManualAdjustments.identity, try ManualAdjustments(exposureEV: 0.5, shadows: 30, whites: -10)] {
                #expect(try render(gpu, renderer, masks, panel: panel) == render(gpu, renderer, masks.reversed(), panel: panel), "\(stock.id)")
            }
        }
    }

    @Test func sixteenMasksInEitherOrderAgreeToATenThousandthOfAStop() throws {
        let gpu = try GPU()
        var rng = SplitMix64(state: 0x16)
        var masks: [Mask] = []
        for i in 0..<16 {
            let values = try ManualAdjustments(exposureEV: Float.random(in: -0.5...0.5, using: &rng), contrast: Float.random(in: -20...20, using: &rng),
                                               highlights: Float.random(in: -20...20, using: &rng), shadows: Float.random(in: -20...20, using: &rng),
                                               whites: Float.random(in: -20...20, using: &rng), blacks: Float.random(in: -20...20, using: &rng))
            masks.append(MaskRender.mask(MaskRender.radial(0.1 + 0.05 * Float(i), 0.33, 0.5, 0.4, feather: 75), values))
        }
        for stock in try MaskRender.stocks() {
            let renderer = try FilmRenderer(gpu: gpu, stock: stock)
            let a = try render(gpu, renderer, masks), b = try render(gpu, renderer, masks.reversed())
            let difference = MaskRender.difference(a, b)
            MaskRender.report("sixteen masks reversed \(stock.id): \(difference.count) of \(a.count), worst \(difference.worst) half-ulp")
            #expect(difference.worst <= 8, "\(stock.id): \(difference)")
        }
        let scene = LocalScene(referenceStops: 0, stock: LightCompilerBaselineTests.toyStock(), settings: DevelopSettings())
        for _ in 0..<2000 {
            let entries = masks.map { mask -> (mask: LocalSliders, coverage: Float, amount: Float) in
                (LocalSliders(exposureEV: mask.adjustments.exposureEV, contrast: mask.adjustments.contrast, highlights: mask.adjustments.highlights,
                              shadows: mask.adjustments.shadows, whites: mask.adjustments.whites, blacks: mask.adjustments.blacks),
                 Float.random(in: 0...1, using: &rng), mask.amount)
            }
            let x = Float.random(in: -10...6, using: &rng)
            let forward = scene.gain(x: x, xb: x, sliders: LocalSliders(summing: entries), panel: .none)
            let backward = scene.gain(x: x, xb: x, sliders: LocalSliders(summing: entries.reversed()), panel: .none)
            #expect(abs(forward - backward) <= 1e-4)
        }
    }

    @Test func amountZeroIsANoOp() throws {
        let gpu = try GPU()
        let renderer = try FilmRenderer(gpu: gpu, stock: LightCompilerBaselineTests.toyStock())
        let kept = try Self.overlapping()[0]
        let silent = MaskRender.mask(MaskRender.radial(0.3, 0.3, 0.2, 0.2), try ManualAdjustments(exposureEV: 3, whites: -80), amount: 0)
        let alone = try render(gpu, renderer, [kept])
        #expect(try render(gpu, renderer, [kept, silent]) == alone)
        #expect(try render(gpu, renderer, [silent, kept]) == alone)
    }

    @Test func aDisabledMaskRendersAsNone() throws {
        let gpu = try GPU()
        for stock in try [LightCompilerBaselineTests.toyStock()] + LightCompilerBaselineTests.bakedStocks.prefix(1).map({ try Stock.load(from: $0) }) {
            let renderer = try FilmRenderer(gpu: gpu, stock: stock)
            var masks = try Self.overlapping()
            let alone = try render(gpu, renderer, [masks[0]])
            let both = try render(gpu, renderer, masks)
            let bakes = gpu.maskFields.statistics.bakes
            masks[1].isEnabled = false
            #expect(try render(gpu, renderer, masks) == alone, "\(stock.id)")
            #expect(gpu.maskFields.statistics.bakes == bakes, "turning a mask off bakes nothing")
            #expect(both != alone)
        }
    }

    @Test func aSliderBuildsNoTableAndNoField() throws {
        let gpu = try GPU()
        let renderer = try FilmRenderer(gpu: gpu, stock: LightCompilerBaselineTests.toyStock())
        var mask = MaskRender.mask(MaskRender.linear(0, 0, 0.9, 0.6), try ManualAdjustments(exposureEV: -1))
        func run(_ settings: DevelopSettings) throws { _ = try renderer.render(try MaskRender.frame(gpu, pixels, width: width), settings: settings) }
        func settings(_ mask: Mask, reference: Float = 0.4, panel: ManualAdjustments = .identity, print: Float = 0) throws -> DevelopSettings {
            DevelopSettings(printExposure: print, manual: try MaskRender.manual(panel, masks: [mask], reference: reference))
        }
        try run(settings(mask))
        #expect(renderer.localTablesBuilt == 1)
        let fields = gpu.maskFields.statistics.bakes
        for value in [Float(-0.8), -0.2, 1.3] {
            mask.adjustments = try mask.adjustments.setting(.exposure, to: value)
            try run(settings(mask))
            mask.amount = 0.5 + abs(value)
            try run(settings(mask))
        }
        try run(settings(mask, panel: try ManualAdjustments(exposureEV: 1, contrast: 40, highlights: 20)))
        #expect(renderer.localTablesBuilt == 1)
        #expect(gpu.maskFields.statistics.bakes == fields)
        try run(settings(mask, reference: 0.5))
        #expect(renderer.localTablesBuilt == 2)
        try run(settings(mask, reference: 0.5, print: 0.25))
        #expect(renderer.localTablesBuilt == 3)
        try run(DevelopSettings(ratedAt: 800, printExposure: 0.25, manual: try MaskRender.manual(masks: [mask], reference: 0.5)))
        #expect(renderer.localTablesBuilt == 4)
        try run(DevelopSettings(ratedAt: 800, labBalance: SIMD3(0.1, 0, 0), printExposure: 0.25, manual: try MaskRender.manual(masks: [mask], reference: 0.5)))
        #expect(renderer.localTablesBuilt == 5)
    }

    @Test func aMaskCarryingHighlightsOrShadowsNeedsTheBaseField() throws {
        func manual(_ mask: Mask) throws -> ManualRenderSettings { try MaskRender.manual(masks: [mask]) }
        let highlights = try ManualAdjustments(highlights: -30), shadows = try ManualAdjustments(shadows: 30), other = try ManualAdjustments(exposureEV: 1, contrast: 20)
        #expect(try manual(MaskRender.mask(MaskRender.everywhere, highlights)).needsToneBase)
        #expect(try manual(MaskRender.mask(MaskRender.everywhere, shadows)).needsToneBase)
        #expect(try !manual(MaskRender.mask(MaskRender.everywhere, other)).needsToneBase)
        #expect(try !manual(MaskRender.mask(MaskRender.everywhere, highlights, amount: 0)).needsToneBase)
        #expect(try !manual(MaskRender.mask(MaskRender.everywhere, highlights, isEnabled: false)).needsToneBase)
        #expect(try !manual(MaskRender.mask(MaskRender.everywhere, highlights)).needsToneTables, "a mask's tables are not the panel's")
    }

    @Test func inPlaceAndSeparateOutputsMatchWithMasks() throws {
        let gpu = try GPU()
        for stock in try [LightCompilerBaselineTests.toyStock()] + LightCompilerBaselineTests.bakedStocks.prefix(2).map({ try Stock.load(from: $0) }) {
            let renderer = try FilmRenderer(gpu: gpu, stock: stock)
            let curves = try ToneCurves(tone: ToneCurves.Preset.softContrast.curve)
            let panel = try ManualAdjustments(exposureEV: 0.3, contrast: 20, shadows: 20, curves: curves)
            let settings = DevelopSettings(grain: 1, grainSeed: 13, halation: true, sharpen: true, manual: try MaskRender.manual(panel, masks: try Self.overlapping(), reference: 0.5),
                                           tone: LightCompilerBaselineTests.toneStep)
            let separate = try renderer.render(try MaskRender.frame(gpu, pixels, width: width), settings: settings)
            let inPlace = try renderer.render(try MaskRender.frame(gpu, pixels, width: width), settings: settings, inPlace: true)
            #expect(MaskRender.bits(separate.image.texture) == MaskRender.bits(inPlace.image.texture), "\(stock.id)")
        }
    }

    @Test func curvesActAfterTheMasks() throws {
        let gpu = try GPU()
        let renderer = try FilmRenderer(gpu: gpu, stock: LightCompilerBaselineTests.toyStock())
        let curves = try ToneCurves(tone: ToneCurves.Preset.softContrast.curve)
        let values = try ManualAdjustments(exposureEV: -1)
        func run(_ panel: ManualAdjustments, _ masks: [Mask]) throws -> [SIMD3<Float>] {
            let settings = DevelopSettings(manual: try MaskRender.manual(panel, masks: masks))
            return MaskRender.read(try renderer.render(try MaskRender.frame(gpu, pixels, width: width), settings: settings).image.texture)
        }
        let plain = try run(.identity, [MaskRender.mask(MaskRender.everywhere, values)])
        let curved = try run(ManualAdjustments(curves: curves), [MaskRender.mask(MaskRender.everywhere, values)])
        let compiled = try curves.compiled()
        for i in plain.indices { #expect(MaskRender.apart(compiled.applying(to: plain[i]), curved[i]) <= 0.002) }
    }

    @Test func theRenderKeyFollowsTheSetAndItsSliders() throws {
        let picture = try MaskSpace(width: 96, height: 64)
        var mask = MaskRender.mask(MaskRender.linear(0, 0, 0.9, 0.6), try ManualAdjustments(exposureEV: -1))
        let base = DevelopSettings(manual: try MaskRender.manual(masks: [mask]))
        let identity = try MaskSlots(masks: base.manual.adjustments.masks, picture: picture).identity
        #expect(RenderGraph.version(for: base).contains("+masks-" + MaskSet.currentVersion))

        mask.adjustments = try mask.adjustments.setting(.exposure, to: -1.25)
        let slid = DevelopSettings(manual: try MaskRender.manual(masks: [mask]))
        #expect(slid != base)
        #expect(try MaskSlots(masks: slid.manual.adjustments.masks, picture: picture).identity == identity)
        #expect(RenderGraph.version(for: slid) == RenderGraph.version(for: base))

        mask.components = [MaskRender.linear(0, 0, 0.9, 0.5)]
        let moved = DevelopSettings(manual: try MaskRender.manual(masks: [mask]))
        #expect(moved != slid)
        #expect(try MaskSlots(masks: moved.manual.adjustments.masks, picture: picture).identity != identity)
    }
}

@Suite struct LocalMaskRefinementSlotTests {
    private func coefficients(_ gpu: GPU, value: Float) throws -> MTLTexture {
        let texture = try gpu.makeTexture(width: 2, height: 2, usage: .shaderRead)
        var filled = [Float16](repeating: 0, count: 16)
        for i in 0..<4 { filled[i * 4 + 3] = Float16(value) }
        filled.withUnsafeBytes { texture.replace(region: MTLRegionMake2D(0, 0, 2, 2), mipmapLevel: 0, withBytes: $0.baseAddress!, bytesPerRow: 16) }
        return texture
    }

    @Test func aRefinedSlotReplacesItsCoverageAndNothingElseOnThePhase1Path() throws {
        let gpu = try GPU()
        let negative = try MaskRender.Negative(gpu, stock: LightCompilerBaselineTests.toyStock())
        let frame = try MaskRender.frame(gpu, LightToneFrame.pixels(), width: LightToneFrame.width)
        let values = try ManualAdjustments(exposureEV: -1.5, whites: 20, blacks: -30)
        func settings(_ masks: [Mask]) throws -> DevelopSettings { DevelopSettings(halation: true, manual: try MaskRender.manual(masks: masks, reference: 0.2)) }
        let none = try settings([MaskRender.mask(MaskRender.nowhere, values), MaskRender.mask(MaskRender.nowhere, values)])
        let whole = try settings([MaskRender.mask(MaskRender.nowhere, values), MaskRender.mask(MaskRender.everywhere, values)])
        let dark = try negative.run(frame, settings: whole)
        let plain = try negative.run(frame, settings: none)
        #expect(dark.densities != plain.densities)

        let one = try coefficients(gpu, value: 1), zero = try coefficients(gpu, value: 0)
        let off = try negative.run(frame, settings: none) { scene in
            scene.masks?.refinedCoefficients = [one, one, one, one]
        }
        #expect(off.densities == plain.densities)
        let on = try negative.run(frame, settings: none) { scene in
            scene.masks?.refinedCoefficients[2] = one
            scene.masks?.refinement.refined = 0b0100
            scene.masks?.refinement.slot = SIMD4(0, 0, 1, 0)
        }
        #expect(on.densities == dark.densities)
        #expect(on.field == dark.field)
        let inverted = try negative.run(frame, settings: none) { scene in
            scene.masks?.refinedCoefficients[3] = zero
            scene.masks?.refinement.refined = 0b1000
            scene.masks?.refinement.invert = 0b1000
            scene.masks?.refinement.slot = SIMD4(0, 0, 0, 1)
        }
        #expect(inverted.densities == dark.densities)
    }
}

@Suite struct LocalMaskStorageTests {
    @Test func theGainBoundHoldsOnEveryStackAndIsNotTheLawsLimit() throws {
        var rng = SplitMix64(state: 0x60)
        for stock in try MaskRender.stocks() {
            let settings = DevelopSettings()
            let scene = LocalScene(referenceStops: 0.3, stock: stock, settings: settings), bounds = LocalMaskBounds(scene)
            for count in [1, 3, 8, 16] {
                for round in 0..<30 {
                    let masks: [Mask] = try (0..<count).map { _ in
                        func tone() -> Float { Bool.random(using: &rng) ? 0 : Float.random(in: -100...100, using: &rng) }
                        return Mask(components: [MaskRender.everywhere], amount: Float.random(in: 0...2, using: &rng),
                                    adjustments: try ManualAdjustments(exposureEV: Float.random(in: -5...5, using: &rng), contrast: tone(), highlights: tone(), shadows: tone(), whites: tone(), blacks: tone()))
                    }
                    let panelValues = round % 2 == 0 ? ManualAdjustments.identity : try ManualAdjustments(highlights: -50, shadows: 40, whites: 20)
                    var run = settings
                    run.manual = try ManualRenderSettings(adjustments: panelValues, referenceStops: 0.3)
                    let tables = try run.manual.toneTables(stock: stock, settings: run)
                    let panel = try LocalScene.Panel(run.manual, tables: tables)
                    let bound = bounds.maximumGain(masks: masks, panel: panel, panelGain: tables?.maximumGain ?? 0)
                    let exposure = LocalMaskBounds.maximumExposure(masks: masks)
                    #expect(bound >= 0 && bound <= LocalScene.gainLimit && exposure >= 0 && exposure <= LocalScene.exposureLimit)
                    for _ in 0..<80 {
                        var sum = LocalSliders.zero
                        for mask in masks {
                            let coverage = [Float(0), 1, Float.random(in: 0...1, using: &rng)].randomElement(using: &rng)!
                            sum.add(LocalSliders(exposureEV: mask.adjustments.exposureEV, contrast: mask.adjustments.contrast, highlights: mask.adjustments.highlights,
                                                 shadows: mask.adjustments.shadows, whites: mask.adjustments.whites, blacks: mask.adjustments.blacks),
                                    coverage: coverage, amount: mask.amount)
                        }
                        let x = Float.random(in: -22...12, using: &rng)
                        let t = scene.gain(x: x, xb: x + Float.random(in: -4...4, using: &rng), sliders: sum, panel: panel)
                        #expect(t <= bound + 1e-4, "\(stock.id) \(count): \(t) over \(bound)")
                        #expect(min(sum.exposureEV, LocalScene.exposureLimit) <= exposure + 1e-3)
                    }
                }
            }
        }
    }

    @Test func anOrdinaryMasksScaleIsItsOwn() throws {
        let gpu = try GPU()
        let renderer = try FilmRenderer(gpu: gpu, stock: LightCompilerBaselineTests.toyStock())
        let frame = try MaskRender.frame(gpu, LightToneFrame.pixels(), width: LightToneFrame.width)
        func stops(_ masks: [Mask], panel: ManualAdjustments = .identity, rated: Float = 0) throws -> Float {
            let settings = DevelopSettings(manual: try MaskRender.manual(panel, masks: masks))
            let (scene, _) = try renderer.sceneInputs(frame, settings: settings, exposureStops: rated, printOffset: .zero)
            return HalationField.storageStops(exposureStops: rated, scene: scene)
        }
        func exposure(_ stops: Float) throws -> ManualAdjustments { try ManualAdjustments(exposureEV: stops) }
        #expect(try stops([MaskRender.mask(MaskRender.everywhere, exposure(-1.5))]) == 0)
        #expect(try stops([MaskRender.mask(MaskRender.everywhere, exposure(1))]) == 1)
        #expect(try stops([MaskRender.mask(MaskRender.everywhere, exposure(1.5))], rated: 2) == 4)
        #expect(try stops([MaskRender.mask(MaskRender.everywhere, exposure(1))], panel: exposure(2)) == 3)
        #expect(try stops([MaskRender.mask(MaskRender.everywhere, exposure(5), amount: 2), MaskRender.mask(MaskRender.everywhere, exposure(5), amount: 2)]) == 16)
        let tone = try stops([MaskRender.mask(MaskRender.everywhere, ManualAdjustments(whites: 50))])
        #expect(tone >= 0 && tone <= 3, "\(tone)")
        let all = (0..<16).map { _ in MaskRender.mask(MaskRender.everywhere, (try? exposure(5)) ?? .identity, amount: 2) }
        #expect(try stops(all, rated: 3) == LocalMaskInputs.storageStopsLimit)
    }

    private func patches(_ value: Float, dim: Float = 0.01) -> (pixels: [SIMD3<Float>], width: Int) {
        let width = 512, height = 256
        var pixels = [SIMD3<Float>](repeating: SIMD3(repeating: dim), count: width * height)
        for y in 118..<138 {
            for x in 60..<80 { pixels[y * width + x] = SIMD3(repeating: value) }
            for x in 430..<450 { pixels[y * width + x] = SIMD3(repeating: value) }
        }
        return (pixels, width)
    }

    private func field(_ gpu: GPU, renderer: FilmRenderer, stock: Stock, pixels: [SIMD3<Float>], width: Int, masks: [Mask],
                       panel: ManualAdjustments = .identity) throws -> [SIMD3<Float>] {
        let settings = DevelopSettings(halation: true, manual: try MaskRender.manual(panel, masks: masks))
        let frame = try MaskRender.frame(gpu, pixels, width: width)
        let (scene, _) = try renderer.sceneInputs(frame, settings: settings, exposureStops: 0, printOffset: .zero)
        let halation = try #require(stock.halation)
        return MaskRender.read(try HalationField(gpu: gpu).field(for: frame, exposureStops: 0, halation: halation, scene: scene).texture)
    }

    @Test func noHighlightLosesPrecisionUnderAWholeFrameMask() throws {
        let gpu = try GPU()
        let stock = LightCompilerBaselineTests.toyStock()
        let renderer = try FilmRenderer(gpu: gpu, stock: stock)
        let light: Float = 40
        var worst: Float = 0
        for stops in [Float(5), 10] {
            let gained = patches(light * exp2(stops), dim: 0.01 * exp2(stops))
            let plain = patches(light)
            let truth = try field(gpu, renderer: renderer, stock: stock, pixels: gained.pixels, width: gained.width, masks: [])
            let masked = try field(gpu, renderer: renderer, stock: stock, pixels: plain.pixels, width: plain.width,
                                   masks: [MaskRender.mask(MaskRender.everywhere, try ManualAdjustments(exposureEV: stops / 2), amount: 2)])
            for i in truth.indices where truth[i].x > 1 { worst = max(worst, abs(masked[i].x / truth[i].x - 1)) }
        }
        MaskRender.report("whole-frame gain to +10, field against a frame with that light: worst \(worst)")
        #expect(worst <= 2e-3, "\(worst)")
    }

    @Test func atTheLawsLimitsAHighlightWithNoGainKeepsItsHalo() throws {
        let gpu = try GPU()
        for stock in try MaskRender.stocks() where stock.halation != nil {
            let renderer = try FilmRenderer(gpu: gpu, stock: stock)
            let (pixels, width) = patches(40)
            let left = MaskRender.linear(0.2, 0, 0.3, 0)
            let values = try ManualAdjustments(exposureEV: 5, contrast: 100, highlights: 100, shadows: 100, whites: 100, blacks: 100)
            let masks = (0..<16).map { _ in MaskRender.mask(left, values, amount: 2) }
            let plain = try field(gpu, renderer: renderer, stock: stock, pixels: pixels, width: width, masks: [])
            let masked = try field(gpu, renderer: renderer, stock: stock, pixels: pixels, width: width, masks: masks)
            var worst: Float = 0, peak: Float = 0
            let brightest = plain.map(\.x).max() ?? 1
            var finite = true
            for (i, rgb) in plain.enumerated() {
                finite = finite && masked[i].x.isFinite && masked[i].y.isFinite && masked[i].z.isFinite
                peak = max(peak, masked[i].x)
                if i % width >= 300 && rgb.x > 0.05 * brightest { worst = max(worst, abs(masked[i].x / rgb.x - 1)) }
            }
            #expect(finite, "\(stock.id)")
            MaskRender.report("law's limits, \(stock.id): unmasked patch's halo off by \(worst), masked peak \(peak)")
            #expect(worst <= 0.02, "\(stock.id): \(worst)")
            #expect(peak >= 1000, "\(stock.id): the gained patch's halo should be far over white: \(peak)")
        }
    }
}

@Suite struct LocalMaskExtremeTests {
    private func pixels() -> [SIMD3<Float>] {
        var out = LightCompilerBaselineTests.pixels()
        for i in stride(from: 11, to: out.count, by: 97) { out[i] = SIMD3(.nan, 0.2, 0.3) }
        for i in stride(from: 13, to: out.count, by: 97) { out[i] = SIMD3(repeating: .nan) }
        for i in stride(from: 17, to: out.count, by: 97) { out[i] = SIMD3(65504, -65504, 1) }
        return out
    }

    @Test func everythingStaysFiniteAtTheExtremes() throws {
        let gpu = try GPU()
        let width = LightCompilerBaselineTests.width
        for stock in try MaskRender.stocks() {
            let renderer = try FilmRenderer(gpu: gpu, stock: stock)
            let sets: [(String, ManualAdjustments)] = [
                ("all up", try ManualAdjustments(exposureEV: 5, contrast: 100, highlights: 100, shadows: 100, whites: 100, blacks: 100)),
                ("all down", try ManualAdjustments(exposureEV: -5, contrast: -100, highlights: -100, shadows: -100, whites: -100, blacks: -100)),
                ("stretch", try ManualAdjustments(exposureEV: 5, contrast: 100, highlights: -100, shadows: 100, whites: 100, blacks: -100)),
            ]
            for (name, values) in sets {
                for shape in [MaskRender.everywhere, MaskRender.linear(0, 0, 0.5, 0.3)] {
                    let masks = (0..<16).map { _ in MaskRender.mask(shape, values, amount: 2) }
                    for panel in [ManualAdjustments.identity, try ManualAdjustments(exposureEV: 5, contrast: 100, highlights: 100, shadows: -100, whites: -100, blacks: 100)] {
                        let settings = DevelopSettings(ratedAt: 100, labBalance: SIMD3(0.5, -0.5, 0.2), printExposure: 1, grain: 1, grainSeed: 5, halation: true, sharpen: true,
                                                       manual: try MaskRender.manual(panel, masks: masks, reference: -2), tone: LightCompilerBaselineTests.toneStep)
                        let output = try renderer.render(try MaskRender.frame(gpu, pixels(), width: width), settings: settings)
                        let values = MaskRender.read(output.image.texture)
                        #expect(values.allSatisfy { $0.x.isFinite && $0.y.isFinite && $0.z.isFinite }, "\(stock.id) \(name)")
                    }
                }
            }
        }
    }
}

@Suite struct LocalMaskPreviewTests {
    private static let picture = try! MaskSpace(width: 7008, height: 4672)
    private static let sizes: [(Int, Int)] = [(4912, 3275), (3800, 2533), (2190, 1460), (960, 640)]

    private final class Sampler {
        let gpu: GPU
        let sample: MTLComputePipelineState
        let average: MTLComputePipelineState
        init(_ gpu: GPU) throws {
            self.gpu = gpu
            let library = try gpu.device.makeLibrary(source: Self.source, options: nil)
            sample = try gpu.device.makeComputePipelineState(function: try #require(library.makeFunction(name: "sample_channel")))
            average = try gpu.device.makeComputePipelineState(function: try #require(library.makeFunction(name: "area_average")))
        }
        func target(width: Int, height: Int) throws -> MTLTexture {
            try GPU.makeTexture(device: gpu.device, width: width, height: height, usage: [.shaderRead, .shaderWrite], pixelFormat: .r32Float)
        }
        private func run(_ state: MTLComputePipelineState, _ a: MTLTexture, _ out: MTLTexture) throws {
            let commandBuffer = try #require(gpu.queue.makeCommandBuffer())
            let encoder = try #require(commandBuffer.makeComputeCommandEncoder())
            encoder.setComputePipelineState(state)
            encoder.setTexture(a, index: 0)
            encoder.setTexture(out, index: 1)
            encoder.dispatchPixels(state, width: out.width, height: out.height)
            encoder.endEncoding()
            commandBuffer.commit()
            commandBuffer.waitUntilCompleted()
        }
        func sampled(_ array: MTLTexture, width: Int, height: Int) throws -> MTLTexture {
            let out = try target(width: width, height: height)
            try run(sample, array, out)
            return out
        }
        func areaAveraged(_ source: MTLTexture, width: Int, height: Int) throws -> MTLTexture {
            let out = try target(width: width, height: height)
            try run(average, source, out)
            return out
        }
        func read(_ texture: MTLTexture) -> [Float] {
            var values = [Float](repeating: 0, count: texture.width * texture.height)
            values.withUnsafeMutableBytes { texture.getBytes($0.baseAddress!, bytesPerRow: texture.width * 4, from: MTLRegionMake2D(0, 0, texture.width, texture.height), mipmapLevel: 0) }
            return values
        }
        private static let source = """
        #include <metal_stdlib>
        using namespace metal;
        kernel void sample_channel(texture2d_array<float, access::sample> coverage [[texture(0)]],
                                   texture2d<float, access::write> out [[texture(1)]], uint2 gid [[thread_position_in_grid]]) {
            constexpr sampler bilinear(coord::normalized, address::clamp_to_edge, filter::linear);
            float2 uv = (float2(gid) + 0.5f) / float2(out.get_width(), out.get_height());
            out.write(coverage.sample(bilinear, uv, 0).x, gid);
        }
        kernel void area_average(texture2d<float, access::read> source [[texture(0)]],
                                 texture2d<float, access::write> out [[texture(1)]], uint2 gid [[thread_position_in_grid]]) {
            uint sw = source.get_width(), sh = source.get_height(), dw = out.get_width(), dh = out.get_height();
            uint x0 = gid.x * sw, x1 = x0 + sw, y0 = gid.y * sh, y1 = y0 + sh;
            float sum = 0.0f, weights = 0.0f;
            for (uint y = y0 / dh; y < min((y1 + dh - 1) / dh, sh); y++) {
                float wy = float(min((y + 1) * dh, y1) - max(y * dh, y0));
                for (uint x = x0 / dw; x < min((x1 + dw - 1) / dw, sw); x++) {
                    float w = wy * float(min((x + 1) * dw, x1) - max(x * dw, x0));
                    sum += w * source.read(uint2(x, y)).r;
                    weights += w;
                }
            }
            out.write(float4(sum / weights), gid);
        }
        """
    }

    private func frame(_ gpu: GPU, width: Int, height: Int, picture: MaskSpace?) throws -> LinearFrame {
        LinearFrame(image: PooledTexture(unpooled: try gpu.makeTexture(width: 4, height: 4)), decoderVersion: "mask-test", scale: Float(width) / 7008, picture: picture)
    }

    @Test func everySizeOfAPictureReadsTheDevelopsField() throws {
        let gpu = try GPU()
        let sampler = try Sampler(gpu)
        let shapes: [(String, Float?, MaskComponent)] = [
            ("radial feather 0", 0.0032, MaskRender.radial(0.5, 0.33, 0.3, 0.3, feather: 0)),
            ("radial feather 5", 0.0032, MaskRender.radial(0.5, 0.33, 0.3, 0.3, feather: 5)),
            ("radial feather 10", 0.0032, MaskRender.radial(0.5, 0.33, 0.3, 0.3, feather: 10)),
            ("radial feather 50", 0.0032, MaskRender.radial(0.5, 0.33, 0.3, 0.3, feather: 50)),
            ("linear long", 0.0032, MaskRender.linear(0.5, 0.05, 0.5, 0.62)),
        ]
        for (name, _, shape) in shapes {
            let set = try MaskSet(masks: [MaskRender.mask(shape, try ManualAdjustments(exposureEV: -1))])
            let cache = MaskFieldCache(device: gpu.device, queue: gpu.queue)
            let develop = try #require(try cache.coverage(for: set, picture: Self.picture))
            let full = try sampler.sampled(develop.texture, width: Self.picture.width, height: Self.picture.height)
            for (width, height) in Self.sizes {
                let picture = try frame(gpu, width: width, height: height, picture: Self.picture).maskPicture
                let coverage = try #require(try cache.coverage(for: set, picture: picture))
                #expect(coverage.texture === develop.texture, "\(name) at \(width): one field")
                let preview = sampler.read(try sampler.sampled(coverage.texture, width: width, height: height))
                let resized = sampler.read(try sampler.areaAveraged(full, width: width, height: height))
                var worst: Float = 0
                for i in preview.indices { worst = max(worst, abs(preview[i] - resized[i])) }
                MaskRender.report("preview field \(name) at \(width): worst \(worst)")
                if !name.hasSuffix("feather 0") { #expect(worst <= 0.0032, "\(name) at \(width): \(worst)") }
            }
            #expect(cache.statistics.bakes == 1 && cache.statistics.allocations == 1, "\(name): \(cache.statistics)")
        }
    }

    @Test func aPreviewAgreesWithTheDevelopThroughTheFilm() throws {
        let gpu = try GPU()
        let large = (width: 2190, height: 1460), small = (width: 960, height: 640)
        var pixels = [SIMD3<Float>](repeating: .zero, count: large.width * large.height)
        for y in 0..<large.height {
            for x in 0..<large.width {
                let u = Float(x) / Float(large.width), v = Float(y) / Float(large.height)
                let stops = -3 + 5 * v + 0.8 * sin(u * 5)
                let light = 0.18 * exp2(stops)
                pixels[y * large.width + x] = SIMD3(light * (0.9 + 0.2 * u), light, light * (1.1 - 0.2 * u))
            }
        }
        let resize = try AreaResize(gpu: gpu)
        func resized(_ texture: MTLTexture) throws -> MTLTexture {
            let out = try gpu.makeTexture(width: small.width, height: small.height)
            let commandBuffer = try #require(gpu.queue.makeCommandBuffer())
            try resize.encode(texture, to: out, into: commandBuffer)
            commandBuffer.commit()
            commandBuffer.waitUntilCompleted()
            return out
        }
        let develop = try MaskRender.frame(gpu, pixels, width: large.width, picture: Self.picture)
        let preview = LinearFrame(image: PooledTexture(unpooled: try resized(develop.texture)), decoderVersion: "mask-test", scale: 960.0 / 2190, picture: Self.picture)
        let masks = [MaskRender.mask(MaskRender.linear(0.5, 0.05, 0.5, 0.62), try ManualAdjustments(exposureEV: -1.5)),
                     MaskRender.mask(MaskRender.radial(0.4, 0.3, 0.3, 0.2, feather: 50), try ManualAdjustments(contrast: 20, highlights: -40, shadows: 40, whites: 25, blacks: -15), amount: 1.25)]
        for stock in try MaskRender.stocks() {
            let renderer = try FilmRenderer(gpu: gpu, stock: stock)
            let settings = DevelopSettings(halation: stock.halation != nil, manual: try MaskRender.manual(masks: masks, reference: 0.2))
            let big = try renderer.render(develop, settings: settings)
            let little = try renderer.render(preview, settings: settings)
            let a = MaskRender.read(try resized(big.image.texture)), b = MaskRender.read(little.image.texture)
            var differences = a.indices.map { abs(MaskRender.lightness(a[$0]) - MaskRender.lightness(b[$0])) }
            differences.sort()
            let p99 = differences[differences.count * 99 / 100], worst = differences.last ?? 0
            MaskRender.report("preview against develop \(stock.id): p50 \(differences[differences.count / 2]) p99 \(p99) max \(worst)")
            #expect(p99 < 0.1, "\(stock.id): \(p99)")
        }
    }

    @Test(arguments: [Float(-5), 5])
    func aStrongGradientHasNoBands(stops: Float) throws {
        let gpu = try GPU()
        let width = 4912, height = 16
        let light: Float = 0.18 * exp2(-stops / 2)
        let pixels = [SIMD3<Float>](repeating: SIMD3(repeating: light), count: width * height)
        for stock in try MaskRender.stocks() {
            let renderer = try FilmRenderer(gpu: gpu, stock: stock)
            let mask = MaskRender.mask(MaskRender.linear(0, 0, Float(1), 0), try ManualAdjustments(exposureEV: stops))
            let settings = DevelopSettings(manual: try MaskRender.manual(masks: [mask]))
            let output = MaskRender.read(try renderer.render(try MaskRender.frame(gpu, pixels, width: width), settings: settings).image.texture)
            let row = (0..<width).map { MaskRender.lightness(output[8 * width + $0]) }
            var worst: Float = 0, rises = 0, falls = 0
            for x in 1..<width {
                let step = row[x] - row[x - 1]
                worst = max(worst, abs(step))
                if step > 0 { rises += 1 } else if step < 0 { falls += 1 }
            }
            let ramp = (0..<width).map { x -> SIMD3<Float> in
                let t = (Float(x) + 0.5) / Float(width)
                return SIMD3(repeating: light * exp2(stops * (1 - (1 - cos(.pi * min(max((t + 0.046) / 1.017, 0), 1))) / 2)))
            }
            let plain = MaskRender.read(try renderer.render(try MaskRender.frame(gpu, Array(repeating: ramp, count: 2).flatMap { $0 }, width: width),
                                                            settings: DevelopSettings()).image.texture)
            let plainRow = (0..<width).map { MaskRender.lightness(plain[$0]) }
            var own: Float = 0
            for x in 1..<width { own = max(own, abs(plainRow[x] - plainRow[x - 1])) }
            MaskRender.report("banding \(stops) EV \(stock.id): neighbours at most \(worst) L*, \(rises) rises, \(falls) falls; the same ramp in the scene with no mask \(own) L*")
            #expect(worst <= own + 0.01, "\(stock.id): \(worst), the film alone \(own)")
            #expect(worst < 0.2, "\(stock.id): \(worst)")
            #expect(stops < 0 ? falls == 0 : rises == 0, "\(stock.id): \(rises) rises, \(falls) falls")
        }
    }
}

@Suite struct LinearFramePictureTests {
    private static let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("samples")
    private static var samples: [URL] {
        ((try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension.lowercased() == "arw" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }
    private static var hasSamples: Bool { !samples.isEmpty }

    @Test func aFrameWithNoPictureTakesItsOwnSize() throws {
        let gpu = try GPU()
        let plain = LinearFrame(image: PooledTexture(unpooled: try gpu.makeTexture(width: 8, height: 4)), decoderVersion: "t", scale: 1)
        #expect(plain.picture == nil)
        #expect(try plain.maskPicture == (try MaskSpace(width: 8, height: 4)))
        let told = LinearFrame(image: PooledTexture(unpooled: try gpu.makeTexture(width: 8, height: 4)), decoderVersion: "t", scale: 1, picture: try MaskSpace(width: 800, height: 533))
        #expect(try told.maskPicture == (try MaskSpace(width: 800, height: 533)))
    }

    @Test(.enabled(if: Self.hasSamples))
    func everyDecodeKnowsTheFullSizePicture() throws {
        let gpu = try GPU()
        let apple = AppleRawDecoder(gpu: gpu), inHouse = try InHouseDecoder(gpu: gpu)
        var checked = 0
        for url in Self.samples {
            // RAW 9 too where the file offers it: below scale 1 its filter reports another sensor size, out of proportion (T8).
            for version in [AppleDecoderVersion.classic, .learned] {
                var full = DecodeOptions()
                full.scale = 1
                full.appleDecoder = version
                guard let frame = try? apple.decode(url, options: full) else {
                    #expect(version == .learned, "\(url.lastPathComponent)")
                    continue
                }
                let truth = try MaskSpace(width: frame.width, height: frame.height)
                #expect(frame.picture == truth, "\(url.lastPathComponent) \(version)")
                for (scale, longSide, fills) in [(Float(0.25), nil as Int?, false), (1, 960, false), (1, 2190, true), (1, 3800, true)] {
                    var options = DecodeOptions()
                    options.scale = scale
                    options.maxLongSide = longSide
                    options.fillsMaxLongSide = fills
                    options.appleDecoder = version
                    let scaled = try apple.decode(url, options: options)
                    #expect(scaled.picture == truth, "\(url.lastPathComponent) \(version) \(scale) \(longSide ?? 0): \(String(describing: scaled.picture)) against \(truth)")
                    checked += 1
                }
                if let area = try? apple.decode(url, options: full, areaResizedTo: (960, 640), using: AreaResize(gpu: gpu), stopped: { false }) {
                    #expect(area.picture == truth, "\(url.lastPathComponent) \(version) area-resized")
                }
            }
            if (try? InHouseDecoder.check(url)) != nil {
                var full = DecodeOptions()
                full.scale = 1
                let own = try inHouse.decode(url, options: full)
                let ownTruth = try MaskSpace(width: own.width, height: own.height)
                #expect(own.picture == ownTruth, "\(url.lastPathComponent) in-house")
                var options = DecodeOptions()
                options.maxLongSide = 960
                #expect(try inHouse.decode(url, options: options).picture == ownTruth, "\(url.lastPathComponent) in-house scaled")
            }
        }
        #expect(checked >= 4 * 8)
    }
}

@Suite(.serialized) struct LocalMaskCostTests {
    private static let sample = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("samples/ILCE-7M4_DSC06674_FullFrame-LossLess-Compressed-Large.ARW")
    private static var enabled: Bool { ProcessInfo.processInfo.environment["ARGENT_MASK_COST"] != nil && FileManager.default.fileExists(atPath: sample.path) }

    private func masks(_ count: Int, typical: Bool) throws -> [Mask] {
        let tone: [(Float, Float, Float, Float, Float)] = [(30, -60, 40, -20, 10), (-20, -100, 30, 10, -10), (50, -30, 60, -40, 20), (10, -80, 20, 30, -30)]
        let exposures: [Float] = [-1, -0.5, 0.7, -1.5]
        return try (0..<count).map { k in
            let t = tone[k % 4], f: Float = count > 4 ? 4 / Float(count) : 1
            let fx = Float((Double(k) * 0.381966).truncatingRemainder(dividingBy: 1)), fy = Float((Double(k) * 0.618034).truncatingRemainder(dividingBy: 1))
            let shape = typical ? MaskRender.radial(0.2 + 0.6 * fx, (0.25 + 0.5 * fy) * 2 / 3, 0.22, 0.2, feather: 35) : MaskRender.everywhere
            return MaskRender.mask(shape, try ManualAdjustments(exposureEV: exposures[k % 4] * f, contrast: t.0 * f, highlights: t.1 * f, shadows: t.2 * f, whites: t.3 * f, blacks: t.4 * f))
        }
    }

    private func time(_ gpu: GPU, warm: Int = 12, runs: Int = 40, _ encode: (MTLCommandBuffer) throws -> Void) throws -> Double {
        var best = Double.infinity
        for i in 0..<(warm + runs) {
            let commandBuffer = try #require(gpu.queue.makeCommandBuffer())
            try encode(commandBuffer)
            commandBuffer.commit()
            commandBuffer.waitUntilCompleted()
            if i >= warm { best = min(best, commandBuffer.gpuEndTime - commandBuffer.gpuStartTime) }
        }
        return best * 1000
    }

    @Test(.enabled(if: Self.enabled)) func costAgainstL1c() throws {
        let gpu = try GPU()
        var options = DecodeOptions()
        options.appleDecoder = .learned
        let full = try AppleRawDecoder(gpu: gpu).decode(Self.sample, options: options)
        let resize = try AreaResize(gpu: gpu)
        let small = try gpu.makeTexture(width: 4912, height: 3275)
        let commandBuffer = try #require(gpu.queue.makeCommandBuffer())
        try resize.encode(full.texture, to: small, into: commandBuffer)
        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()
        let preview = LinearFrame(image: PooledTexture(unpooled: small), decoderVersion: full.decoderVersion, scale: 4912.0 / 7008, picture: full.picture)
        let stock = try Stock.load(from: try #require(LightCompilerBaselineTests.bakedStocks.first { $0.lastPathComponent == "kodak-portra-400" }))
        let renderer = try FilmRenderer(gpu: gpu, stock: stock), pass = try LUTPass(gpu: gpu), lut = try stock.negative.makeTexture(device: gpu.device)
        let halation = try #require(stock.halation), field = try HalationField(gpu: gpu)
        let source = try gpu.device.makeComputePipelineState(function: try #require(try gpu.shaderLibrary().makeFunction(name: "halation_source")))
        let tone = LightCompilerBaselineTests.toneStep
        var average = [0.0, 0.0, 0.0]
        average.withUnsafeMutableBufferPointer { _ = getloadavg($0.baseAddress!, 3) }
        let label = "load average \(average[0])"
        print("[cost] \(label); L1c, 33 MP, typical: +1.0 + 0.75, +1.5 + 1.2, +1.75 + 3.85; 4912: +0.5 + 0.4, +0.7 + 0.7, +0.8 + 2.0")
        for (name, frame) in [("33 MP", full), ("4912", preview)] {
            let output = try gpu.makeTexture(width: frame.width, height: frame.height)
            let fieldSize = (width: 1024, height: Int((Float(frame.height) * 1024 / Float(frame.width)).rounded()))
            let target = try gpu.makeTexture(width: fieldSize.width, height: fieldSize.height)
            func scene(_ masks: [Mask]) throws -> (ManualSceneInputs, PooledTexture?, DevelopSettings) {
                let settings = DevelopSettings(halation: true, manual: try MaskRender.manual(masks: masks), tone: tone)
                let (scene, base) = try renderer.sceneInputs(frame, settings: settings, exposureStops: 0, printOffset: .zero)
                return (scene, base, settings)
            }
            func negative(_ s: ManualSceneInputs, halo: MTLTexture, table: [SIMD4<Float>]) throws -> Double {
                try time(gpu) { cb in
                    var params = stock.negative.params
                    params.exposureStops = 0
                    try pass.encode(input: frame.texture, output: output, lut: lut, params: params, halation: halo, scene: s, toneTable: table, into: cb)
                }
            }
            func halationSource(_ s: ManualSceneInputs) throws -> Double {
                let state = s.masks?.pipelines.halationSource ?? source
                return try time(gpu) { cb in
                    var refinements = s.parameters
                    var p = HalationField.SourceParams(threshold: 1, knee: 0.3, gain: 1, storageScale: exp2(-HalationField.storageStops(exposureStops: 0, scene: s)))
                    let encoder = try #require(cb.makeComputeCommandEncoder())
                    encoder.setComputePipelineState(state)
                    encoder.setTexture(frame.texture, index: 0)
                    encoder.setTexture(target, index: 1)
                    encoder.setTexture(s.base, index: 2)
                    encoder.setBytes(&p, length: MemoryLayout<HalationField.SourceParams>.stride, index: 0)
                    encoder.setBytes(&refinements, length: MemoryLayout<ManualCurveParameters>.stride, index: 1)
                    encoder.setBuffer(s.tables ?? gpu.device.makeBuffer(length: 8), offset: 0, index: 2)
                    s.masks?.bind(to: encoder)
                    encoder.dispatchPixels(state, width: target.width, height: target.height)
                    encoder.endEncoding()
                }
            }
            let (plain, base, plainSettings) = try scene([])
            let halo = try field.field(for: frame, exposureStops: 0, halation: halation, scene: plain)
            let table = try tone.table(stock: stock, settings: plainSettings)
            let burn = Date()
            while Date().timeIntervalSince(burn) < 1.5 { _ = try time(gpu, warm: 0, runs: 1) { cb in
                var params = stock.negative.params
                params.exposureStops = 0
                try pass.encode(input: frame.texture, output: output, lut: lut, params: params, halation: halo.texture, scene: plain, toneTable: table, into: cb)
            } }
            for round in 1...2 {
                let negativeToday = try negative(plain, halo: halo.texture, table: table), sourceToday = try halationSource(plain)
                print("[cost] \(name) round \(round): unmasked Negative \(negativeToday), halation source \(sourceToday)")
                for typical in [true, false] {
                    for (kind, make) in [("tone", { try self.masks($0, typical: typical) }),
                                         ("tone, no Blacks", { count in try self.masks(count, typical: typical).map { mask in
                                             var only = mask
                                             only.adjustments = try mask.adjustments.setting(.blacks, to: 0)
                                             return only
                                         } }),
                                         ("Exposure", { count in try self.masks(count, typical: typical).map { mask in
                                             var only = mask
                                             only.adjustments = try ManualAdjustments(exposureEV: mask.adjustments.exposureEV)
                                             return only
                                         } })] as [(String, (Int) throws -> [Mask])] {
                        for count in [1, 4, 16] {
                            let (s, heldBase, _) = try scene(try make(count))
                            let a = try negative(s, halo: halo.texture, table: table), b = try halationSource(s)
                            print(String(format: "[cost] %@ round %d %@ %@ N=%d: +%.2f + %.2f", name, round, typical ? "typical" : "worst", kind, count, a - negativeToday, b - sourceToday))
                            withExtendedLifetime(heldBase) {}
                        }
                    }
                }
            }
            withExtendedLifetime(base) {}
        }
        // The first masked frame's compile, the second library, salted so Metal's cache cannot serve it; and all of today's kernels too, which it leaves out.
        func compile(_ source: String) throws -> Double {
            let start = Date()
            _ = try gpu.device.makeLibrary(source: "constant float argentSalt\(UInt32.random(in: 0...UInt32.max)) = 1.0f;\n" + source, options: nil)
            return Date().timeIntervalSince(start) * 1000
        }
        let masked = try ShaderSource.localMaskLibrary()
        let today = [ShaderSource.toneBase, ShaderSource.lut3D, ShaderSource.printTone].joined(separator: "\n")
        for _ in 0..<3 {
            print(String(format: "[cost] compile, salted: second library %.0f ms; today's library %.0f ms", try compile(masked), try compile(today)))
        }
        let scene = LocalScene(referenceStops: 0, stock: stock, settings: DevelopSettings())
        print("[cost] tables \(scene.byteCount) bytes")
    }
}

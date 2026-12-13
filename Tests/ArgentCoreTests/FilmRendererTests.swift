import Foundation
import Metal
import simd
import Testing
@testable import ArgentCore

/// The render graph on the GPU against a CPU walk through the same two LUTs.
@Suite struct FilmRendererGPUTests {
    private static let side = 8

    /// Values a half-float texture holds exactly, spread across the log range and including
    /// zero and over-white, with the channels deliberately unequal.
    private static func testPixels() -> [SIMD3<Float>] {
        let ramp: [Float] = [-0.125, 0, 0.0005, 0.003, 0.01, 0.05, 0.1, 0.18, 0.3, 0.5, 0.75, 1, 1.5, 2, 3, 6]
        return (0..<(side * side)).map { (i: Int) -> SIMD3<Float> in
            let r = ramp[i % ramp.count]
            let g = ramp[(i * 7 + 3) % ramp.count]
            let b = ramp[(i * 11 + 5) % ramp.count]
            return SIMD3<Float>(r, g, b)
        }
    }

    /// What a half-float texture holds after it stores `value`.
    private static func halfRounded(_ value: SIMD3<Float>) -> SIMD3<Float> {
        SIMD3<Float>(Float(Float16(value.x)), Float(Float16(value.y)), Float(Float16(value.z)))
    }

    private static func mean(_ pixels: [SIMD3<Float>]) -> Float {
        var sum: Float = 0
        for pixel in pixels { sum += pixel.x + pixel.y + pixel.z }
        return sum / Float(pixels.count * 3)
    }

    private func makeFrame(_ gpu: GPU, pixels: [SIMD3<Float>]) throws -> LinearFrame {
        let side = Self.side
        let texture = try gpu.makeTexture(width: side, height: side)
        var halves = [Float16](repeating: 1, count: side * side * 4)
        for (i, pixel) in pixels.enumerated() {
            halves[i * 4] = Float16(pixel.x)
            halves[i * 4 + 1] = Float16(pixel.y)
            halves[i * 4 + 2] = Float16(pixel.z)
        }
        halves.withUnsafeBytes { buffer in
            texture.replace(region: MTLRegionMake2D(0, 0, side, side), mipmapLevel: 0,
                            withBytes: buffer.baseAddress!, bytesPerRow: side * 8)
        }
        return LinearFrame(image: PooledTexture(unpooled: texture), decoderVersion: "test", scale: 1)
    }

    private func readBack(_ texture: MTLTexture) -> [SIMD3<Float>] {
        let side = Self.side
        var halves = [Float16](repeating: 0, count: side * side * 4)
        halves.withUnsafeMutableBytes { buffer in
            texture.getBytes(buffer.baseAddress!, bytesPerRow: side * 8,
                             from: MTLRegionMake2D(0, 0, side, side), mipmapLevel: 0)
        }
        var pixels: [SIMD3<Float>] = []
        pixels.reserveCapacity(side * side)
        for i in 0..<(side * side) {
            let base = i * 4
            pixels.append(SIMD3<Float>(Float(halves[base]), Float(halves[base + 1]), Float(halves[base + 2])))
        }
        return pixels
    }

    /// The same chain on the CPU: exposure shift, log encoding, Negative LUT, lab balance, Print LUT.
    private func reference(_ rgb: SIMD3<Float>, stock: Stock, settings: DevelopSettings) -> SIMD3<Float> {
        let encoding = stock.negative.encoding
        let stops = settings.exposureStops(boxSpeed: stock.boxSpeed)
        func encode(_ v: Float) -> Float {
            let s = log2(max(v, 1e-6) / encoding.midGray) + stops
            return min(max((s + encoding.stopsBelowMidGray) / encoding.range, 0), 1)
        }
        let mapped = GamutCompression.compress(rgb)
        let encoded = SIMD3<Float>(encode(mapped.x), encode(mapped.y), encode(mapped.z))
        let densities = stock.negative.sample(encoded: encoded)
        let offset = settings.printOffset(for: stock)
        let shifted = (densities + offset).clamped(lowerBound: .zero, upperBound: SIMD3<Float>(repeating: 1))
        return stock.print.sample(encoded: shifted)
    }

    private func render(_ settings: DevelopSettings, stock: Stock = ToyStock.make(), pixels: [SIMD3<Float>]? = nil) throws -> (gpu: [SIMD3<Float>], cpu: [SIMD3<Float>]) {
        let gpu = try GPU()
        let pixels = pixels ?? Self.testPixels()
        let renderer = try FilmRenderer(gpu: gpu, stock: stock)
        let rendered = try renderer.render(try makeFrame(gpu, pixels: pixels), settings: settings)
        #expect(rendered.gpuSeconds >= 0)
        let expected = pixels.map { reference(Self.halfRounded($0), stock: stock, settings: settings) }
        return (readBack(rendered.image.texture), expected)
    }

    private func expectClose(_ actual: [SIMD3<Float>], _ expected: [SIMD3<Float>], tolerance: Float = 3e-3) {
        for (i, (a, e)) in zip(actual, expected).enumerated() {
            let worst = max(abs(a.x - e.x), abs(a.y - e.y), abs(a.z - e.z))
            #expect(worst < tolerance, "pixel \(i): gpu \(a), cpu \(e)")
        }
    }

    @Test func defaultSettingsMatchTheCPUReference() throws {
        let (actual, expected) = try render(DevelopSettings())
        expectClose(actual, expected)
    }

    @Test func negativeChannelSceneColorsMatchTheCPUReference() throws {
        let pixels = Array(repeating: SIMD3<Float>(0.5, -0.125, 0.125), count: Self.side * Self.side)
        let (actual, expected) = try render(DevelopSettings(), pixels: pixels)
        expectClose(actual, expected)
    }

    @Test func ratedAtLabBalanceAndPrintExposureMatchTheCPUReference() throws {
        let settings = DevelopSettings(ratedAt: 200, labBalance: SIMD3(0.4, -0.3, 0.2), printExposure: 0.5)
        let (actual, expected) = try render(settings)
        expectClose(actual, expected)
    }

    /// The renderer must divide the offset by the stock's `exposurePerUnit`: the same
    /// settings on a stock with ones give a different print.
    @Test func theOffsetUsesTheStocksExposurePerUnit() throws {
        let settings = DevelopSettings(labBalance: SIMD3(0.5, 0, -0.5), printExposure: 0.5)
        let ones = Stock(id: "toy-ones", displayName: "Toy", status: "synthetic", boxSpeed: ToyStock.boxSpeed,
                         densityRange: ToyStock.densityRange, negative: ToyStock.make().negative, print: ToyStock.make().print)
        let (scaled, scaledReference) = try render(settings)
        let (unit, unitReference) = try render(settings, stock: ones)
        expectClose(scaled, scaledReference)
        expectClose(unit, unitReference)
        let largest = zip(scaled, unit).map { max(abs($0.x - $1.x), abs($0.y - $1.y), abs($0.z - $1.z)) }.max() ?? 0
        #expect(largest > 0.01)
    }

    /// With the bake's Jacobian (colour audit 2026-12-08, A2) the GPU shifts the Print LUT's input by the offset it gives, as
    /// the CPU walk does, and that is another print than the diagonal's.
    @Test func theOffsetGoesThroughTheStocksJacobian() throws {
        let toy = ToyStock.make()
        let rows: [SIMD3<Float>] = [SIMD3(-2.46, -0.05, -0.002), SIMD3(-0.43, -2.52, -0.37), SIMD3(-0.07, -0.26, -2.37)]
        let crossTalk = Stock(id: "toy-jacobian", displayName: "Toy", status: "synthetic", boxSpeed: ToyStock.boxSpeed,
                              densityRange: ToyStock.densityRange, exposurePerUnit: ToyStock.exposurePerUnit,
                              exposureJacobian: simd_float3x3(rows: rows), negative: toy.negative, print: toy.print)
        let settings = DevelopSettings(ratedAt: 200, labBalance: SIMD3(0.4, -0.3, 0.2), printExposure: 0.5)
        let (actual, expected) = try render(settings, stock: crossTalk)
        expectClose(actual, expected)
        let (diagonal, _) = try render(settings)
        let largest = zip(actual, diagonal).map { max(abs($0.x - $1.x), abs($0.y - $1.y), abs($0.z - $1.z)) }.max() ?? 0
        #expect(largest > 0.005)
    }

    @Test func positivePrintExposureLightensThePrint() throws {
        let (flat, _) = try render(DevelopSettings())
        let (lighter, _) = try render(DevelopSettings(printExposure: 1))
        #expect(Self.mean(lighter) > Self.mean(flat))
    }

    @Test func ratedAtBelowBoxSpeedLightensThePrint() throws {
        let (boxed, _) = try render(DevelopSettings())
        let (overexposed, _) = try render(DevelopSettings(ratedAt: 200))
        #expect(Self.mean(overexposed) > Self.mean(boxed))
    }

    @Test func renderersOnOneGPUShareItsFilmPipelines() throws {
        func pipelines(of renderer: FilmRenderer) -> [MTLComputePipelineState] {
            [
                renderer.negativePass.pipeline, renderer.negativePass.halationPipeline,
                renderer.negativePass.tonedPipeline, renderer.negativePass.tonedHalationPipeline,
                renderer.printPass.pipeline, renderer.printPass.sharpenedPipeline,
                renderer.printPass.tonedPipeline, renderer.printPass.tonedSharpenedPipeline,
                renderer.halationField.source, renderer.halationField.mix,
                renderer.toneBaseField.kernels.guide, renderer.toneBaseField.kernels.box, renderer.toneBaseField.map,
            ]
        }
        func pipelines(of set: FilmPipelines) -> [MTLComputePipelineState] {
            [
                set.negative, set.negativeHalation, set.negativeToned, set.negativeTonedHalation,
                set.print, set.printSharpened, set.printToned, set.printTonedSharpened,
                set.halationSource, set.halationMix,
                set.toneBase.guide, set.toneBase.box, set.toneBaseMap,
            ]
        }

        let gpu = try GPU()
        #expect(!gpu.hasFilmPipelines)
        let first = try FilmRenderer(gpu: gpu, stock: ToyStock.make())
        #expect(gpu.hasFilmPipelines)
        let second = try FilmRenderer(gpu: gpu, stock: ToyStock.make(size: 9))
        let shared = pipelines(of: try gpu.filmPipelines())
        let firstPipelines = pipelines(of: first)
        let secondPipelines = pipelines(of: second)
        for index in shared.indices {
            #expect(firstPipelines[index] === shared[index])
            #expect(secondPipelines[index] === shared[index])
        }

        let other = pipelines(of: try FilmRenderer(gpu: try GPU(), stock: ToyStock.make()))
        for index in shared.indices { #expect(other[index] !== shared[index]) }

        // Each pass populates and reads the GPU's shared set on its own.
        let lutGPU = try GPU()
        #expect(!lutGPU.hasFilmPipelines)
        let lutPass = try LUTPass(gpu: lutGPU)
        #expect(lutGPU.hasFilmPipelines)
        let lutShared = try lutGPU.filmPipelines()
        #expect(lutPass.pipeline === lutShared.negative && lutPass.halationPipeline === lutShared.negativeHalation
                && lutPass.tonedPipeline === lutShared.negativeToned
                && lutPass.tonedHalationPipeline === lutShared.negativeTonedHalation)

        let printGPU = try GPU()
        #expect(!printGPU.hasFilmPipelines)
        let printPass = try PrintPass(gpu: printGPU)
        #expect(printGPU.hasFilmPipelines)
        let printShared = try printGPU.filmPipelines()
        #expect(printPass.pipeline === printShared.print && printPass.sharpenedPipeline === printShared.printSharpened
                && printPass.tonedPipeline === printShared.printToned
                && printPass.tonedSharpenedPipeline === printShared.printTonedSharpened)

        let halationGPU = try GPU()
        #expect(!halationGPU.hasFilmPipelines)
        let halation = try HalationField(gpu: halationGPU)
        #expect(halationGPU.hasFilmPipelines)
        let halationShared = try halationGPU.filmPipelines()
        #expect(halation.source === halationShared.halationSource && halation.mix === halationShared.halationMix)

        let toneBaseGPU = try GPU()
        #expect(!toneBaseGPU.hasFilmPipelines)
        let toneBase = try ToneBaseField(gpu: toneBaseGPU)
        #expect(toneBaseGPU.hasFilmPipelines)
        let toneBaseShared = try toneBaseGPU.filmPipelines()
        #expect(toneBase.kernels.guide === toneBaseShared.toneBase.guide
                && toneBase.kernels.box === toneBaseShared.toneBase.box
                && toneBase.map === toneBaseShared.toneBaseMap)
    }

    @Test func concurrentShaderLibraryAndFilmRendererInitSharePipelines() throws {
        final class State: @unchecked Sendable {
            let gpu: GPU
            let stock: Stock
            let lock = NSLock()
            var libraries: [MTLLibrary] = []
            var renderers: [FilmRenderer] = []
            var errors: [any Error] = []
            init(gpu: GPU, stock: Stock) { self.gpu = gpu; self.stock = stock }
        }
        let state = State(gpu: try GPU(), stock: ToyStock.make(size: 9))
        DispatchQueue.concurrentPerform(iterations: 8) { lane in
            do {
                if lane.isMultiple(of: 2) {
                    let library = try state.gpu.shaderLibrary()
                    state.lock.withLock { state.libraries.append(library) }
                } else {
                    let renderer = try FilmRenderer(gpu: state.gpu, stock: state.stock)
                    state.lock.withLock { state.renderers.append(renderer) }
                }
            } catch {
                state.lock.withLock { state.errors.append(error) }
            }
        }
        #expect(state.errors.isEmpty)
        let library = try state.gpu.shaderLibrary()
        let shared = try state.gpu.filmPipelines()
        #expect(state.libraries.count == 4 && state.libraries.allSatisfy { $0 === library })
        #expect(state.renderers.count == 4 && state.renderers.allSatisfy {
            $0.negativePass.pipeline === shared.negative && $0.printPass.pipeline === shared.print
                && $0.halationField.source === shared.halationSource && $0.toneBaseField.map === shared.toneBaseMap
        })
    }

    @Test func rendersRepeatedFramesWithoutGrowingThePool() throws {
        let gpu = try GPU()
        let renderer = try FilmRenderer(gpu: gpu, stock: ToyStock.make())
        let pixels = Self.testPixels()
        for _ in 0..<5 {
            let rendered = try renderer.render(try makeFrame(gpu, pixels: pixels), settings: DevelopSettings())
            withExtendedLifetime(rendered) {}
        }
        // One density texture and one output texture, reused every frame.
        #expect(gpu.texturePool.allocationCount == 2)
    }

    @Test(arguments: [false, true])
    func toneBaseIsReusedAcrossEditsWithoutChangingPixels(masked: Bool) throws {
        let gpu = try GPU()
        let renderer = try FilmRenderer(gpu: gpu, stock: ToyStock.make())
        let frame = try makeFrame(gpu, pixels: Self.testPixels())
        _ = try renderer.render(frame, settings: DevelopSettings())
        #expect(renderer.toneBaseBuildCount == 0)
        let mask = MaskRender.mask(MaskRender.linear(0, 0, 1, 1), try ManualAdjustments(shadows: 45))
        func settings(_ exposure: Float) throws -> DevelopSettings {
            DevelopSettings(labBalance: SIMD3(exposure / 10, 0, 0), manual: try MaskRender.manual(
                ManualAdjustments(exposureEV: exposure, highlights: -60, shadows: 30), masks: masked ? [mask] : []))
        }
        _ = try renderer.render(frame, settings: settings(0), reuseToneBase: true)
        #expect(renderer.toneBaseBuildCount == 1)
        let cached = try renderer.render(frame, settings: settings(0.7), reuseToneBase: true)
        #expect(renderer.toneBaseBuildCount == 1)
        renderer.clearToneBase()
        let uncached = try renderer.render(frame, settings: settings(0.7))
        #expect(renderer.toneBaseBuildCount == 2)
        #expect(MaskRender.bits(cached.image.texture) == MaskRender.bits(uncached.image.texture))
        _ = try renderer.render(try makeFrame(gpu, pixels: Self.testPixels()), settings: settings(0.7), reuseToneBase: true)
        #expect(renderer.toneBaseBuildCount == 3)
    }

    @Test(arguments: [false, true])
    func developsBuildEveryTimeAndReleaseTheirDecode(inPlace: Bool) throws {
        let gpu = try GPU()
        let renderer = try FilmRenderer(gpu: gpu, stock: ToyStock.make())
        let settings = DevelopSettings(manual: try ManualRenderSettings(
            adjustments: ManualAdjustments(highlights: -60, shadows: 30), referenceStops: 0))
        weak var image: PooledTexture?
        do {
            let frame = try makeFrame(gpu, pixels: Self.testPixels())
            image = frame.image
            for _ in 0..<2 {
                if inPlace {
                    let input = try makeFrame(gpu, pixels: Self.testPixels())
                    image = input.image
                    _ = try renderer.render(input, settings: settings, inPlace: true, reuseToneBase: true)
                } else {
                    _ = try renderer.render(frame, settings: settings)
                }
            }
            #expect(renderer.toneBaseBuildCount == 2)
        }
        #expect(image == nil)
    }

    @Test func inPlaceInvalidatesAPreviouslyCachedDecode() throws {
        let gpu = try GPU()
        let renderer = try FilmRenderer(gpu: gpu, stock: ToyStock.make())
        let settings = DevelopSettings(manual: try ManualRenderSettings(
            adjustments: ManualAdjustments(highlights: -60), referenceStops: 0))
        weak var image: PooledTexture?
        do {
            let frame = try makeFrame(gpu, pixels: Self.testPixels())
            image = frame.image
            _ = try renderer.render(frame, settings: settings, reuseToneBase: true)
            _ = try renderer.render(frame, settings: settings, inPlace: true, reuseToneBase: true)
            #expect(renderer.toneBaseBuildCount == 2)
        }
        #expect(image == nil)
    }
}

/// The baked-stock contract between `argent-bake` and the Swift loader and renderer: the format, the LUT domains, and the
/// mid-gray calibration, which depends on the print medium. A reflection paper prints scene mid-gray at 0.18; a projection
/// print film is timed to its Laboratory Aim Density, `kodak-vision-2383`'s LAD `(0.112, 0.115, 0.120)`, and is never held
/// to 0.18. Synthetic fixtures run every time; a stock baked locally and named by `ARGENT_BAKED_STOCK` (bake/README.md)
/// runs the same checks against the bake itself.
@Suite struct BakedStockContractTests {
    private static let path = ProcessInfo.processInfo.environment["ARGENT_BAKED_STOCK"]

    /// Where scene mid-gray prints, per medium.
    static let reflectionMidGray = SIMD3<Float>(repeating: 0.18)
    static let vision2383LAD = SIMD3<Float>(0.112, 0.115, 0.120)
    static let anchorTolerance: Float = 0.01

    /// A `.cube` holds six decimals of the bake's float64 and the `.lut3d` its float32: rounding to six decimals (0.5e-6)
    /// plus two float32 half-ULPs. Staged Portra 400 measures 5.364418e-7.
    static let cubeTolerance: Float = 5.5e-7
    static let stagedPortra400CubeDifference: Float = 5.364418e-7

    static func midGrayAnchor(for stock: Stock) -> SIMD3<Float>? {
        switch stock.printMedium {
        case .reflection: return reflectionMidGray
        // The only projection print film Argent models.
        case .projection: return stock.modelledPrint?.contains("2383") == true ? vision2383LAD : nil
        case .silver: return nil
        }
    }

    /// Under the stock's native illuminant, neutral gray need not have equal scene RGB.
    static func nativeMidGray(_ stock: Stock) -> SIMD3<Float> {
        let reference = stock.negativeCoordinateSpace == .layerLog ? stock.exposureTransform?.nativeReferenceGray : nil
        return (reference ?? SIMD3(repeating: 1)) * stock.negative.encoding.midGray
    }

    /// The dye amounts mid-gray at box speed leaves on the negative.
    static func midGrayDensities(_ stock: Stock) -> SIMD3<Float> {
        let encoding = stock.negative.encoding
        if stock.negativeCoordinateSpace == .layerLog {
            return stock.sampleNegative(scene: nativeMidGray(stock), settings: DevelopSettings())
        }
        return stock.negative.sample(encoded: SIMD3<Float>(repeating: encoding.encode(encoding.midGray)))
    }

    /// Scene mid-gray at box speed with no lab balance prints at the medium's anchor, and denser negatives print lighter.
    static func checkMidGrayContract(_ stock: Stock, sourceLocation: SourceLocation = #_sourceLocation) {
        guard let anchor = midGrayAnchor(for: stock) else {
            Issue.record("no mid-gray anchor for \(stock.id) on \(stock.printMedium)", sourceLocation: sourceLocation)
            return
        }
        let densities = midGrayDensities(stock)
        #expect(densities.min() > 0 && densities.max() <= 1, sourceLocation: sourceLocation)
        let printed = stock.print.sample(encoded: densities)
        for channel in 0..<3 {
            #expect(abs(printed[channel] - anchor[channel]) < anchorTolerance,
                    "\(stock.id) mid-gray printed as \(printed), anchor \(anchor)", sourceLocation: sourceLocation)
        }
        let black = stock.print.sample(encoded: SIMD3<Float>(repeating: 0))
        let white = stock.print.sample(encoded: SIMD3<Float>(repeating: 1))
        #expect(black.max() < 0.05, sourceLocation: sourceLocation)
        #expect(white.min() > 2 * anchor.max(), sourceLocation: sourceLocation)
    }

    /// The largest difference between a `.cube` and its `.lut3d`, and the largest by which any value exceeds its own bound,
    /// six-decimal rounding plus two half-ULPs of the binary value (one ULP).
    static func cubeDifference(_ cube: LUT3D, _ binary: LUT3D) -> (max: Float, excess: Float) {
        var largest: Float = 0, excess = -Float.infinity
        for (c, b) in zip(cube.values, binary.values) {
            let difference = abs(c - b)
            largest = max(largest, difference)
            excess = max(excess, difference - (0.5e-6 + b.ulp))
        }
        return (largest, excess)
    }

    /// A size-9 stock whose negative is the identity on a log encoding with mid-gray on the middle node, and whose print
    /// sends that node to `anchor`, so the contract is checked exactly, off the GPU and on it.
    static func anchoredStock(id: String, anchor: SIMD3<Float>, modelledPrint: String?) throws -> Stock {
        let size = 9
        let encoding = LogEncoding(stopsBelowMidGray: 8, stopsAboveMidGray: 8, midGray: 0.18)
        var values: [Float] = []
        for b in 0..<size {
            for g in 0..<size {
                for r in 0..<size {
                    let d = SIMD3<Float>(Float(r), Float(g), Float(b)) / Float(size - 1)
                    let out = anchor * SIMD3<Float>(pow(d.x / 0.5, 2.5), pow(d.y / 0.5, 2.5), pow(d.z / 0.5, 2.5))
                    values += [out.x, out.y, out.z]
                }
            }
        }
        return Stock(id: id, displayName: id, modelledFilm: "Synthetic", status: "synthetic", boxSpeed: 400, densityRange: 2,
                     exposurePerUnit: SIMD3(0.9, 0.83, 0.82), negative: LUT3D.identity(size: size, encoding: encoding),
                     print: try LUT3D(size: size, values: values), modelledPrint: modelledPrint)
    }

    /// Renders a 2 by 2 frame of scene mid-gray through `stock`, at default settings unless given others.
    static func renderedMidGray(_ stock: Stock, scene: SIMD3<Float> = SIMD3(repeating: 0.18),
                                settings: DevelopSettings = DevelopSettings()) throws -> SIMD3<Float> {
        let gpu = try GPU()
        let renderer = try FilmRenderer(gpu: gpu, stock: stock)
        let texture = try gpu.makeTexture(width: 2, height: 2)
        var halves = [Float16](repeating: 1, count: 2 * 2 * 4)
        for i in 0..<4 {
            for c in 0..<3 { halves[i * 4 + c] = Float16(scene[c]) }
        }
        halves.withUnsafeBytes { buffer in
            texture.replace(region: MTLRegionMake2D(0, 0, 2, 2), mipmapLevel: 0,
                            withBytes: buffer.baseAddress!, bytesPerRow: 2 * 8)
        }
        let frame = LinearFrame(image: PooledTexture(unpooled: texture), decoderVersion: "test", scale: 1)
        let rendered = try renderer.render(frame, settings: settings)
        try #require(rendered.image.texture.width == 2 && rendered.image.texture.height == 2)
        try #require(rendered.image.texture.pixelFormat == .rgba16Float)
        var out = [Float16](repeating: 0, count: 2 * 2 * 4)
        out.withUnsafeMutableBytes { buffer in
            rendered.image.texture.getBytes(buffer.baseAddress!, bytesPerRow: 2 * 8,
                                            from: MTLRegionMake2D(0, 0, 2, 2), mipmapLevel: 0)
        }
        return SIMD3<Float>(Float(out[0]), Float(out[1]), Float(out[2]))
    }

    @Test func reflectionStockPrintsMidGrayAtEighteenPercent() throws {
        let stock = try Self.anchoredStock(id: "reflection", anchor: Self.reflectionMidGray, modelledPrint: nil)
        #expect(stock.printMedium == .reflection)
        Self.checkMidGrayContract(stock)
        let rendered = try Self.renderedMidGray(stock)
        for channel in 0..<3 { #expect(abs(rendered[channel] - 0.18) < 0.015, "channel \(channel) = \(rendered)") }
    }

    @Test func projectionStockPrintsMidGrayAtItsLaboratoryAimDensityNotEighteenPercent() throws {
        let stock = try Self.anchoredStock(id: "projection", anchor: Self.vision2383LAD,
                                           modelledPrint: "Kodak VISION Color Print Film 2383")
        #expect(stock.printMedium == .projection)
        #expect(Self.midGrayAnchor(for: stock) == Self.vision2383LAD)
        Self.checkMidGrayContract(stock)
        let rendered = try Self.renderedMidGray(stock)
        for channel in 0..<3 {
            #expect(abs(rendered[channel] - Self.vision2383LAD[channel]) < 0.015, "channel \(channel) = \(rendered)")
            // The reflection anchor would fail a correctly timed projection print.
            #expect(abs(rendered[channel] - 0.18) > 0.05)
        }
    }

    @Test func binaryLUTRoundTripsFloat32Exactly() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("argent-contract-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        // Values with no short decimal form, a non-unit v2 domain, and subnormal and negative-zero edge values.
        let size = 7
        var values = (0..<(size * size * size * 3)).map { Float(sin(Double($0) * 0.7314) * 0.49 + 0.5) }
        values[0] = Float.leastNonzeroMagnitude
        values[1] = -0.0
        values[2] = Float(1.0).nextDown
        let domained = try LUT3D.parseBinary(
            Self.binaryV2(size: size, values: values, min: SIMD3(-12, -12, -11.5), max: SIMD3(11, 10.75, 11)))
        #expect(domained.domainMin == SIMD3(-12, -12, -11.5) && domained.domainMax == SIMD3(11, 10.75, 11))
        let stock = Stock(id: "binary", displayName: "Binary", status: "synthetic", boxSpeed: 400, densityRange: 2.5,
                          exposurePerUnit: SIMD3(0.8, 0.8, 0.8), negative: domained, print: try LUT3D(size: size, values: values))
        try stock.write(to: directory)
        let loaded = try Stock.load(from: directory)
        for (lut, original) in [(loaded.negative, domained), (loaded.print, stock.print)] {
            #expect(lut.values.map(\.bitPattern) == original.values.map(\.bitPattern))
            #expect(lut.domainMin == original.domainMin && lut.domainMax == original.domainMax)
            #expect(lut.binaryData() == original.binaryData())
        }
    }

    @Test func cubeMatchesTheBinaryWithinSixDecimalsAndTwoHalfULPs() throws {
        #expect(Self.stagedPortra400CubeDifference <= Self.cubeTolerance)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("argent-contract-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        // As the bake writes them: a float64 table, "%.6f" in the `.cube` and float32 in the `.lut3d`.
        let size = 17
        let doubles = (0..<(size * size * size * 3)).map { index -> Double in
            let x = Double(index) / Double(size * size * size * 3)
            return 0.002 + 0.49 * (0.5 + 0.5 * sin(x * 97.31 + cos(x * 13.7)))
        }
        var cube = "TITLE \"contract\"\nLUT_3D_SIZE \(size)\n"
        for i in stride(from: 0, to: doubles.count, by: 3) {
            cube += String(format: "%.6f %.6f %.6f\n", doubles[i], doubles[i + 1], doubles[i + 2])
        }
        let binary = try LUT3D(size: size, values: doubles.map { Float($0) })
        try cube.write(to: directory.appendingPathComponent("negative.cube"), atomically: true, encoding: .utf8)
        try cube.write(to: directory.appendingPathComponent("print.cube"), atomically: true, encoding: .utf8)
        try binary.binaryData().write(to: directory.appendingPathComponent("negative.lut3d"))
        try binary.binaryData().write(to: directory.appendingPathComponent("print.lut3d"))
        let manifest: [String: Any] = [
            "schema": 2, "id": "contract", "displayName": "Contract", "status": "synthetic", "boxSpeed": 400,
            "densityRange": 2.5,
            "negative": ["file": "negative.cube", "binary": "negative.lut3d", "size": size,
                         "logEncoding": ["stopsBelowMidGray": 8, "stopsAboveMidGray": 5, "midGray": 0.18]],
            "print": ["file": "print.cube", "binary": "print.lut3d", "size": size, "exposurePerUnit": [0.8, 0.8, 0.8]],
        ]
        try JSONSerialization.data(withJSONObject: manifest).write(to: directory.appendingPathComponent(Stock.manifestName))
        let fromBinary = try Stock.load(from: directory)
        #expect(fromBinary.negative.values.map(\.bitPattern) == binary.values.map(\.bitPattern))
        for name in ["negative.lut3d", "print.lut3d"] {
            try FileManager.default.removeItem(at: directory.appendingPathComponent(name))
        }
        let fromCube = try Stock.load(from: directory)
        for (cubeLUT, binaryLUT) in [(fromCube.negative, fromBinary.negative), (fromCube.print, fromBinary.print)] {
            let difference = Self.cubeDifference(cubeLUT, binaryLUT)
            #expect(difference.excess <= 0, "a value exceeds six-decimal rounding plus two half-ULPs by \(difference.excess)")
            #expect(difference.max <= Self.cubeTolerance, "max .cube vs .lut3d difference \(difference.max)")
            #expect(difference.max > 0, "the fixture should exercise the rounding")
        }
    }

    @Test func halfFloatUploadHoldsEachValueAsItsNearestHalf() throws {
        let gpu = try GPU()
        let size = 5
        let values = (0..<(size * size * size * 3)).map { Float($0 % 97) / 96 * 1.37 }
        let lut = try LUT3D(size: size, values: values)
        let texture = try lut.makeTexture(device: gpu.device)
        var halves = [Float16](repeating: 0, count: size * size * size * 4)
        halves.withUnsafeMutableBytes { buffer in
            texture.getBytes(buffer.baseAddress!, bytesPerRow: size * 8, bytesPerImage: size * size * 8,
                             from: MTLRegionMake3D(0, 0, 0, size, size, size), mipmapLevel: 0, slice: 0)
        }
        for node in 0..<(size * size * size) {
            for channel in 0..<3 {
                #expect(halves[node * 4 + channel] == Float16(values[node * 3 + channel]), "node \(node) channel \(channel)")
            }
        }
    }

    /// An `ARGLUT3D` v2 file: header, values, then the six-float domain trailer.
    static func binaryV2(size: Int, values: [Float], min: SIMD3<Float>, max: SIMD3<Float>) -> Data {
        var data = LUT3D.binaryMagic
        withUnsafeBytes(of: UInt32(2).littleEndian) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: UInt32(size).littleEndian) { data.append(contentsOf: $0) }
        for value in values + [min.x, min.y, min.z, max.x, max.y, max.z] {
            withUnsafeBytes(of: value.bitPattern.littleEndian) { data.append(contentsOf: $0) }
        }
        return data
    }

    @Test(.enabled(if: BakedStockContractTests.path != nil))
    func loadsAndPrintsMidGrayAtItsMediumsAnchor() throws {
        let stock = try Stock.load(from: URL(fileURLWithPath: try #require(Self.path)))
        #expect(stock.negative.size >= 9 && stock.print.size >= 9)
        Self.checkMidGrayContract(stock)
    }

    @Test(.enabled(if: BakedStockContractTests.path != nil))
    func bakedCubesMatchTheirBinaries() throws {
        let folder = URL(fileURLWithPath: try #require(Self.path))
        let binary = try Stock.load(from: folder)
        // Schema 3 authenticates the binary assets. Read the bake's text exports
        // independently so the manifest and the normal load path stay intact.
        for (name, binaryLUT) in [("negative", binary.negative), ("print", binary.print)] {
            try #require(FileManager.default.fileExists(atPath: folder.appendingPathComponent(name + ".lut3d").path))
            let text = try String(contentsOf: folder.appendingPathComponent(name + ".cube"), encoding: .utf8)
            let cubeLUT = try LUT3D.parseCube(text, encoding: binaryLUT.encoding)
            try #require(cubeLUT.size == binaryLUT.size && cubeLUT.values.count == binaryLUT.values.count)
            #expect(cubeLUT.domainMin == binaryLUT.domainMin && cubeLUT.domainMax == binaryLUT.domainMax)
            let difference = Self.cubeDifference(cubeLUT, binaryLUT)
            #expect(difference.excess <= 0, "a value exceeds six-decimal rounding plus two half-ULPs by \(difference.excess)")
            #expect(difference.max <= Self.cubeTolerance, "max .cube vs .lut3d difference \(difference.max)")
        }
    }

    @Test(.enabled(if: BakedStockContractTests.path != nil))
    func rendersMidGrayOnTheGPU() throws {
        let stock = try Stock.load(from: URL(fileURLWithPath: try #require(Self.path)))
        let anchor = try #require(Self.midGrayAnchor(for: stock))
        let rendered = try Self.renderedMidGray(stock, scene: Self.nativeMidGray(stock))
        for channel in 0..<3 {
            #expect(abs(rendered[channel] - anchor[channel]) < 0.015, "channel \(channel) = \(rendered), anchor \(anchor)")
        }
    }

    /// The bake writes `print.exposureJacobian` (colour audit 2026-12-08, A2) on every stock it models a film and paper for,
    /// and on each print medium and process: its diagonal is the view's own `-exposurePerUnit * densityRange`, no dye
    /// lightens a layer, and through it a stop of print exposure is one on every paper layer to first order where the
    /// diagonal alone took more than a stop off green. Neutral models no paper and keeps the diagonal.
    @Test(.enabled(if: BakedStockContractTests.path != nil))
    func carriesAnExposureJacobianConsistentWithItsExposurePerUnit() throws {
        let stock = try Stock.load(from: URL(fileURLWithPath: try #require(Self.path)))
        guard stock.modelledFilm != nil else {
            #expect(stock.exposureJacobian == nil && stock.printExposureMap.isDiagonal, "\(stock.id)")
            return
        }
        let views = try [stock] + stock.printVariants.map { try stock.resolved(processID: nil, printMediumID: $0.id) }
            + stock.processVariants.map { try stock.resolved(processID: $0.id, printMediumID: nil) }
        let stop = Float(log10(2.0))
        for view in views {
            let label = "\(stock.id) \(view.resolvedProcessID ?? "-") \(view.resolvedPrintMediumID ?? "-")"
            let jacobian = try #require(view.exposureJacobian, "\(label) has no exposureJacobian")
            let expected = view.exposurePerUnit * view.densityRange
            let diagonal = SIMD3(jacobian[0][0], jacobian[1][1], jacobian[2][2])
            #expect(simd_reduce_max(abs(diagonal + expected) / expected) < 1e-4, "\(label): \(diagonal) against \(-expected)")
            for column in 0..<3 { #expect(simd_reduce_max(jacobian[column]) <= 0, "\(label) dye \(column) lightens a layer") }
            let map = view.printExposureMap
            let uniform = -(jacobian * map.uniformStop) / stop
            #expect(simd_reduce_max(abs(uniform - 1)) < 1e-5, "\(label): a stop moves the layers \(uniform)")
            for k in 0..<3 {
                var balance = SIMD3<Float>.zero
                balance[k] = 1
                let moved = -(jacobian * map.offset(stops: balance)) / stop
                #expect(simd_reduce_max(abs(moved - balance)) < 1e-5, "\(label): a stop on layer \(k) moves \(moved)")
            }
            let skewed = -(jacobian * PrintExposureMap(densityRange: map.densityRange, exposurePerUnit: map.exposurePerUnit).uniformStop) / stop
            #expect(skewed.y > 1.1, "\(label): the diagonal alone took \(skewed) stops off the layers")
        }
    }

    /// The GPU moves the frame `renderedMidGray` renders under ±0.5 and ±1 stop of print exposure, and under Warm and Cool,
    /// as the CPU walk through the same offset does. The moves are compared, so the walk's own small difference cancels.
    @Test(.enabled(if: BakedStockContractTests.path != nil))
    func printExposureAndLabBalanceMoveMidGrayOnTheGPUAsOnTheCPU() throws {
        let stock = try Stock.load(from: URL(fileURLWithPath: try #require(Self.path)))
        // The frame's own 0.18 gray, on a tungsten stock not its native gray.
        let densities = stock.sampleNegative(scene: SIMD3(repeating: Float(Float16(0.18))), settings: DevelopSettings())
        func cpu(_ settings: DevelopSettings) -> SIMD3<Float> {
            stock.print.sample(encoded: (densities + settings.printOffset(for: stock)).clamped(lowerBound: .zero, upperBound: SIMD3(repeating: 1)))
        }
        let gpuBase = try Self.renderedMidGray(stock), cpuBase = cpu(DevelopSettings())
        let cases: [(String, DevelopSettings)] = [
            ("+0.5", DevelopSettings(printExposure: 0.5)), ("-0.5", DevelopSettings(printExposure: -0.5)),
            ("+1", DevelopSettings(printExposure: 1)), ("-1", DevelopSettings(printExposure: -1)),
            ("warm", DevelopSettings(labBalance: SIMD3(0.062, 0, -0.062))), ("cool", DevelopSettings(labBalance: SIMD3(-0.062, 0, 0.062))),
        ]
        for (label, settings) in cases {
            let gpuMove = try Self.renderedMidGray(stock, settings: settings) - gpuBase
            let cpuMove = cpu(settings) - cpuBase
            #expect(simd_reduce_max(abs(gpuMove - cpuMove)) < 0.004, "\(stock.id) \(label): gpu \(gpuMove), cpu \(cpuMove)")
            if label.hasPrefix("+") { #expect(cpuMove.min() > 0, "\(stock.id) \(label) lightens every channel: \(cpuMove)") }
            if label.hasPrefix("-") { #expect(cpuMove.max() < 0, "\(stock.id) \(label) darkens every channel: \(cpuMove)") }
        }
    }
}

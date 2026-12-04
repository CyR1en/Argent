import Metal
import Testing
import simd
@testable import ArgentCore

struct LocalPrintCastTests {
    private typealias RGB = SIMD3<Float>
    private let midtone = RGB(0.34, 0.24, 0.16)
    private let wanted = RGB(0.40, 0.225, 0.135)

    @Test func flatColorsReachTheCommonCastAtDetailLuminance() throws {
        let colors = [midtone, RGB(0.13, 0.28, 0.32), RGB(0.28, 0.17, 0.31), RGB(0.25, 0.25, 0.25)]
        let targets = [wanted, RGB(0.155, 0.31, 0.35), RGB(0.31, 0.17, 0.24), RGB(0.21, 0.25, 0.265)]
        let result = try composite(width: 384, height: 56) { x, _ in (colors[x / 96], targets[x / 96]) }
        var error: Float = 0
        for i in colors.indices {
            let index = 28 * 384 + i * 96 + 48
            let desired = targets[i] * (luma(colors[i]) / luma(targets[i]))
            let output = result.output[index]
            error = max(error, simd_length(output - desired))
            #expect(simd_length(output - desired) < 0.00045)
        }
        let yError = zip(result.detail, result.output).map { abs(luma($0) - luma($1)) }.max()!
        #expect(yError < 0.00014)
        print("Local cast flats: max target RGB error \(error), maximum luminance error \(yError)")
    }

    @Test func shadowAndTextureFadeWithoutBorrowingColorAcrossASharpSeam() throws {
        let width = 1536, height = 96, seam = width / 2
        let result = try composite(width: width, height: height) { x, y in
            if x < seam, y < 48 { return (midtone, wanted) }
            if x < seam {
                let texture: Float = (x + y).isMultiple(of: 2) ? 0.085 : -0.085
                return (midtone + texture, wanted + texture)
            }
            let noise: Float = (x + y).isMultiple(of: 2) ? 0.008 : -0.008
            return (RGB(0.025, 0.022, 0.018) + noise, RGB(0.04, 0.023, 0.012) + noise)
        }
        func movement(_ x: Int, _ y: Int) -> Float {
            let index = y * width + x
            return simd_length(result.output[index] - result.detail[index])
        }
        let flat = movement(seam - 20, 24)
        let boundary = movement(seam - 1, 24)
        let texture = movement(seam - 20, 72)
        let shadow = (seam..<width).map { movement($0, 24) }.max()!
        #expect(flat > 0.045)
        #expect(boundary < flat * 0.05)
        #expect(texture < flat * 0.08)
        #expect(shadow < flat * 0.015)
        let profile = (seam - 12..<seam).map { movement($0, 24) }
        #expect(profile.prefix(7).allSatisfy { abs($0 - flat) < 0.001 })
        #expect(zip(profile, profile.dropFirst()).allSatisfy { $1 <= $0 + 0.0002 })
        let yError = zip(result.detail, result.output).map { abs(luma($0) - luma($1)) }.max()!
        #expect(yError < 0.00018)
        print("Local cast seam: flat \(flat), boundary \(boundary), texture \(texture), shadow max \(shadow), y error \(yError), profile \(profile)")
    }

    @Test func gamutProjectionRetainsHeadroomWithAContinuousKnee() throws {
        let width = 1024, height = 32
        let result = try composite(width: width, height: height) { x, y in
            let t = Float(x) / Float(width - 1)
            if y < 16 {
                let blueSRGB = 0.040 * t - 0.001
                let blue = (blueSRGB + 0.018151 * 0.17 + 0.100579 * 0.12) / 1.118730
                return (RGB(0.17, 0.12, blue), RGB(0.23, 0.13, blue - 0.09))
            }
            let redSRGB = 1.003 - 0.10 * t
            let red = (redSRGB + 0.587641 * 0.46 + 0.072850 * 0.34) / 1.660491
            return (RGB(red, 0.46, 0.34), RGB(red + 0.12, 0.38, 0.29))
        }
        let lower = 7 * width, upper = 24 * width
        var low = Float.infinity, high: Float = 0, variation: Float = 0
        for first in [lower, upper] {
            #expect(result.output[first] == result.detail[first])
            #expect(simd_length(result.output[first + 1023] - result.detail[first + 1023]) > 0.02)
            var previous = RGB.zero
            for index in first..<first + width {
                let before = result.detail[index], after = result.output[index]
                let delta = after - before
                if before != after {
                    let srgb = linearSRGB(after)
                    low = min(low, srgb.min())
                    high = max(high, srgb.max())
                }
                variation = max(variation, simd_length(delta - previous))
                previous = delta
            }
        }
        #expect(low > 0.0005)
        #expect(high < 0.996)
        #expect(variation < 0.0018)
        print("Local cast gamut: min channel \(low), max channel \(high), largest one-pixel strength step \(variation)")
    }

    @Test func previewAndInPlaceRenderUseTheSameStockResponse() throws {
        let gpu = try GPU()
        let renderer = try FilmRenderer(gpu: gpu, stock: ToyStock.make())
        let raw = RGB(0.22, 0.18, 0.15)
        let size = 96 * 64
        func frame() throws -> LinearFrame {
            let image = try gpu.texturePool.acquire(width: 96, height: 64)
            write(Array(repeating: raw, count: size), to: image.texture)
            return LinearFrame(image: image, decoderVersion: "synthetic", scale: 1)
        }
        let cast = LocalPrintCast(paperStops: RGB(0.125, -0.055, 0.02))
        var common = DevelopSettings(labBalance: cast.paperStops)
        let detail = try renderer.render(frame(), settings: DevelopSettings())
        let alternate = try renderer.render(frame(), settings: common)
        common.labBalance = .zero
        common.localPrintCast = cast
        let preview = try renderer.render(frame(), settings: common)
        let exported = try renderer.render(frame(), settings: common, inPlace: true)
        let before = read(detail.image.texture)[size / 2]
        let target = read(alternate.image.texture)[size / 2]
        let desired = target * (luma(before) / luma(target))
        let pixels = read(preview.image.texture)
        #expect(pixels == read(exported.image.texture))
        #expect(simd_length(desired - before) > 0.005)
        #expect(simd_length(pixels[size / 2] - desired) < 0.0006)
    }

    @Test func concurrentCorrectedPreviewsMatchASerialRender() async throws {
        let gpu = try GPU()
        let stock = ToyStock.make()
        let input = try gpu.texturePool.acquire(width: 96, height: 64)
        write(Array(repeating: midtone, count: 96 * 64), to: input.texture)
        // Preview renders share a stock renderer and only read the source frame.
        nonisolated(unsafe) let frame = LinearFrame(image: input, decoderVersion: "synthetic", scale: 1)
        nonisolated(unsafe) let shared = try FilmRenderer(gpu: gpu, stock: stock)
        let serial = try FilmRenderer(gpu: gpu, stock: stock)
        var settings = DevelopSettings()
        settings.localPrintCast = LocalPrintCast(paperStops: RGB(0.125, -0.055, 0.02))
        let corrected = settings
        let expected = read(try serial.render(frame, settings: corrected).image.texture)
        #expect(expected != read(try serial.render(frame, settings: DevelopSettings()).image.texture))

        try await withThrowingTaskGroup(of: [RGB].self) { group in
            for _ in 0..<8 {
                group.addTask {
                    self.read(try shared.render(frame, settings: corrected).image.texture)
                }
            }
            for try await pixels in group {
                #expect(pixels == expected)
            }
        }
    }

    @Test func commonInputMatchesExplicitExposureAndKeepsPreviewSource() throws {
        let gpu = try GPU()
        let renderer = try FilmRenderer(gpu: gpu, stock: ToyStock.make())
        let colors = (0..<(96 * 64)).map { RGB(Float($0 % 96) / 120, Float($0 / 96) / 120, 0.31) }
        func capture() throws -> LinearFrame {
            let image = try gpu.texturePool.acquire(width: 96, height: 64)
            write(colors, to: image.texture)
            return LinearFrame(image: image, decoderVersion: "synthetic", scale: 1)
        }
        let frame = try capture(), source = read(frame.texture)
        var settings = DevelopSettings(labBalance: RGB(0.08, -0.03, 0.015), grain: 1, grainSeed: 42, sharpen: true)
        let exposed = try CommonRecipePass(gpu: gpu).exposed(frame, stops: -0.75)
        let explicit = try renderer.render(exposed, settings: settings)
        settings.sceneInputStops = -0.75
        let preview = try renderer.render(frame, settings: settings, reuseToneBase: true)
        let scratch = try gpu.texturePool.acquire(width: frame.width, height: frame.height)
        let develop = try renderer.render(capture(), settings: settings, inPlace: true, densities: scratch)
        #expect(read(frame.texture) == source)
        #expect(read(explicit.image.texture) == read(preview.image.texture))
        #expect(read(preview.image.texture) == read(develop.image.texture))
    }

    @Test func commonPrintPreservesBlackPointAndTexturedGamutTransition() throws {
        let gpu = try GPU()
        let width = 512, height = 32
        let detail = try gpu.makeTexture(width: width, height: height)
        let common = try gpu.makeTexture(width: width, height: height)
        let values = (0..<width * height).map { index -> Float in
            let level = Float(index % width) / Float(width - 1)
            return 0.001 + 0.058 * level + ((index / width).isMultiple(of: 2) ? 0 : 0.0008)
        }
        write(values.map { $0 * RGB(1, 1, 1.2) }, to: detail)
        // This print has genuine variation in its negative red channel before display conversion.
        write(values.map { $0 * RGB(0.29, 0.91, 0.77) }, to: common)
        let original = read(detail), requested = read(common)
        _ = try CommonPrintGamut(gpu: gpu).apply(detail: detail, to: common)
        let output = read(common)
        #expect(requested[300].x > 0 && linearSRGB(requested[300]).x < 0)
        #expect(output[..<13] == original[..<13])
        #expect(output[180..<width].allSatisfy { linearSRGB($0).x > 0.0003 })
        #expect(Set(output[180..<width].map { Int(linearSRGB($0).x * 846712) }).count > 110)
        let stripe = (16 * width)..<(17 * width)
        let texture = stripe.dropFirst(100)
        #expect(texture.allSatisfy { luma(output[$0 + width]) > luma(output[$0]) })
        let redMatches = texture.count { linearSRGB(output[$0 + width]).x > linearSRGB(output[$0]).x }
        #expect(redMatches > texture.count * 95 / 100)
        #expect(stripe.dropFirst().allSatisfy { luma(output[$0]) > luma(output[$0 - 1]) })
    }

    @Test func protectedCommonPrintUsesSameMappingInPreviewAndDevelop() throws {
        let gpu = try GPU()
        let renderer = try FilmRenderer(gpu: gpu, stock: ToyStock.make())
        let colors = (0..<(96 * 64)).map { RGB(Float($0 % 96) / 120, Float($0 / 96) / 120, 0.31) }
        func capture() throws -> LinearFrame {
            let image = try gpu.texturePool.acquire(width: 96, height: 64)
            write(colors, to: image.texture)
            return LinearFrame(image: image, decoderVersion: "synthetic", scale: 1)
        }
        let frame = try capture(), source = read(frame.texture)
        var settings = DevelopSettings(labBalance: RGB(0.08, -0.03, 0.015), grain: 1, grainSeed: 42, sharpen: true)
        settings.sceneInputStops = -0.75
        settings.commonPrintDetail = CommonPrintDetail(labBalance: .zero, tone: .identity)
        let preview = try renderer.render(frame, settings: settings, reuseToneBase: true)
        let develop = try renderer.render(capture(), settings: settings, inPlace: true)
        #expect(read(frame.texture) == source)
        #expect(read(preview.image.texture) == read(develop.image.texture))
        #expect(RenderGraph.version(for: settings).contains("+common-print-gamut-1"))
    }

    @Test func fieldOnlyMaterialPrintPreservesHighlightsOutsideFieldSupport() throws {
        let gpu = try GPU()
        let renderer = try FilmRenderer(gpu: gpu, stock: ToyStock.make())
        let width = 96, height = 64
        let colors = (0..<(width * height)).map { index -> RGB in
            let x = index % width
            if x < width / 2 {
                let ramp = exp2(Float(x) / Float(width / 2 - 1) * 7 - 2) * 0.18
                return RGB(repeating: ramp)
            }
            return RGB(0.05, 0.04, 0.03)
        }
        func capture() throws -> LinearFrame {
            let image = try gpu.texturePool.acquire(width: width, height: height)
            write(colors, to: image.texture)
            return LinearFrame(image: image, decoderVersion: "synthetic", scale: 1, lens: .identity)
        }
        let ordinarySettings = DevelopSettings(labBalance: RGB(0.05, -0.02, 0.01), printExposure: 2.2)
        let ordinary = read(try renderer.render(capture(), settings: ordinarySettings).image.texture)
        let highlightIndices = (0..<(width * height)).filter { index in
            index % width < width / 2 - 4 && (0.92...0.99).contains(luma(ordinary[index]))
        }
        try #require(!highlightIndices.isEmpty)

        let fieldValues = (0..<(48 * 32)).map { index -> RGB in
            index % 48 >= 28 ? RGB(6, 0, 0) : .zero
        }
        let field = try #require(MaterialPrint(width: 48, height: 32, lensDigest: ResolvedLensCorrection.identity.geometry.digest,
                                               values: fieldValues))
        var settings = ordinarySettings
        settings.commonPrintDetail = CommonPrintDetail(labBalance: ordinarySettings.labBalance, tone: ordinarySettings.tone)
        settings.materialPrint = field
        #expect(!settings.usesCommonPrintGamut)
        #expect(!RenderGraph.version(for: settings).contains("+common-print-gamut-"))
        #expect(RenderGraph.version(for: settings).contains("+material-print-1"))

        let preview = read(try renderer.render(capture(), settings: settings, reuseToneBase: true).image.texture)
        let develop = read(try renderer.render(capture(), settings: settings, inPlace: true).image.texture)
        #expect(preview == develop)
        #expect(highlightIndices.allSatisfy { preview[$0] == ordinary[$0] })
        let rightMidtone = 32 * width + (width - 8)
        #expect(preview[rightMidtone] != ordinary[rightMidtone])
    }

    private func composite(width: Int, height: Int, pixels: (Int, Int) -> (RGB, RGB)) throws -> (detail: [RGB], output: [RGB]) {
        let gpu = try GPU()
        let detail = try gpu.makeTexture(width: width, height: height)
        let common = try gpu.makeTexture(width: width, height: height)
        let output = try gpu.makeTexture(width: width, height: height)
        let input = (0..<width * height).map { pixels($0 % width, $0 / width) }
        write(input.map(\.0), to: detail)
        write(input.map(\.1), to: common)
        let pass = try LocalPrintCastPass(gpu: gpu)
        let commands = try #require(gpu.queue.makeCommandBuffer())
        let guide = try pass.encode(detail: detail, common: common, output: output, into: commands)
        commands.commit()
        withExtendedLifetime(guide) { commands.waitUntilCompleted() }
        if let error = commands.error { throw error }
        return (read(detail), read(output))
    }

    private func write(_ colors: [RGB], to image: MTLTexture) {
        let rgba = colors.map { SIMD4(Float16($0.x), Float16($0.y), Float16($0.z), Float16(1)) }
        rgba.withUnsafeBytes {
            image.replace(region: MTLRegionMake2D(0, 0, image.width, image.height), mipmapLevel: 0,
                          withBytes: $0.baseAddress!, bytesPerRow: image.width * 8)
        }
    }

    private func read(_ image: MTLTexture) -> [RGB] {
        let pixels = ExposureAnalyzer.pixels(of: image)
        return stride(from: 0, to: pixels.count, by: 4).map { RGB(Float(pixels[$0]), Float(pixels[$0 + 1]), Float(pixels[$0 + 2])) }
    }

    private func luma(_ rgb: RGB) -> Float { simd_dot(rgb, Rec2020.luma) }

    private func linearSRGB(_ rgb: RGB) -> RGB {
        RGB(simd_dot(rgb, RGB(1.660491, -0.587641, -0.072850)),
            simd_dot(rgb, RGB(-0.124550, 1.132900, -0.008349)),
            simd_dot(rgb, RGB(-0.018151, -0.100579, 1.118730)))
    }
}

import CoreImage
import Foundation
import Metal
import QuartzCore
import Testing
import simd
@testable import ArgentCore

/// Oklab, output spaces and textures for the output gamut's tests, in double precision from the mapping's own derivation.
enum GamutTestColour {
    static func oklab(_ rgb: SIMD3<Double>) -> SIMD3<Double> {
        let lms = OutputGamut.Parameters.lmsFromRec2020 * rgb
        return OutputGamut.Parameters.m2 * SIMD3(Foundation.cbrt(lms.x), Foundation.cbrt(lms.y), Foundation.cbrt(lms.z))
    }

    static func fromOklab(_ lab: SIMD3<Double>) -> SIMD3<Double> {
        let roots = OutputGamut.Parameters.m2.inverse * lab
        return OutputGamut.Parameters.lmsFromRec2020.inverse * (roots * roots * roots)
    }

    /// Linear Rec. 2020 to the space's linear RGB.
    static func toSpace(_ space: OutputSpace) -> simd_double3x3 {
        OutputGamut.Parameters.xyzFromRGB(space.primaries).inverse * OutputGamut.Parameters.xyzFromRGB(OutputGamut.Parameters.rec2020)
    }

    static func hue(_ lab: SIMD3<Double>) -> Double { atan2(lab.z, lab.y) * 180 / .pi }

    static func hueDifference(_ a: SIMD3<Double>, _ b: SIMD3<Double>) -> Double {
        let d = (hue(a) - hue(b)).truncatingRemainder(dividingBy: 360)
        return abs(d > 180 ? d - 360 : (d < -180 ? d + 360 : d))
    }

    static func double(_ v: SIMD3<Float>) -> SIMD3<Double> { SIMD3<Double>(v) }

    /// The Oklab chroma at which (`lightness`, `hue` in radians) leaves Rec. 2020's cube.
    static func rec2020Chroma(lightness: Double, hue: Double) -> Double {
        var lo = 0.0, hi = 1.0
        for _ in 0..<60 {
            let mid = (lo + hi) / 2
            let rgb = fromOklab(SIMD3(lightness, mid * cos(hue), mid * sin(hue)))
            if rgb.min() >= 0 && rgb.max() <= 1 { lo = mid } else { hi = mid }
        }
        return lo
    }

    /// Colours over the working space and past it: a grid of Rec. 2020's cube, random light from a little below black to past
    /// paper white, every edge of the cube, grays and saturated colours above white.
    static func samples(count: Int = 6000, seed: UInt64 = 7) -> [SIMD3<Float>] {
        var colours: [SIMD3<Float>] = []
        let steps: [Float] = [0, 0.02, 0.1, 0.25, 0.5, 0.75, 0.9, 0.98, 1]
        for r in steps { for g in steps { for b in steps { colours.append(SIMD3(r, g, b)) } } }
        var generator = SplitMix64(state: seed)
        while colours.count < count {
            colours.append(SIMD3(Float.random(in: -0.05...1.4, using: &generator), Float.random(in: -0.05...1.4, using: &generator),
                                 Float.random(in: -0.05...1.4, using: &generator)))
        }
        colours += [SIMD3(1.5, 1.5, 1.5), SIMD3(4, 4, 4), SIMD3(1.4, 1.0, 0.6), SIMD3(2, 0.2, 0.1), SIMD3(0.3, 1.6, 0.2),
                    SIMD3(-0.01, -0.01, -0.01), SIMD3(0, 0, 0), SIMD3(1, 1, 1)]
        return colours
    }

    static func texture(_ gpu: GPU, _ colours: [SIMD3<Float>], format: MTLPixelFormat) throws -> MTLTexture {
        let width = 64, height = (colours.count + width - 1) / width
        let texture = try GPU.makeTexture(device: gpu.device, width: width, height: height, usage: [.shaderRead, .shaderWrite],
                                          pixelFormat: format)
        var floats = [Float](repeating: 1, count: width * height * 4)
        for (i, c) in colours.enumerated() { floats[i * 4] = c.x; floats[i * 4 + 1] = c.y; floats[i * 4 + 2] = c.z }
        if format == .rgba16Float {
            let halves = floats.map { Float16($0) }
            halves.withUnsafeBytes { texture.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0,
                                                     withBytes: $0.baseAddress!, bytesPerRow: width * 8) }
        } else {
            floats.withUnsafeBytes { texture.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0,
                                                     withBytes: $0.baseAddress!, bytesPerRow: width * 16) }
        }
        return texture
    }

    static func pixels(_ texture: MTLTexture, count: Int) -> [SIMD4<Float>] {
        let width = texture.width, height = texture.height
        if texture.pixelFormat == .rgba16Float {
            var halves = [Float16](repeating: 0, count: width * height * 4)
            halves.withUnsafeMutableBytes { texture.getBytes($0.baseAddress!, bytesPerRow: width * 8,
                                                             from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0) }
            return (0..<count).map { SIMD4(Float(halves[$0 * 4]), Float(halves[$0 * 4 + 1]), Float(halves[$0 * 4 + 2]), Float(halves[$0 * 4 + 3])) }
        }
        var floats = [Float](repeating: 0, count: width * height * 4)
        floats.withUnsafeMutableBytes { texture.getBytes($0.baseAddress!, bytesPerRow: width * 16,
                                                         from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0) }
        return (0..<count).map { SIMD4(floats[$0 * 4], floats[$0 * 4 + 1], floats[$0 * 4 + 2], floats[$0 * 4 + 3]) }
    }
}

@Suite struct OutputGamutTests {
    @Test func versionsAndTheRenderGraph() {
        #expect(OutputGamut(version: nil) == .clip)
        #expect(OutputGamut(version: "2026-12-08-1") == .v2026_12_08_1)
        #expect(OutputGamut(version: "2026-12-12-1") == .current)
        #expect(OutputGamut(version: "clip") == nil && OutputGamut(version: "2099-01-01-1") == nil)
        #expect(OutputGamut.current.version == OutputGamut.currentVersion && OutputGamut.clip.version == nil)
        // Settings clip unless given the mapping, as every picture did before it: the app gives each frame its own.
        #expect(DevelopSettings().outputGamut == .clip)
        // The render graph's version does not name the mapping, which a receipt's render records.
        var mapped = DevelopSettings()
        mapped.outputGamut = .current
        #expect(RenderGraph.version(for: mapped) == RenderGraph.version(for: DevelopSettings()))
        #expect(mapped != DevelopSettings())
        #expect(OutputGamut.clip.mapped(SIMD3(2, -1, 0.5), into: .sRGB) == SIMD3(2, -1, 0.5))
    }

    /// The parameters' layout is the Metal struct's: five float3x3, five floats, three ints.
    @Test func theParametersAreLaidOutAsTheKernelReadsThem() {
        #expect(MemoryLayout<OutputGamut.Parameters>.size == 5 * 48 + 5 * 4 + 3 * 4)
        #expect(MemoryLayout<OutputGamut.Parameters>.offset(of: \.threshold) == 240)
        #expect(MemoryLayout<OutputGamut.Parameters>.offset(of: \.marchSteps) == 260)
        #expect(MemoryLayout<OutputGamut.Parameters>.offset(of: \.blueTangent) == 268)
    }

    /// The spaces' matrices are Core Image's conversions to within its profiles' rounding: what the mapping takes for the
    /// boundary is where Core Image clips.
    @Test(arguments: OutputSpace.allCases)
    func theMatricesAreCoreImages(space: OutputSpace) throws {
        let gpu = try GPU()
        let colours: [SIMD3<Float>] = [SIMD3(0.5, 0.4, 0.3), SIMD3(0.35, 0.5, 0.35), SIMD3(0.3, 0.3, 0.55), SIMD3(0.7, 0.5, 0.6),
                                       SIMD3(0.45, 0.47, 0.42), SIMD3(0.6, 0.55, 0.5), SIMD3(0.9, 0.85, 0.8), SIMD3(0.05, 0.06, 0.08)]
        let matrix = GamutTestColour.toSpace(space)
        for colour in colours {
            let texture = try GamutTestColour.texture(gpu, [SIMD3<Float>](repeating: colour, count: 64), format: .rgba32Float)
            let image = try #require(CIImage(mtlTexture: texture, options: [.colorSpace: gpu.workingColorSpace]))
            var out = [Float](repeating: 0, count: texture.width * texture.height * 4)
            gpu.ciContext.render(image, toBitmap: &out, rowBytes: texture.width * 16, bounds: image.extent, format: .RGBAf,
                                 colorSpace: space.colorSpace)
            let linear = SIMD3<Double>((0..<3).map { Self.decode(Double(out[$0]), space) })
            let expected = matrix * GamutTestColour.double(colour)
            #expect(expected.min() > 0.01 && expected.max() < 0.99, "\(colour) is inside \(space)")
            #expect(simd_reduce_max(simd_abs(linear - expected)) < 2e-3, "\(space) \(colour): \(linear) against \(expected)")
        }
    }

    private static func decode(_ v: Double, _ space: OutputSpace) -> Double {
        space == .adobeRGB ? pow(max(v, 0), 563.0 / 256.0) : (v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4))
    }

    /// Every colour of Rec. 2020, and light past it, comes out inside the space; Oklab's hue holds; a colour already well
    /// inside keeps its bits.
    @Test(arguments: OutputSpace.allCases)
    func everyColourLandsInsideWithItsHue(space: OutputSpace) {
        let matrix = GamutTestColour.toSpace(space)
        var changed = 0, inside = 0, worstHue = 0.0
        for colour in GamutTestColour.samples() {
            let mapped = OutputGamut.current.mapped(colour, into: space)
            let input = GamutTestColour.double(colour), output = GamutTestColour.double(mapped)
            let isGray = abs(colour.x - colour.y) < 1e-6 && abs(colour.y - colour.z) < 1e-6
            if isGray {
                // A gray is left for Core Image's clip, which takes one above white to white as it always has.
                #expect(mapped == colour)
                continue
            }
            let light = matrix * output
            #expect(light.min() > -2e-5 && light.max() < 1 + 2e-5, "\(space) \(colour) -> \(mapped): \(light)")
            let lab = GamutTestColour.oklab(input), labOut = GamutTestColour.oklab(output)
            if (lab.y * lab.y + lab.z * lab.z).squareRoot() > 0.02 {
                worstHue = max(worstHue, GamutTestColour.hueDifference(labOut, lab))
            }
            let wasInside = (matrix * input).min() >= 0 && (matrix * input).max() <= 1
            if wasInside { inside += 1 }
            if mapped != colour { changed += 1 }
        }
        print("MEASURE \(space): Oklab hue moved at most \(worstHue) degrees; \(changed) colours changed, \(inside) were inside")
        #expect(worstHue < 0.05)
    }

    /// A colour whose light sits well inside the space keeps its bits: every channel at least 0.08 from either end, where none
    /// of 200,000 a space moved in the research (`08_final.py`; at 0.05, 0.04 percent moved, by at most 0.0009).
    @Test(arguments: OutputSpace.allCases)
    func aColourWellInsideKeepsItsBits(space: OutputSpace) {
        let fromSpace = GamutTestColour.toSpace(space).inverse
        var generator = SplitMix64(state: 11)
        for _ in 0..<20000 {
            let light = SIMD3<Double>(Double.random(in: 0.08...0.92, using: &generator), Double.random(in: 0.08...0.92, using: &generator),
                                      Double.random(in: 0.08...0.92, using: &generator))
            let colour = SIMD3<Float>(fromSpace * light)
            #expect(OutputGamut.current.mapped(colour, into: space) == colour, "\(space) \(light)")
        }
    }

    /// Along a line of rising chroma at one Oklab lightness and hue, out to Rec. 2020's boundary, the mapped chroma never falls,
    /// and the part past the space's boundary keeps a gradation rather than the clip's one colour.
    @Test(arguments: OutputSpace.allCases)
    func aSaturationRampStaysARamp(space: OutputSpace) {
        var falls = 0
        for hueStep in 0..<24 {
            let hue = Double(hueStep) * .pi / 12
            for lightness in [0.3, 0.5, 0.7, 0.85] {
                let top = GamutTestColour.rec2020Chroma(lightness: lightness, hue: hue) * 0.999
                var previous = -1.0
                for i in 0...400 {
                    let c = top * Double(i) / 400
                    let colour = SIMD3<Float>(GamutTestColour.fromOklab(SIMD3(lightness, c * cos(hue), c * sin(hue))))
                    let lab = GamutTestColour.oklab(GamutTestColour.double(OutputGamut.current.mapped(colour, into: space)))
                    let chroma = (lab.y * lab.y + lab.z * lab.z).squareRoot()
                    if chroma < previous - 2e-5 { falls += 1 }
                    previous = chroma
                }
            }
        }
        #expect(falls == 0, "\(space): chroma fell \(falls) times")
    }

    /// Light above paper white maps as every other colour does, with no seam where a highlight crosses white.
    @Test(arguments: OutputSpace.allCases)
    func lightAboveWhiteHasNoSeam(space: OutputSpace) {
        let matrix = GamutTestColour.toSpace(space)
        // An orange from well inside to past white, in steps of a hundredth of a stop.
        var last: SIMD3<Double>?
        var largest = 0.0
        for i in 0...400 {
            let colour = SIMD3<Float>(0.9, 0.55, 0.25) * exp2(Float(i) / 100 - 2)
            let mapped = GamutTestColour.double(OutputGamut.current.mapped(colour, into: space))
            let light = matrix * mapped
            #expect(light.min() > -2e-5 && light.max() < 1 + 2e-5)
            if let last { largest = max(largest, simd_reduce_max(simd_abs(mapped - last))) }
            last = mapped
        }
        print("MEASURE \(space): largest step on the orange ramp through white \(largest)")
        #expect(largest < 0.02)
    }

    /// The GPU's mapping is the CPU's, in half and full floats, in place and into a texture of its own, and leaves a colour it
    /// keeps bit for bit.
    @Test(arguments: [MTLPixelFormat.rgba16Float, .rgba32Float], [false, true])
    func theGPUMapsAsTheCPUDoes(format: MTLPixelFormat, inPlace: Bool) throws {
        let gpu = try GPU()
        let stage = try gpu.outputGamutStage()
        let colours = GamutTestColour.samples(count: 4096)
        for space in OutputSpace.allCases {
            let texture = try GamutTestColour.texture(gpu, colours, format: format)
            let input = GamutTestColour.pixels(texture, count: colours.count)
            let made = try stage.map(texture, into: space, gamut: .current, inPlace: inPlace)
            #expect((made == nil) == inPlace)
            #expect(made.map { $0.texture.pixelFormat == format } ?? true)
            let output = GamutTestColour.pixels(made?.texture ?? texture, count: colours.count)
            var worst: Float = 0
            for i in 0..<colours.count {
                let source = SIMD3(input[i].x, input[i].y, input[i].z)
                let cpu = OutputGamut.current.mapped(source, into: space)
                let gpuValue = SIMD3(output[i].x, output[i].y, output[i].z)
                #expect(output[i].w == input[i].w)
                if cpu == source {
                    #expect(gpuValue == source || simd_reduce_max(simd_abs(gpuValue - source)) < 1e-5,
                            "\(space) \(source) kept on the CPU, \(gpuValue) on the GPU")
                    continue
                }
                let expected = format == .rgba16Float ? SIMD3<Float>(SIMD3<Float16>(cpu)) : cpu
                let difference = simd_reduce_max(simd_abs(gpuValue - expected))
                worst = max(worst, difference)
                #expect(difference <= (format == .rgba16Float ? 1e-3 : 2e-5), "\(space) \(source): CPU \(cpu), GPU \(gpuValue)")
            }
            print("MEASURE \(space) \(format == .rgba16Float ? "half" : "float") \(inPlace ? "in place" : "copy"): largest difference \(worst)")
        }
    }

    /// Under the clip a picture is made as it always was: the same bytes as Core Image's conversion of the texture alone.
    @Test(arguments: OutputSpace.allCases)
    func aPictureUnderTheClipIsTodays(space: OutputSpace) throws {
        let gpu = try GPU()
        let encoder = try ImageEncoder(gpu: gpu)
        let texture = try GamutTestColour.texture(gpu, GamutTestColour.samples(count: 4096), format: .rgba16Float)
        let image = try #require(CIImage(mtlTexture: texture, options: [.colorSpace: gpu.workingColorSpace]))
        let jpeg = try encoder.picture(texture, colorSpace: gpu.workingColorSpace, format: .jpeg(quality: 0.9), space: space, gamut: .clip)
        let tiff = try encoder.picture(texture, colorSpace: gpu.workingColorSpace, format: .tiff16, space: space, gamut: .clip)
        #expect(try Self.bytes(jpeg) == Self.bytes(try encoder.surfacePicture(image, space: space)))
        #expect(try Self.bytes(tiff) == Self.bytes(try encoder.memoryPicture(image, format: .tiff16, space: space)))
        // A picture whose every colour sits well inside the space is the same under the mapping.
        let fromSpace = GamutTestColour.toSpace(space).inverse
        let gentle = (0..<4096).map { i -> SIMD3<Float> in
            let t = Double(i) / 4096
            return SIMD3<Float>(fromSpace * SIMD3(0.1 + 0.8 * t, 0.5 + 0.3 * sin(t * 20), 0.4 + 0.3 * cos(t * 13)))
        }
        let calm = try GamutTestColour.texture(gpu, gentle, format: .rgba16Float)
        #expect(try Self.bytes(try encoder.picture(calm, colorSpace: gpu.workingColorSpace, format: .tiff16, space: space, gamut: .current))
                == Self.bytes(try encoder.picture(calm, colorSpace: gpu.workingColorSpace, format: .tiff16, space: space, gamut: .clip)))
    }

    /// A picture under the mapping is Core Image's conversion of the stage's mapped light, from the texture or a resize of it,
    /// and leaves the caller's texture as it was unless the caller gives it up. (The stage's light is the CPU's to a step of a
    /// half float, `theGPUMapsAsTheCPUDoes`; on the boundary such a step can move a channel near zero by a few codes.)
    @Test(arguments: OutputSpace.allCases)
    func aPictureMapsBeforeCoreImage(space: OutputSpace) throws {
        let gpu = try GPU()
        let encoder = try ImageEncoder(gpu: gpu)
        let colours = GamutTestColour.samples(count: 4096)
        let texture = try GamutTestColour.texture(gpu, colours, format: .rgba16Float)
        let before = GamutTestColour.pixels(texture, count: colours.count)
        let mapped = try #require(try gpu.outputGamutStage().map(texture, into: space, gamut: .current, inPlace: false))
        for format in [OutputFormat.tiff16, .jpeg(quality: 0.9)] {
            let picture = try encoder.picture(texture, colorSpace: gpu.workingColorSpace, format: format, space: space, gamut: .current)
            #expect(GamutTestColour.pixels(texture, count: colours.count) == before, "the caller's texture is left as it was")
            let reference = try encoder.picture(mapped.texture, colorSpace: gpu.workingColorSpace, format: format, space: space, gamut: .clip)
            #expect(try Self.bytes(picture, sixteen: true) == Self.bytes(reference, sixteen: true))
        }
        // A resize maps the resized picture.
        let small = try encoder.picture(texture, colorSpace: gpu.workingColorSpace, format: .tiff16, space: space, longEdge: 32,
                                        gamut: .current)
        let resized = try AreaResize(gpu: gpu).resized(texture, scale: 32 / Double(max(texture.width, texture.height)))
        #expect(small.width <= 32 && small.height == 32)
        let smallMapped = try #require(try gpu.outputGamutStage().map(resized.texture, into: space, gamut: .current, inPlace: false))
        #expect(try Self.bytes(small, sixteen: true)
                == Self.bytes(try encoder.picture(smallMapped.texture, colorSpace: gpu.workingColorSpace, format: .tiff16, space: space), sixteen: true))
        // Given up, the texture holds the mapped light, and the picture is the same.
        let given = try encoder.picture(texture, colorSpace: gpu.workingColorSpace, format: .tiff16, space: space, gamut: .current,
                                        consumingTexture: true)
        #expect(try Self.bytes(given, sixteen: true)
                == Self.bytes(try encoder.picture(mapped.texture, colorSpace: gpu.workingColorSpace, format: .tiff16, space: space), sixteen: true))
        #expect(GamutTestColour.pixels(texture, count: colours.count) == GamutTestColour.pixels(mapped.texture, count: colours.count))
    }

    static func bytes(_ image: CGImage, sixteen: Bool = false) throws -> [UInt16] {
        let width = image.width, height = image.height
        let space = try #require(image.colorSpace)
        if sixteen {
            var data = [UInt16](repeating: 0, count: width * height * 4)
            let context = try #require(CGContext(data: &data, width: width, height: height, bitsPerComponent: 16, bytesPerRow: width * 8,
                                                 space: space,
                                                 bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder16Little.rawValue))
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return data
        }
        var data = [UInt8](repeating: 0, count: width * height * 4)
        let context = try #require(CGContext(data: &data, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                             space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return data.map(UInt16.init)
    }
}

/// What the mapping costs on the GPU, per megapixel. Runs only with ARGENT_MEASURE=1 (it times the GPU's work alone, so a
/// debug build measures it as a release one does):
///
///     ARGENT_MEASURE=1 swift test --filter OutputGamutMeasureTests
///
/// A 24-megapixel picture in half floats, mapped into each space in place (a develop's resized picture, or its render given up)
/// and into a copy (a preview's picture at its own size): one of gentle colours that the mapping leaves (it still finds each
/// hue's cusp), one where every pixel is past the space, and one of the audit's spread of light. A blit of the same picture is
/// the floor a pass over it costs.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["ARGENT_MEASURE"] == "1"))
struct OutputGamutMeasureTests {
    @Test func costPerMegapixel() throws {
        let gpu = try GPU()
        let stage = try gpu.outputGamutStage()
        let width = 6000, height = 4000
        let texture = try gpu.texturePool.acquire(width: width, height: height)
        func field(_ colour: (Int, Int) -> SIMD3<Float>) -> [Float16] {
            var halves = [Float16](repeating: 1, count: width * height * 4)
            for y in 0..<height { for x in 0..<width {
                let c = colour(x, y), i = (y * width + x) * 4
                halves[i] = Float16(c.x); halves[i + 1] = Float16(c.y); halves[i + 2] = Float16(c.z)
            } }
            return halves
        }
        func upload(_ halves: [Float16]) {
            halves.withUnsafeBytes { texture.texture.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0,
                                                             withBytes: $0.baseAddress!, bytesPerRow: width * 8) }
        }
        func median(_ run: () throws -> Void) rethrows -> Double {
            var times: [Double] = []
            for _ in 0..<5 {
                let start = CACurrentMediaTime()
                try run()
                times.append(CACurrentMediaTime() - start)
            }
            return times.sorted()[2]
        }
        func report(_ what: String, _ seconds: Double) {
            print(String(format: "MEASURE %@: %.1f ms for 24 MP, %.2f ms per megapixel", what, seconds * 1000, seconds * 1000 / 24))
        }
        let copy = try gpu.texturePool.acquire(width: width, height: height)
        report("blit of the picture", try median {
            guard let commandBuffer = gpu.queue.makeCommandBuffer(), let blit = commandBuffer.makeBlitCommandEncoder() else {
                throw GPUError.noCommandQueue
            }
            blit.copy(from: texture.texture, to: copy.texture)
            blit.endEncoding()
            commandBuffer.commit()
            commandBuffer.waitUntilCompleted()
        })
        let fields: [(String, (Int, Int) -> SIMD3<Float>)] = [
            ("gentle", { x, y in SIMD3(0.3 + 0.2 * Float(x % 97) / 97, 0.35, 0.3 + 0.2 * Float(y % 89) / 89) }),
            ("saturated", { x, y in SIMD3(0.9, 0.05 + 0.1 * Float(x % 61) / 61, 0.02 + 0.05 * Float(y % 53) / 53) }),
            ("spread", { x, y in SIMD3(Float(x % 251) / 250, Float(y % 241) / 240, Float((x + y) % 239) / 238) }),
        ]
        for (name, colour) in fields {
            let halves = field(colour)
            for space in OutputSpace.allCases {
                for inPlace in [true, false] {
                    var times: [Double] = []
                    for _ in 0..<5 {
                        upload(halves)
                        let start = CACurrentMediaTime()
                        let mapped = try stage.map(texture.texture, into: space, gamut: .current, inPlace: inPlace)
                        times.append(CACurrentMediaTime() - start)
                        withExtendedLifetime(mapped) {}
                    }
                    report("output gamut \(name) into \(space.title) \(inPlace ? "in place" : "into a copy")", times.sorted()[2])
                }
            }
        }
    }
}

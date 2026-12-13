import CoreGraphics
import CoreImage
import Foundation
import Metal
import QuartzCore
import Testing
@testable import ArgentCore

/// A failed blit or probe can leave the destination blank or unchanged.
/// Surface Metal's diagnostic before checking the terminal state.
private func completeOutputCommand(_ commandBuffer: MTLCommandBuffer) throws {
    commandBuffer.commit()
    commandBuffer.waitUntilCompleted()
    if let error = commandBuffer.error { throw error }
    try #require(commandBuffer.status == .completed)
}

@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["ARGENT_BENCH"] == "1"))
struct OutputStagesBenchTests {
    private static let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    private static let sample = root.appendingPathComponent("samples/ILCE-7M4_DSC06674_FullFrame-LossLess-Compressed-Large.ARW")
    private static let portra400 = root.appendingPathComponent("build/stocks/kodak-portra-400")

    private func median(_ warmup: Int = 2, _ runs: Int = 7, _ body: () throws -> Void) throws -> Double {
        for _ in 0..<warmup { try body() }
        var times: [Double] = []
        times.reserveCapacity(runs)
        for _ in 0..<runs {
            let t0 = CACurrentMediaTime()
            try body()
            times.append((CACurrentMediaTime() - t0) * 1000.0)
        }
        times.sort()
        return times[runs / 2]
    }

    private func report(_ name: String, _ ms: Double) {
        print(String(format: "BENCH %-42s : %7.2f ms", (name as NSString).utf8String!, ms))
    }

    @Test func benchmarkAllStages() throws {
        guard FileManager.default.fileExists(atPath: Self.sample.path),
              FileManager.default.fileExists(atPath: Self.portra400.path) else {
            Issue.record("samples or build/stocks missing")
            return
        }
        let gpu = try GPU(maxIdlePoolBytes: 1200 << 20)
        let decoder = AppleRawDecoder(gpu: gpu)
        var decodeOptions = DecodeOptions()
        decodeOptions.lensCorrection = false
        let decoded = try decoder.decode(Self.sample, options: decodeOptions)
        let stock = try Stock.load(from: Self.portra400)
        let renderer = try FilmRenderer(gpu: gpu, stock: stock)
        let rendered = try renderer.render(decoded, settings: DevelopSettings())
        let displayTex = rendered.image.texture
        print("BENCH frame: \(decoded.width)x\(decoded.height), rendered: \(displayTex.width)x\(displayTex.height)")

        // 1. OutputGamut
        let gamutStage = try gpu.outputGamutStage()
        let copyBuf = try gpu.texturePool.acquire(width: displayTex.width, height: displayTex.height)
        func blitCopy() throws {
            let cb = try #require(gpu.queue.makeCommandBuffer())
            let blit = try #require(cb.makeBlitCommandEncoder())
            blit.copy(from: displayTex, to: copyBuf.texture)
            blit.endEncoding()
            try completeOutputCommand(cb)
        }
        report("OutputGamut 33MP sRGB copy", try median {
            let out = try gamutStage.map(displayTex, into: .sRGB, gamut: .current, inPlace: false)
            withExtendedLifetime(out) {}
        })
        report("OutputGamut 33MP sRGB in-place", try median {
            try blitCopy()
            let t0 = CACurrentMediaTime()
            _ = try gamutStage.map(copyBuf.texture, into: .sRGB, gamut: .current, inPlace: true)
            _ = t0
        })
        // Separate pure in-place measurement without blit overhead
        do {
            for _ in 0..<2 {
                try blitCopy()
                _ = try gamutStage.map(copyBuf.texture, into: .sRGB, gamut: .current, inPlace: true)
            }
            var times: [Double] = []
            for _ in 0..<7 {
                try blitCopy()
                let t0 = CACurrentMediaTime()
                _ = try gamutStage.map(copyBuf.texture, into: .sRGB, gamut: .current, inPlace: true)
                times.append((CACurrentMediaTime() - t0) * 1000.0)
            }
            report("OutputGamut 33MP sRGB in-place (pure)", times.sorted()[3])
        }
        report("OutputGamut 33MP P3 copy", try median {
            let out = try gamutStage.map(displayTex, into: .displayP3, gamut: .current, inPlace: false)
            withExtendedLifetime(out) {}
        })

        // 2. AreaResize
        let resize = try AreaResize(gpu: gpu)
        for target in [2190, 960, 480] {
            let scale = Double(target) / Double(max(displayTex.width, displayTex.height))
            report("AreaResize 7008x4672 -> \(target)", try median {
                let out = try resize.resized(displayTex, scale: scale)
                withExtendedLifetime(out) {}
            })
        }

        // 3. ImageEncoder.picture
        let encoder = try ImageEncoder(gpu: gpu)
        report("ImageEncoder.picture 33MP 8-bit", try median(1, 5) {
            let img = try encoder.picture(displayTex, colorSpace: gpu.workingColorSpace, format: .jpeg(quality: 0.92),
                                          space: .sRGB, gamut: .current)
            withExtendedLifetime(img) {}
        })
        report("ImageEncoder.picture 33MP 16-bit", try median(1, 5) {
            let img = try encoder.picture(displayTex, colorSpace: gpu.workingColorSpace, format: .tiff16,
                                          space: .sRGB, gamut: .current)
            withExtendedLifetime(img) {}
        })
        report("ImageEncoder.picture 2048 8-bit", try median(1, 5) {
            let img = try encoder.picture(displayTex, colorSpace: gpu.workingColorSpace, format: .jpeg(quality: 0.92),
                                          space: .sRGB, longEdge: 2048, gamut: .current)
            withExtendedLifetime(img) {}
        })
        report("ImageEncoder.picture 33MP 8-bit clip", try median(1, 5) {
            let img = try encoder.picture(displayTex, colorSpace: gpu.workingColorSpace, format: .jpeg(quality: 0.92),
                                          space: .sRGB, gamut: .clip)
            withExtendedLifetime(img) {}
        })
        report("ImageEncoder.picture 33MP 16-bit clip", try median(1, 5) {
            let img = try encoder.picture(displayTex, colorSpace: gpu.workingColorSpace, format: .tiff16,
                                          space: .sRGB, gamut: .clip)
            withExtendedLifetime(img) {}
        })

        // 4. LensStage
        let lensStage = try LensStage(gpu: gpu)
        let lensCorrection = LensResolver.correction(for: Self.sample, settings: .default)
        let sameMaps = lensCorrection.red == lensCorrection.green && lensCorrection.green == lensCorrection.blue
        print("BENCH lensCorrection maps: \(sameMaps ? 1 : 3), isIdentity: \(lensCorrection.isIdentity)")
        report("LensStage.correct 33MP (real ARW)", try median(1, 5) {
            let out = try lensStage.correct(decoded, with: lensCorrection)
            withExtendedLifetime(out) {}
        })
        let lens3 = try ResolvedLensCorrection(
            red: RadialTable(knots: [1, 1.02]), green: RadialTable(knots: [1, 1.04]),
            blue: RadialTable(knots: [1, 1.06]), gain: RadialTable(knots: [1, 1.3]),
            status: .init(distortion: .file), width: decoded.width, height: decoded.height)
        report("LensStage.correct 33MP (3-ch CA)", try median(1, 5) {
            let out = try lensStage.correct(decoded, with: lens3)
            withExtendedLifetime(out) {}
        })

        // 5. Defringe
        let defringe = try Defringe(gpu: gpu)
        let defringeParams = try #require(DefringeParameters(try LensSettings.Defringe(purpleAmount: 10, greenAmount: 10)))
        let defringeOut = try gpu.texturePool.acquire(width: decoded.width, height: decoded.height)
        report("Defringe 33MP (p=10, g=10)", try median(1, 5) {
            try defringe.repair(decoded.texture, into: defringeOut.texture, with: defringeParams, scale: 1)
        })

        // 6. GeometryStage
        let geometryStage = try GeometryStage(gpu: gpu)
        let rotResolved = try ResolvedGeometry(try GeometrySettings(straighten: 2.5),
                                               sourceWidth: displayTex.width, sourceHeight: displayTex.height)
        report("GeometryStage 33MP rot 2.5 deg", try median(1, 5) {
            let out = try geometryStage.apply(rendered.image, resolved: rotResolved)
            withExtendedLifetime(out) {}
        })
        let rot90Resolved = try ResolvedGeometry(try GeometrySettings(orientation: .init(quarterTurns: 1)),
                                                 sourceWidth: displayTex.width, sourceHeight: displayTex.height)
        report("GeometryStage 33MP rot 90 copy", try median(1, 5) {
            let out = try geometryStage.apply(rendered.image, resolved: rot90Resolved)
            withExtendedLifetime(out) {}
        })

        // 7. MaskRefiner & MaskFeather
        let refiner = gpu.maskRefiner
        let fieldSize = MaskFieldSize(picture: try MaskSpace(width: decoded.width, height: decoded.height))
        report("MaskRefiner guideFrame 33MP->2048", try median(1, 5) {
            let gf = try refiner.guideFrame(for: decoded, size: fieldSize)
            withExtendedLifetime(gf) {}
        })
        let guideFrame = try refiner.guideFrame(for: decoded, size: fieldSize)
        let personSeed = try refiner.upload(MaskRaster(width: 2016, height: 1512,
                                                       plane: (0..<(2016 * 1512)).map { UInt8(($0 % 2016) < 1008 ? 255 : 0) }))
        let skySeed = try refiner.upload(MaskRaster(width: 756, height: 504,
                                                    plane: (0..<(756 * 504)).map { UInt8(($0 / 756) < 252 ? 255 : 0) }))
        report("MaskRefiner build person 2016x1512", try median(1, 5) {
            let built = try refiner.build(seed: personSeed, guideFrame: guideFrame, parameters: .person)
            withExtendedLifetime(built) {}
        })
        report("MaskRefiner build sky 756x504", try median(1, 5) {
            let built = try refiner.build(seed: skySeed, guideFrame: guideFrame, parameters: .sky)
            withExtendedLifetime(built) {}
        })
        let builtPerson = try refiner.build(seed: personSeed, guideFrame: guideFrame, parameters: .person)
        let fieldTex = try refiner.field(coefficients: builtPerson.texture, guideFrame: guideFrame, size: fieldSize)
        report("MaskRefiner feathered 2048 f=100", try median(1, 5) {
            let f = try refiner.feathered(fieldTex, feather: 100, size: fieldSize)
            withExtendedLifetime(f) {}
        })
        report("MaskRefiner feathered 2048 f=50", try median(1, 5) {
            let f = try refiner.feathered(fieldTex, feather: 50, size: fieldSize)
            withExtendedLifetime(f) {}
        })

        // 8. PresenceAnalysisBuilder
        let presenceBuilder = PresenceAnalysisBuilder(device: gpu.device, queue: gpu.queue)
        let presenceConstants = try #require(PresenceConstants.named(Presence.currentVersion))
        report("PresenceAnalysis Clarity 33MP", try median(1, 5) {
            let c = try presenceBuilder.clarity(of: decoded, constants: presenceConstants)
            withExtendedLifetime(c) {}
        })
        report("PresenceAnalysis Texture 33MP", try median(1, 5) {
            let t = try presenceBuilder.texture(of: decoded, constants: presenceConstants)
            withExtendedLifetime(t) {}
        })
        report("PresenceAnalysis Dehaze 33MP", try median(1, 5) {
            let h = try presenceBuilder.haze(of: decoded, constants: presenceConstants)
            withExtendedLifetime(h) {}
        })
        if let build = presenceBuilder.lastBuild {
            print(String(format: "BENCH   Dehaze breakdown: gpu=%.2f ms, airlightWait=%.2f ms, airlightCPU=%.2f ms",
                         build.gpuSeconds * 1000, build.airlightWaitSeconds * 1000, build.airlightSeconds * 1000))
        }
    }
}

/// The output stages and the pictures made with them against main's (c4850806): its resize and gamut mapping frozen in
/// `MainOutputStages`, and Core Image's conversions as main called them (`ImageEncoder.surfacePicture` for a JPEG's or HEIC's
/// surface, `memoryPicture` for a TIFF's, `createCGImage` for a preview's), so neither side of a comparison is the code under
/// test. Byte for byte, on a real frame where the CC0 samples and the baked stocks are present, and on fields of light that
/// reach past every space, in every space, under the clip and the mapping, at full size, 2048 pixels and a contact sheet's size.
@Suite(.serialized) struct OutputStagesParityTests {
    private static let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    private static let sample = root.appendingPathComponent("samples/ILCE-7M4_DSC06674_FullFrame-LossLess-Compressed-Large.ARW")
    private static let portra400 = root.appendingPathComponent("build/stocks/kodak-portra-400")
    static var hasFrame: Bool {
        FileManager.default.fileExists(atPath: sample.path) && FileManager.default.fileExists(atPath: portra400.path)
    }

    /// The sample's decode and its Portra 400 print, the light a develop and a preview convert.
    static func realFrame(_ gpu: GPU) throws -> (decoded: LinearFrame, print: RenderedFrame) {
        var options = DecodeOptions()
        options.lensCorrection = false
        let decoded = try AppleRawDecoder(gpu: gpu).decode(sample, options: options)
        var settings = DevelopSettings()
        settings.grain = 1
        settings.halation = true
        let print = try FilmRenderer(gpu: gpu, stock: try Stock.load(from: portra400)).render(decoded, settings: settings)
        return (decoded, print)
    }

    /// Light in the working space over every hue, chroma and lightness Oklab reaches, past Rec. 2020 and on each space's
    /// boundary, then the gamut tests' samples and random light from below black to past white, `width` by `height`, in half floats.
    static func field(_ gpu: GPU, width: Int, height: Int, seed: UInt64 = 11) throws -> MTLTexture {
        var floats = [Float16](repeating: 1, count: width * height * 4)
        let samples = GamutTestColour.samples(count: 4096, seed: seed)
        var generator = SplitMix64(state: seed)
        for y in 0..<height {
            for x in 0..<width {
                let i = y * width + x
                let colour: SIMD3<Float>
                if i < samples.count {
                    colour = samples[i]
                } else if y % 4 != 3 {
                    // A sweep: hue along x, chroma and lightness down y, the chroma past Rec. 2020's at every lightness.
                    let hue = Double(x) / Double(width) * 2 * .pi + Double(y) * 0.0137
                    let lightness = 0.04 + 1.1 * Double((y / 4) % 37) / 36
                    let chroma = 0.42 * Double(y % 4 + (y / 148) % 8 * 3) / 24
                    colour = SIMD3<Float>(GamutTestColour.fromOklab(SIMD3(lightness, chroma * cos(hue), chroma * sin(hue))))
                } else {
                    colour = SIMD3(Float.random(in: -0.02...1.6, using: &generator), Float.random(in: -0.02...1.6, using: &generator),
                                   Float.random(in: -0.02...1.6, using: &generator))
                }
                floats[i * 4] = Float16(colour.x); floats[i * 4 + 1] = Float16(colour.y); floats[i * 4 + 2] = Float16(colour.z)
            }
        }
        let texture = try GPU.makeTexture(device: gpu.device, width: width, height: height, usage: [.shaderRead, .shaderWrite])
        floats.withUnsafeBytes {
            texture.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0, withBytes: $0.baseAddress!, bytesPerRow: width * 8)
        }
        return texture
    }

    /// A copy of `texture` the caller may give up.
    static func copy(_ gpu: GPU, _ texture: MTLTexture) throws -> MTLTexture {
        let made = try GPU.makeTexture(device: gpu.device, width: texture.width, height: texture.height, usage: [.shaderRead, .shaderWrite],
                                       pixelFormat: texture.pixelFormat)
        let commandBuffer = try #require(gpu.queue.makeCommandBuffer()), blit = try #require(commandBuffer.makeBlitCommandEncoder())
        blit.copy(from: texture, to: made)
        blit.endEncoding()
        try completeOutputCommand(commandBuffer)
        return made
    }

    static func requireSameLayout(_ output: MTLTexture, as input: MTLTexture) throws {
        try #require(output.width == input.width && output.height == input.height)
        try #require(output.pixelFormat == input.pixelFormat)
    }

    /// A texture's texels as stored.
    static func texels(_ texture: MTLTexture) -> Data {
        let bytesPerPixel = texture.pixelFormat == .rgba32Float ? 16 : 8
        var data = Data(count: texture.width * texture.height * bytesPerPixel)
        data.withUnsafeMutableBytes {
            texture.getBytes($0.baseAddress!, bytesPerRow: texture.width * bytesPerPixel,
                             from: MTLRegionMake2D(0, 0, texture.width, texture.height), mipmapLevel: 0)
        }
        return data
    }

    /// How many of two textures' half-float samples differ (alpha too), for a message.
    static func differingTexels(_ a: Data, _ b: Data) -> Int {
        guard a.count == b.count else { return -1 }
        return a.withUnsafeBytes { ra in b.withUnsafeBytes { rb in
            let x = ra.bindMemory(to: UInt16.self), y = rb.bindMemory(to: UInt16.self)
            var count = 0
            for i in 0..<x.count where x[i] != y[i] { count += 1 }
            return count
        } }
    }

    /// Whether two pictures have the same size, layout and bytes in every row (each row's pixels, not its padding), and if not,
    /// how many bytes differ.
    static func compare(_ a: CGImage, _ b: CGImage) throws -> (same: Bool, what: String) {
        guard a.width == b.width, a.height == b.height, a.bitsPerPixel == b.bitsPerPixel, a.bitsPerComponent == b.bitsPerComponent,
              a.bitmapInfo == b.bitmapInfo else {
            let what = "layouts \(a.width)x\(a.height) \(a.bitsPerPixel) bits \(a.bitmapInfo.rawValue) against "
                + "\(b.width)x\(b.height) \(b.bitsPerPixel) bits \(b.bitmapInfo.rawValue)"
            return (false, what)
        }
        let da = try #require(a.dataProvider?.data) as Data, db = try #require(b.dataProvider?.data) as Data
        let rowBytes = a.width * a.bitsPerPixel / 8
        return da.withUnsafeBytes { ra in db.withUnsafeBytes { rb in
            var differing = 0
            for y in 0..<a.height {
                let pa = ra.baseAddress! + y * a.bytesPerRow, pb = rb.baseAddress! + y * b.bytesPerRow
                if memcmp(pa, pb, rowBytes) == 0 { continue }
                let x = pa.assumingMemoryBound(to: UInt8.self), z = pb.assumingMemoryBound(to: UInt8.self)
                for i in 0..<rowBytes where x[i] != z[i] { differing += 1 }
            }
            return (differing == 0, "\(differing) bytes differ")
        } }
    }

    /// Each pixel's red, green and blue samples in `image`'s own layout (8 or 16 bits, any row stride), the fourth skipped, as bytes.
    static func rgbSamples(_ image: CGImage) throws -> Data {
        let data = try #require(image.dataProvider?.data) as Data
        let bytesPerSample = image.bitsPerComponent / 8, bytesPerPixel = image.bitsPerPixel / 8
        let little = image.bitmapInfo.contains(.byteOrder16Little) || image.bitmapInfo.contains(.byteOrder32Little)
        let first = image.alphaInfo == .first || image.alphaInfo == .noneSkipFirst || image.alphaInfo == .premultipliedFirst
        var out = Data(count: image.width * image.height * 3 * bytesPerSample)
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            out.withUnsafeMutableBytes { (dst: UnsafeMutableRawBufferPointer) in
                var o = 0
                for y in 0..<image.height {
                    for x in 0..<image.width {
                        let pixel = y * image.bytesPerRow + x * bytesPerPixel
                        for c in 0..<3 {
                            if bytesPerSample == 1 {
                                // 32-bit little-endian pixels are stored reversed.
                                dst[o] = raw[pixel + (little ? (first ? 2 - c : 3 - c) : (first ? c + 1 : c))]
                                o += 1
                            } else {
                                let at = pixel + (first ? c + 1 : c) * 2
                                dst[o] = little ? raw[at] : raw[at + 1]
                                dst[o + 1] = little ? raw[at + 1] : raw[at]
                                o += 2
                            }
                        }
                    }
                }
            }
        }
        return out
    }

    /// Main's pictures of `texture`: resized (main's kernel), mapped into a copy (main's kernel), converted by Core Image as main
    /// converted for a preview, a JPEG's or HEIC's surface, and a TIFF.
    static func references(_ gpu: GPU, _ main: MainOutputStages.Kernels, _ encoder: ImageEncoder, _ texture: MTLTexture,
                           space: OutputSpace, gamut: OutputGamut, longEdge: Int?) throws -> (preview: CGImage, surface: CGImage, sixteen: CGImage) {
        var source = texture
        if let longEdge {
            let scale = Double(longEdge) / Double(max(texture.width, texture.height))
            if scale < 1 { source = try main.resized(texture, scale: scale) }
        }
        let light = try main.mapped(source, into: space, gamut: gamut) ?? source
        let image = try #require(CIImage(mtlTexture: light, options: [.colorSpace: gpu.workingColorSpace]))
        return (try #require(gpu.ciContext.createCGImage(image, from: image.extent, format: .RGBA8, colorSpace: space.colorSpace, deferred: false)),
                try encoder.surfacePicture(image, space: space),
                try encoder.memoryPicture(image, format: .tiff16, space: space))
    }

    /// The stage maps as main's kernel: into a copy and in place, in half and full floats, on fields reaching past every space,
    /// and on the sample's decode and print at full size (a print's light is what every picture maps; the decode's reaches
    /// further). The mapping's bits are a picture's: before this suite, the stage was compared only with itself and a CPU
    /// reference to a tolerance, and a rewrite of it moved 1927 of 131 million samples of the print into sRGB by a step or two.
    @Test func theStageMapsAsMainsKernel() throws {
        let gpu = try GPU()
        let main = try MainOutputStages.Kernels(gpu: gpu)
        let stage = try gpu.outputGamutStage()
        var inputs: [(String, MTLTexture)] = [("field", try Self.field(gpu, width: 1024, height: 592))]
        let colours = GamutTestColour.samples(count: 4096)
        inputs.append(("float field", try GamutTestColour.texture(gpu, colours, format: .rgba32Float)))
        var frame: (decoded: LinearFrame, print: RenderedFrame)?
        if Self.hasFrame {
            frame = try Self.realFrame(gpu)
            inputs += [("print", frame!.print.image.texture), ("decode", frame!.decoded.texture)]
        }
        try withExtendedLifetime(frame) {
            for (name, texture) in inputs {
                let before = Self.texels(texture)
                for space in OutputSpace.allCases {
                    let reference = try #require(try main.mapped(texture, into: space, gamut: .v2026_12_08_1))
                    try Self.requireSameLayout(reference, as: texture)
                    let expected = Self.texels(reference)
                    let copied = try #require(try stage.map(texture, into: space, gamut: .v2026_12_08_1, inPlace: false))
                    try Self.requireSameLayout(copied.texture, as: texture)
                    let got = Self.texels(copied.texture)
                    #expect(got == expected, "\(name) into \(space), a copy: \(Self.differingTexels(got, expected)) samples differ")
                    let given = try Self.copy(gpu, texture)
                    #expect(try stage.map(given, into: space, gamut: .v2026_12_08_1, inPlace: true) == nil)
                    try Self.requireSameLayout(given, as: texture)
                    let inPlace = Self.texels(given)
                    #expect(inPlace == expected, "\(name) into \(space), in place: \(Self.differingTexels(inPlace, expected)) samples differ")
                    #expect(try stage.map(texture, into: space, gamut: .clip, inPlace: false) == nil)
                }
                #expect(Self.texels(texture) == before, "\(name): the caller's texture is left as it was")
            }
        }
    }

    /// The table the stage takes each hue's cusp from (`OutputGamutStage.cuspTable`) holds the cusp main's search finds, on hues
    /// taken as a pixel's are (a and b of a colour, over their length; the table's lookup through atan2), at 32 times the
    /// table's sampling and every chroma from a grey's to past Rec. 2020's. A pixel the table misplaced could be cleared as
    /// left alone where main moves it; the margins make that need a miss of a hundredth, and this finds none of any size.
    @Test func theCuspTableHoldsMainsSearch() throws {
        let gpu = try GPU()
        let stage = try gpu.outputGamutStage()
        let probe = """
        \(ShaderSource.outputGamut)

        kernel void cusp_table_probe(constant OutputGamutParameters& p [[buffer(0)]],
                                     constant OutputGamutCuspBin* table [[buffer(1)]],
                                     constant uint2& sizes [[buffer(2)]],
                                     device atomic_uint* misses [[buffer(3)]],
                                     device atomic_uint* worst [[buffer(4)]],
                                     uint index [[thread_position_in_grid]]) {
            if (index >= sizes.y) { return; }
            float angle = -M_PI_F + 2.0f * M_PI_F * (float(index) + 0.37f) / float(sizes.y);
            float radius = 1e-5f + 0.5f * float((index * 2654435761u) >> 8) / 16777216.0f;
            float3 lab = float3(0.5f, radius * cos(angle), radius * sin(angle));
            float chroma = sqrt(lab.y * lab.y + lab.z * lab.z);
            if (!(chroma > 1e-5f)) { return; }
            // Main's search, its lines (`MainOutputStages.gamutSource`).
            int steps = p.marchSteps, halvings = p.halvings;
            float3 white = p.rootsFromLab[0];
            float hueA = lab.y / chroma, hueB = lab.z / chroma;
            float3 step = p.rootsFromLab[1] * hueA + p.rootsFromLab[2] * hueB;
            float lo = 0.0f, hi = p.saturationReach;
            for (int i = 1; i <= steps; i++) {
                float s = p.saturationReach * float(i) / float(steps);
                float3 v = p.spaceFromLMS * output_gamut_cube(white + s * step);
                if (min3(v.x, v.y, v.z) < 0.0f) { hi = s; break; }
                lo = s;
            }
            for (int i = 0; i < halvings; i++) {
                float mid = (lo + hi) * 0.5f;
                float3 v = p.spaceFromLMS * output_gamut_cube(white + mid * step);
                if (min3(v.x, v.y, v.z) < 0.0f) { hi = mid; } else { lo = mid; }
            }
            float blue = output_gamut_blue_limit(hueA, hueB, p);
            if (blue > 0.0f) { lo = min(lo, 1.0f / blue); }
            float3 top = p.spaceFromLMS * output_gamut_cube(white + lo * step);
            float cuspL = powr(1.0f / max3(top.x, top.y, top.z), 1.0f / 3.0f);
            float2 interval = output_gamut_cusp_interval(lab, table, sizes.x);
            float miss = max(interval.x - cuspL, cuspL - interval.y);
            if (miss > 0.0f) {
                atomic_fetch_add_explicit(misses, 1u, memory_order_relaxed);
                atomic_fetch_max_explicit(worst, as_type<uint>(miss), memory_order_relaxed);
            }
        }
        """
        let library = try gpu.device.makeLibrary(source: probe, options: nil)
        let pipeline = try gpu.device.makeComputePipelineState(function: try #require(library.makeFunction(name: "cusp_table_probe")))
        let hues = OutputGamutStage.cuspBins * OutputGamutStage.cuspSamplesPerBin * 32
        for space in OutputSpace.allCases {
            var parameters = try #require(OutputGamut.current.parameters(for: space))
            let table = try stage.cuspTable(gamut: .current, space: space, parameters: parameters)
            var sizes = SIMD2<UInt32>(UInt32(OutputGamutStage.cuspBins), UInt32(hues))
            let counters = try #require(gpu.device.makeBuffer(bytes: [UInt32](repeating: 0, count: 2), length: 8, options: .storageModeShared))
            let commandBuffer = try #require(gpu.queue.makeCommandBuffer()), encoder = try #require(commandBuffer.makeComputeCommandEncoder())
            encoder.setComputePipelineState(pipeline)
            encoder.setBytes(&parameters, length: MemoryLayout<OutputGamut.Parameters>.stride, index: 0)
            encoder.setBuffer(table, offset: 0, index: 1)
            encoder.setBytes(&sizes, length: 8, index: 2)
            encoder.setBuffer(counters, offset: 0, index: 3)
            encoder.setBuffer(counters, offset: 4, index: 4)
            encoder.dispatchThreads(MTLSize(width: hues, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: 64, height: 1, depth: 1))
            encoder.endEncoding()
            // A probe that failed on the GPU leaves the counters at their zeros, which would read as no miss.
            try completeOutputCommand(commandBuffer)
            let result = counters.contents().bindMemory(to: UInt32.self, capacity: 2)
            #expect(result[0] == 0, "\(space): \(result[0]) of \(hues) hues outside the table's interval, by up to \(Float(bitPattern: result[1]))")
        }
    }

    /// A JPEG's or HEIC's picture, a TIFF's and a preview are main's: the same bytes as Core Image's conversions of main's
    /// resized and mapped light, on the field and the sample's print, in every space, under the clip and the mapping, at full
    /// size, 2048 pixels and a contact sheet's 480, and with the texture given up. Before this suite the fused 8-bit conversion
    /// was compared only on a small field and against the new mapping, and moved 240 to 460 of 98 million samples by a code.
    @Test func thePicturesAreMains() throws {
        let gpu = try GPU()
        let main = try MainOutputStages.Kernels(gpu: gpu)
        let encoder = try ImageEncoder(gpu: gpu)
        let resize = try AreaResize(gpu: gpu)
        var inputs: [(String, MTLTexture)] = [("field", try Self.field(gpu, width: 1024, height: 592, seed: 5))]
        var frame: (decoded: LinearFrame, print: RenderedFrame)?
        if Self.hasFrame {
            frame = try Self.realFrame(gpu)
            inputs.append(("print", frame!.print.image.texture))
        }
        try withExtendedLifetime(frame) {
            for (name, texture) in inputs {
                let before = Self.texels(texture)
                let sizes: [Int?] = [nil, 2048, 480]
                for space in OutputSpace.allCases {
                    for gamut in [OutputGamut.clip, .v2026_12_08_1] {
                        for longEdge in sizes {
                            try autoreleasepool {
                                let what = "\(name) \(space) \(gamut.rawValue) \(longEdge.map(String.init) ?? "full")"
                                let reference = try Self.references(gpu, main, encoder, texture, space: space, gamut: gamut, longEdge: longEdge)
                                let jpeg = try encoder.picture(texture, colorSpace: gpu.workingColorSpace, format: .jpeg(quality: 0.9),
                                                               space: space, longEdge: longEdge, gamut: gamut)
                                let jpegCheck = try Self.compare(jpeg, reference.surface)
                                #expect(jpegCheck.same, "8-bit picture, \(what): \(jpegCheck.what)")
                                let tiff = try encoder.picture(texture, colorSpace: gpu.workingColorSpace, format: .tiff16, space: space,
                                                               longEdge: longEdge, gamut: gamut)
                                let tiffCheck = try Self.compare(tiff, reference.sixteen)
                                #expect(tiffCheck.same, "16-bit picture, \(what): \(tiffCheck.what)")
                                let preview = try gpu.displayImage(texture, space: space, gamut: gamut,
                                                                   maxPixelSize: longEdge ?? max(texture.width, texture.height), resize: resize)
                                let previewCheck = try Self.compare(preview, reference.preview)
                                #expect(previewCheck.same, "preview, \(what): \(previewCheck.what)")
                                #expect(preview.bytesPerRow == reference.preview.bytesPerRow && preview.colorSpace?.name == space.colorSpace.name)
                            }
                        }
                        // Given up: mapped in place, the same pictures, and the texture holds main's mapped light.
                        try autoreleasepool {
                            let reference = try Self.references(gpu, main, encoder, texture, space: space, gamut: gamut, longEdge: nil)
                            let mainLight = try main.mapped(texture, into: space, gamut: gamut).map(Self.texels) ?? before
                            let given = try Self.copy(gpu, texture)
                            let jpeg = try encoder.picture(given, colorSpace: gpu.workingColorSpace, format: .jpeg(quality: 0.9),
                                                           space: space, gamut: gamut, consumingTexture: true)
                            #expect(try Self.compare(jpeg, reference.surface).same, "8-bit picture given up, \(name) \(space) \(gamut)")
                            #expect(Self.texels(given) == mainLight)
                            let owned = try Self.copy(gpu, texture)
                            let preview = try gpu.displayImage(owned, space: space, gamut: gamut, maxPixelSize: max(texture.width, texture.height),
                                                               resize: resize, ownsTexture: true)
                            #expect(try Self.compare(preview, reference.preview).same, "preview given up, \(name) \(space) \(gamut)")
                            #expect(Self.texels(owned) == mainLight)
                        }
                    }
                }
                #expect(Self.texels(texture) == before, "\(name): the caller's texture is left as it was")
            }
        }
    }

    /// Defringe is main's kernels': the pass marks the pixels either band may weigh and runs main's horizontal sums and repair
    /// only near them, and the output must be what main's two passes over every pixel make. On the field of light, which crosses
    /// every hue window's edges, at three scales and two band heights, and on the sample's in-house decode warped by a strong
    /// lateral-colour map, whose fringes are where a repair that shares the vertical sums across 8 rows moved 1 to 2 of 33 million
    /// pixels by one half-float step (its `pow` term rounded otherwise than main's).
    @Test func theDefringeIsMains() throws {
        let gpu = try GPU()
        let main = try MainOutputStages.Kernels(gpu: gpu)
        let pass = try Defringe(gpu: gpu)
        let settings = ["defringe-purple=8", "defringe-green=6", "defringe-purple=8,defringe-green=6", "defringe-purple=12",
                        "defringe-purple=20,defringe-purple-hue=20:80", "defringe-green=15,defringe-green-hue=30:75",
                        "defringe-purple=3,defringe-green=20",
                        "defringe-purple=20,defringe-green=20,defringe-purple-hue=0:100,defringe-green-hue=0:100"]
        func compare(_ source: MTLTexture, _ label: String, scales: [Float], bandRows: [Int]) throws {
            for words in settings {
                let parameters = try #require(DefringeParameters(try LensSettings(arguments: words).defringe))
                for scale in scales {
                    let expected = try GPU.makeTexture(device: gpu.device, width: source.width, height: source.height,
                                                       usage: [.shaderRead, .shaderWrite])
                    try main.defringed(source, into: expected, with: parameters, scale: scale)
                    let want = Self.texels(expected)
                    for rows in bandRows {
                        let got = try GPU.makeTexture(device: gpu.device, width: source.width, height: source.height,
                                                      usage: [.shaderRead, .shaderWrite])
                        pass.bandRows = rows
                        try pass.repair(source, into: got, with: parameters, scale: scale)
                        let have = Self.texels(got)
                        #expect(have == want, "\(label) \(words) at \(scale), bands of \(rows): \(Self.differingTexels(have, want)) samples differ")
                    }
                }
            }
            pass.bandRows = 512
        }
        try compare(try Self.field(gpu, width: 1024, height: 592, seed: 5), "field", scales: [1, 0.6, 0.25], bandRows: [512, 37])
        guard Self.hasFrame else { return }
        var options = DecodeOptions()
        options.lensCorrection = false
        let decoded = try InHouseDecoder(gpu: gpu).decode(Self.sample, options: options)
        let lateral = try ResolvedLensCorrection(
            red: RadialTable(knots: [1, 1.003, 1.006, 1.01]), green: RadialTable(knots: [1, 1, 1.01, 1.02]),
            blue: RadialTable(knots: [1, 0.998, 0.996, 0.99]), gain: .one,
            status: .init(distortion: .file, lateralColour: .file, vignetting: .file), width: decoded.width, height: decoded.height)
        let warped = try LensStage(gpu: gpu).correct(decoded, with: lateral)
        try compare(warped.texture, "the sample's warp", scales: [1], bandRows: [512])
    }

    /// The resize is main's kernel's, at sizes that take each of its paths (one pass, a column a thread, and two passes), from
    /// half and full floats.
    @Test func theResizeIsMainsKernel() throws {
        let gpu = try GPU()
        let main = try MainOutputStages.Kernels(gpu: gpu)
        let resize = try AreaResize(gpu: gpu)
        let half = try Self.field(gpu, width: 1024, height: 592, seed: 3)
        let full = try GamutTestColour.texture(gpu, GamutTestColour.samples(count: 1024 * 160, seed: 9), format: .rgba32Float)
        for texture in [half, full] {
            for longEdge in [1000, 777, 512, 300, 255, 97, 33, 1] {
                let scale = Double(longEdge) / Double(max(texture.width, texture.height))
                let resized = try resize.resized(texture, scale: scale).texture, reference = try main.resized(texture, scale: scale)
                let format = texture.pixelFormat == .rgba32Float ? "float" : "half"
                #expect(resized.width == reference.width && resized.height == reference.height,
                        "\(format) to \(longEdge): \(resized.width) by \(resized.height), main's \(reference.width) by \(reference.height)")
                let got = Self.texels(resized), expected = Self.texels(reference)
                #expect(got == expected, "\(format) to \(longEdge): \(Self.differingTexels(got, expected)) samples differ")
            }
        }
    }
}

/// Every benchmarked stage's output on the 33 MP sample, written to `ARGENT_BENCH_DUMP` (a folder) as raw bytes, one file a stage, so
/// two builds' outputs can be compared byte for byte (texels as stored; pictures as their red, green and blue samples).
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["ARGENT_BENCH_DUMP"] != nil))
struct OutputStagesDumpTests {
    private static let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    static func bytes(_ texture: MTLTexture, gpu: GPU) throws -> Data {
        var readable = texture
        if texture.storageMode == .private {
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: texture.pixelFormat, width: texture.width,
                                                                      height: texture.height, mipmapped: false)
            descriptor.storageMode = .shared
            readable = try #require(gpu.device.makeTexture(descriptor: descriptor))
            let commandBuffer = try #require(gpu.queue.makeCommandBuffer()), blit = try #require(commandBuffer.makeBlitCommandEncoder())
            blit.copy(from: texture, to: readable)
            blit.endEncoding()
            try completeOutputCommand(commandBuffer)
        }
        let bytesPerPixel: Int
        switch texture.pixelFormat {
        case .rgba16Float, .rg32Float: bytesPerPixel = 8
        case .rgba32Float: bytesPerPixel = 16
        case .r32Float, .rg16Float: bytesPerPixel = 4
        case .r16Float: bytesPerPixel = 2
        case .r8Unorm: bytesPerPixel = 1
        default: bytesPerPixel = 8; Issue.record("unexpected format \(texture.pixelFormat.rawValue)")
        }
        var data = Data(count: texture.width * texture.height * bytesPerPixel)
        data.withUnsafeMutableBytes {
            readable.getBytes($0.baseAddress!, bytesPerRow: texture.width * bytesPerPixel,
                              from: MTLRegionMake2D(0, 0, texture.width, texture.height), mipmapLevel: 0)
        }
        return data
    }

    @Test func dumpEveryStage() throws {
        let folder = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["ARGENT_BENCH_DUMP"]))
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let sample = Self.root.appendingPathComponent("samples/ILCE-7M4_DSC06674_FullFrame-LossLess-Compressed-Large.ARW")
        let gpu = try GPU(maxIdlePoolBytes: 1200 << 20)
        var options = DecodeOptions()
        options.lensCorrection = false
        let decoded = try AppleRawDecoder(gpu: gpu).decode(sample, options: options)
        let renderer = try FilmRenderer(gpu: gpu, stock: try Stock.load(from: Self.root.appendingPathComponent("build/stocks/kodak-portra-400")))
        let rendered = try renderer.render(decoded, settings: DevelopSettings())
        let display = rendered.image.texture
        func write(_ name: String, _ data: Data) throws { try data.write(to: folder.appendingPathComponent(name + ".bin")) }
        func write(_ name: String, _ texture: MTLTexture) throws { try write(name, try Self.bytes(texture, gpu: gpu)) }
        func write(_ name: String, picture: CGImage) throws {
            try write(name, try OutputStagesParityTests.rgbSamples(picture))
        }
        try write("decoded", decoded.texture)
        try write("rendered", display)

        let gamut = try gpu.outputGamutStage()
        for space in OutputSpace.allCases {
            let mapped = try #require(try gamut.map(display, into: space, gamut: .current, inPlace: false))
            try write("gamut-\(space)", mapped.texture)
        }
        let resize = try AreaResize(gpu: gpu)
        for target in [2190, 960, 480] {
            try write("resize-\(target)", try resize.resized(display, scale: Double(target) / Double(max(display.width, display.height))).texture)
        }
        let encoder = try ImageEncoder(gpu: gpu)
        for space in OutputSpace.allCases {
            for gamut in [OutputGamut.clip, .current] {
                try write("picture8-\(space)-\(gamut)", picture: try encoder.picture(display, colorSpace: gpu.workingColorSpace,
                                                                                   format: .jpeg(quality: 0.92), space: space, gamut: gamut))
                try write("picture16-\(space)-\(gamut)", picture: try encoder.picture(display, colorSpace: gpu.workingColorSpace,
                                                                                    format: .tiff16, space: space, gamut: gamut))
                try write("picture8-2048-\(space)-\(gamut)", picture: try encoder.picture(display, colorSpace: gpu.workingColorSpace,
                                                                                        format: .jpeg(quality: 0.92), space: space,
                                                                                        longEdge: 2048, gamut: gamut))
                try write("picture16-2048-\(space)-\(gamut)", picture: try encoder.picture(display, colorSpace: gpu.workingColorSpace,
                                                                                         format: .tiff16, space: space, longEdge: 2048,
                                                                                         gamut: gamut))
            }
        }

        let lensStage = try LensStage(gpu: gpu)
        try write("lens-arw", try lensStage.correct(decoded, with: LensResolver.correction(for: sample, settings: .default)).texture)
        let lens3 = try ResolvedLensCorrection(
            red: RadialTable(knots: [1, 1.02]), green: RadialTable(knots: [1, 1.04]), blue: RadialTable(knots: [1, 1.06]),
            gain: RadialTable(knots: [1, 1.3]), status: .init(distortion: .file), width: decoded.width, height: decoded.height)
        try write("lens-3ch", try lensStage.correct(decoded, with: lens3).texture)

        let defringe = try Defringe(gpu: gpu)
        let defringed = try gpu.texturePool.acquire(width: decoded.width, height: decoded.height)
        for (name, purple, green) in [("both", 10, 10), ("purple", 10, 0), ("green", 0, 6)] as [(String, Float, Float)] {
            let parameters = try #require(DefringeParameters(try LensSettings.Defringe(purpleAmount: purple, greenAmount: green)))
            try defringe.repair(decoded.texture, into: defringed.texture, with: parameters, scale: 1)
            try write("defringe-\(name)", defringed.texture)
        }

        let geometry = try GeometryStage(gpu: gpu)
        for (name, settings) in [("rot2.5", try GeometrySettings(straighten: 2.5)), ("rot90", try GeometrySettings(orientation: .init(quarterTurns: 1))),
                                 ("rot270", try GeometrySettings(orientation: .init(quarterTurns: 3)))] {
            let resolved = try ResolvedGeometry(settings, sourceWidth: display.width, sourceHeight: display.height)
            try write("geometry-\(name)", try geometry.apply(rendered.image, resolved: resolved).texture)
        }

        let refiner = gpu.maskRefiner
        let fieldSize = MaskFieldSize(picture: try MaskSpace(width: decoded.width, height: decoded.height))
        let guideFrame = try refiner.guideFrame(for: decoded, size: fieldSize)
        try write("mask-guide", guideFrame)
        let personSeed = try refiner.upload(MaskRaster(width: 2016, height: 1512,
                                                       plane: (0..<(2016 * 1512)).map { UInt8(($0 % 2016) < 1008 ? 255 : 0) }))
        let skySeed = try refiner.upload(MaskRaster(width: 756, height: 504,
                                                    plane: (0..<(756 * 504)).map { UInt8(($0 / 756) < 252 ? 255 : 0) }))
        let person = try refiner.build(seed: personSeed, guideFrame: guideFrame, parameters: .person)
        try write("mask-person", person.texture)
        try write("mask-sky", try refiner.build(seed: skySeed, guideFrame: guideFrame, parameters: .sky).texture)
        let field = try refiner.field(coefficients: person.texture, guideFrame: guideFrame, size: fieldSize)
        try write("mask-field", field)
        for feather in [100, 50, 8] as [Float] {
            try write("mask-feather-\(Int(feather))", try refiner.feathered(field, feather: feather, size: fieldSize))
        }

        let presence = PresenceAnalysisBuilder(device: gpu.device, queue: gpu.queue)
        let constants = try #require(PresenceConstants.named(Presence.currentVersion))
        let clarity = try presence.clarity(of: decoded, constants: constants)
        try write("presence-clarity-positive", clarity.positive)
        try write("presence-clarity-negative", clarity.negative)
        try write("presence-texture", try presence.texture(of: decoded, constants: constants).coefficients)
        let haze = try presence.haze(of: decoded, constants: constants)
        try write("presence-haze", haze.transmission)
        try write("presence-airlight", withUnsafeBytes(of: haze.airlight) { Data($0) })
    }
}

import CoreGraphics
import CoreImage
import Foundation
import Metal
import QuartzCore
import Testing
@testable import ArgentCore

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
            cb.commit()
            cb.waitUntilCompleted()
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

/// The fused output paths (`DisplayConvertStage`, behind `ImageEncoder.picture` and `GPU.displayImage`) against the Core Image
/// paths they replace, run here directly so neither side of a comparison is the new code: the same samples, every space, the clip
/// and the mapping, at full size and resized.
@Suite struct OutputStagesParityTests {
    /// Each pixel's red, green and blue samples in `image`'s own layout (8 or 16 bits, any row stride), the fourth sample skipped.
    static func samples(_ image: CGImage) throws -> [UInt16] {
        let data = try #require(image.dataProvider?.data) as Data
        let bytesPerSample = image.bitsPerComponent / 8, bytesPerPixel = image.bitsPerPixel / 8
        let little = image.bitmapInfo.contains(.byteOrder16Little) || image.bitmapInfo.contains(.byteOrder32Little)
        let first = image.alphaInfo == .first || image.alphaInfo == .noneSkipFirst || image.alphaInfo == .premultipliedFirst
        var out: [UInt16] = []
        out.reserveCapacity(image.width * image.height * 3)
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            for y in 0..<image.height {
                for x in 0..<image.width {
                    let pixel = y * image.bytesPerRow + x * bytesPerPixel
                    var values: [UInt16] = (0..<4).map { c in
                        let at = pixel + c * bytesPerSample
                        if bytesPerSample == 1 { return UInt16(raw[at]) }
                        let lo = UInt16(raw[at]), hi = UInt16(raw[at + 1])
                        return little ? (hi << 8 | lo) : (lo << 8 | hi)
                    }
                    // 32-bit little-endian 8-bit pixels are stored BGRA / ABGR.
                    if bytesPerSample == 1 && little { values.reverse() }
                    let rgb = first ? Array(values[1...3]) : Array(values[0...2])
                    out += rgb
                }
            }
        }
        return out
    }

    /// Light over the working space and past it, `width` by `height`, in half floats: the gamut tests' samples, then a smooth field.
    static func field(_ gpu: GPU, width: Int, height: Int) throws -> MTLTexture {
        let colours = GamutTestColour.samples(count: 4096)
        var floats = [Float16](repeating: 1, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let i = y * width + x
                let c: SIMD3<Float> = i < colours.count ? colours[i]
                    : SIMD3(0.5 + 0.6 * sin(Float(x) * 0.031), 0.4 + 0.5 * cos(Float(y) * 0.027), 0.3 + 0.7 * sin(Float(x + y) * 0.017))
                floats[i * 4] = Float16(c.x); floats[i * 4 + 1] = Float16(c.y); floats[i * 4 + 2] = Float16(c.z)
            }
        }
        let texture = try GPU.makeTexture(device: gpu.device, width: width, height: height, usage: [.shaderRead, .shaderWrite])
        floats.withUnsafeBytes {
            texture.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0, withBytes: $0.baseAddress!, bytesPerRow: width * 8)
        }
        return texture
    }

    /// Core Image's pictures as `ImageEncoder.picture` and `FilmPreviews.displayImage` made them before the fused paths: resized,
    /// mapped into a copy, then converted, as an 8-bit `createCGImage` (the previews'), a BGRA8 surface (a JPEG's or HEIC's) and a
    /// 16-bit `createCGImage` (a TIFF's).
    static func references(_ gpu: GPU, _ encoder: ImageEncoder, _ texture: MTLTexture, space: OutputSpace, gamut: OutputGamut,
                           longEdge: Int?) throws -> (preview: CGImage, surface: CGImage, sixteen: CGImage) {
        var source = texture
        var resized: PooledTexture?
        if let longEdge {
            let scale = Double(longEdge) / Double(max(texture.width, texture.height))
            if scale < 1 {
                resized = try AreaResize(gpu: gpu).resized(texture, scale: scale)
                source = resized!.texture
            }
        }
        let mapped = try gpu.outputGamutStage().map(source, into: space, gamut: gamut, inPlace: false)
        let image = try #require(CIImage(mtlTexture: mapped?.texture ?? source, options: [.colorSpace: gpu.workingColorSpace]))
        return try withExtendedLifetime((resized, mapped)) {
            (try #require(gpu.ciContext.createCGImage(image, from: image.extent, format: .RGBA8, colorSpace: space.colorSpace, deferred: false)),
             try encoder.surfacePicture(image, space: space),
             try #require(gpu.ciContext.createCGImage(image, from: image.extent, format: .RGBA16, colorSpace: space.colorSpace, deferred: false)))
        }
    }

    /// How many samples differ and by how much at most.
    static func difference(_ a: [UInt16], _ b: [UInt16]) -> (count: Int, largest: Int) {
        guard a.count == b.count else { return (max(a.count, b.count), Int.max) }
        var count = 0, largest = 0
        for i in a.indices where a[i] != b[i] {
            count += 1
            largest = max(largest, abs(Int(a[i]) - Int(b[i])))
        }
        return (count, largest)
    }

    @Test(arguments: OutputSpace.allCases)
    func theFusedPicturesAreCoreImages(space: OutputSpace) throws {
        let gpu = try GPU()
        let encoder = try ImageEncoder(gpu: gpu)
        let resize = try AreaResize(gpu: gpu)
        let texture = try Self.field(gpu, width: 333, height: 217)
        let before = GamutTestColour.pixels(texture, count: 333 * 217)
        for gamut in [OutputGamut.clip, .current] {
            for longEdge in [nil, 120] as [Int?] {
                let reference = try Self.references(gpu, encoder, texture, space: space, gamut: gamut, longEdge: longEdge)
                let what = "\(space) \(gamut) longEdge \(longEdge.map(String.init) ?? "none")"

                let jpeg = try encoder.picture(texture, colorSpace: gpu.workingColorSpace, format: .jpeg(quality: 0.9), space: space,
                                               longEdge: longEdge, gamut: gamut)
                #expect(jpeg.width == reference.surface.width && jpeg.height == reference.surface.height, "\(what)")
                let jpegDifference = Self.difference(try Self.samples(jpeg), try Self.samples(reference.surface))
                #expect(jpegDifference.count == 0, "8-bit picture, \(what): \(jpegDifference)")

                let tiff = try encoder.picture(texture, colorSpace: gpu.workingColorSpace, format: .tiff16, space: space,
                                               longEdge: longEdge, gamut: gamut)
                let tiffDifference = Self.difference(try Self.samples(tiff), try Self.samples(reference.sixteen))
                #expect(tiffDifference.count == 0, "16-bit picture, \(what): \(tiffDifference)")

                let preview = try gpu.displayImage(texture, space: space, gamut: gamut, maxPixelSize: longEdge ?? 0, resize: resize)
                #expect(preview.width == reference.preview.width && preview.height == reference.preview.height, "\(what)")
                #expect(preview.colorSpace?.name == space.colorSpace.name)
                let previewDifference = Self.difference(try Self.samples(preview), try Self.samples(reference.preview))
                #expect(previewDifference.count == 0, "preview, \(what): \(previewDifference)")
                let surfaceAgainstPreview = Self.difference(try Self.samples(reference.surface), try Self.samples(reference.preview))
                print("MEASURE \(what): jpeg \(jpegDifference), tiff \(tiffDifference), preview \(previewDifference); "
                      + "Core Image's own surface against its createCGImage \(surfaceAgainstPreview)")
                #expect(GamutTestColour.pixels(texture, count: 333 * 217) == before, "the caller's texture is left as it was, \(what)")
            }
        }
        // Given up, a JPEG's texture holds the mapped light, as the stage maps it in place, and the picture is the same.
        let mapped = try #require(try gpu.outputGamutStage().map(texture, into: space, gamut: .current, inPlace: false))
        let reference = try Self.references(gpu, encoder, texture, space: space, gamut: .current, longEdge: nil)
        let given = try Self.field(gpu, width: 333, height: 217)
        let jpeg = try encoder.picture(given, colorSpace: gpu.workingColorSpace, format: .jpeg(quality: 0.9), space: space, gamut: .current,
                                       consumingTexture: true)
        #expect(Self.difference(try Self.samples(jpeg), try Self.samples(reference.surface)).count == 0)
        #expect(GamutTestColour.pixels(given, count: 333 * 217) == GamutTestColour.pixels(mapped.texture, count: 333 * 217))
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
            commandBuffer.commit()
            commandBuffer.waitUntilCompleted()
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
            let samples = try OutputStagesParityTests.samples(picture)
            try write(name, samples.withUnsafeBytes { Data($0) })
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

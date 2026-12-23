import CoreImage
import Metal
import Testing
@testable import ArgentCore

/// Apple's RAW 8 noise stage holds the smooth part of a lossless M or S raw under a ceiling (`NoiseCeilingRepair`).
struct NoiseCeilingRepairTests {
    private static let ceiling: Float = 0.46

    private func texture(_ gpu: GPU, _ width: Int, _ height: Int, _ level: (Int, Int) -> Float) throws -> MTLTexture {
        let texture = try GPU.makeTexture(device: gpu.device, width: width, height: height, usage: [.shaderRead, .shaderWrite])
        var halves = [Float16](repeating: 1, count: width * height * 4)
        for y in 0..<height { for x in 0..<width { for c in 0..<3 { halves[(y * width + x) * 4 + c] = Float16(level(x, y)) } } }
        halves.withUnsafeBytes {
            texture.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0, withBytes: $0.baseAddress!, bytesPerRow: width * 8)
        }
        return texture
    }

    /// The repair of two whole pictures, or of the part of them from `origin`, into `output`.
    private func repair(_ gpu: GPU, reduced: MTLTexture, plain: MTLTexture, scale: Float, gain: Float, origin: (x: Int, y: Int) = (0, 0),
                        size: (width: Int, height: Int)? = nil, to output: MTLTexture, at place: (x: Int, y: Int) = (0, 0)) throws {
        // A workspace larger than the tile, as a frame's last tiles find it.
        let work = try NoiseCeilingRepair.Workspace(width: reduced.width + 5, height: reduced.height + 3, pool: gpu.texturePool)
        for (from, to) in [(reduced, work.reduced), (plain, work.plain)] {
            let halves = levels(from)
            halves.withUnsafeBytes {
                to.texture.replace(region: MTLRegionMake2D(0, 0, from.width, from.height), mipmapLevel: 0, withBytes: $0.baseAddress!,
                                   bytesPerRow: from.width * 8)
            }
        }
        try NoiseCeilingRepair(gpu: gpu).apply(work, seen: (reduced.width, reduced.height), origin: origin,
                                               size: size ?? (reduced.width, reduced.height), scale: scale, gain: gain, to: output, at: place)
    }

    private func levels(_ texture: MTLTexture) -> [Float16] { NoiseCeilingRepairTests.halves(texture) }

    static func halves(_ texture: MTLTexture) -> [Float16] {
        var halves = [Float16](repeating: 0, count: texture.width * texture.height * 4)
        halves.withUnsafeMutableBytes {
            texture.getBytes($0.baseAddress!, bytesPerRow: texture.width * 8,
                             from: MTLRegionMake2D(0, 0, texture.width, texture.height), mipmapLevel: 0)
        }
        return halves
    }

    /// Repeatable noise of about `amount` standard deviation.
    private func noise(_ x: Int, _ y: Int, _ amount: Float) -> Float {
        var v = UInt64(truncatingIfNeeded: x &* 73_856_093 ^ y &* 19_349_663) &+ 0x9E37_79B9_7F4A_7C15
        v = (v ^ (v >> 30)) &* 0xBF58_476D_1CE4_E5B9
        v = (v ^ (v >> 27)) &* 0x94D0_49BB_1331_11EB
        return amount * (Float((v ^ (v >> 31)) % 10_001) / 5_000 - 1) * 1.732
    }

    /// A dark wall, a bright gray one above the ceiling, a blown sky and a dark branch across it. The decoder's answer takes
    /// from every pixel what its smooth part has over the ceiling, blown pixels aside.
    @Test(arguments: [Float(1), 0.25], [Float(1), 1.88])
    func whatTheCeilingTookComesBack(scale: Float, gain: Float) throws {
        let gpu = try GPU(), width = 192, height = 96, clip: Float = 1.13
        let branch = 44..<(scale == 1 ? 48 : 45)
        func scene(_ x: Int, _ y: Int) -> Float {
            if x < 64 { return 0.05 }
            if x < 128 { return 0.7 }
            return branch.contains(y) ? 0.08 : clip
        }
        let spread = NoiseCeilingRepair.Radii(scale: scale).loss
        func smooth(_ x: Int, _ y: Int) -> Float {
            var sum: Float = 0
            for v in -spread...spread { for u in -spread...spread {
                sum += scene(min(width - 1, max(0, x + u)), min(height - 1, max(0, y + v)))
            } }
            return sum / Float((2 * spread + 1) * (2 * spread + 1))
        }
        func reducedLevel(_ x: Int, _ y: Int) -> Float {
            scene(x, y) == clip ? clip : scene(x, y) - max(0, smooth(x, y) - Self.ceiling) + self.noise(x, y, 0.002)
        }
        let reduced = try texture(gpu, width, height) { gain * reducedLevel($0, $1) }
        let plain = try texture(gpu, width, height) { gain * (scene($0, $1) + (scene($0, $1) == clip ? 0 : self.noise($0, $1, 0.02))) }
        let output = try texture(gpu, width, height) { _, _ in 0 }
        try repair(gpu, reduced: reduced, plain: plain, scale: scale, gain: gain, to: output)

        let before = levels(reduced), after = levels(output)
        func value(_ halves: [Float16], _ x: Int, _ y: Int) -> Float { Float(halves[(y * width + x) * 4 + 1]) / gain }
        #expect(value(before, 96, 20) < 0.5 && value(before, 160, 44) < -0.05)
        var wall: [Float] = [], twig: [Float] = []
        for y in 10..<86 { for x in 80..<112 { wall.append(value(after, x, y)) } }
        for y in branch { for x in 140..<180 { twig.append(value(after, x, y)) } }
        let mean = wall.reduce(0, +) / Float(wall.count)
        let deviation = (wall.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / Float(wall.count)).squareRoot()
        #expect(abs(mean - 0.7) < 0.003, "the wall is \(mean)")
        #expect(deviation < 0.012, "the clean decode's noise came back: \(deviation)")
        #expect(twig.allSatisfy { abs($0 - 0.08) < 0.07 }, "\(twig.min() ?? 0) to \(twig.max() ?? 0)")
        let far = 64 - NoiseCeilingRepair.reach
        #expect((0..<height).allSatisfy { y in (0..<(far * 4)).allSatisfy { after[y * width * 4 + $0] == before[y * width * 4 + $0] } })
        #expect((0..<30).allSatisfy { y in (160..<width).allSatisfy { value(after, $0, y) == value(before, $0, y) } })
    }

    @Test func aPictureInTilesIsThePictureWhole() throws {
        let gpu = try GPU(), width = 160, height = 120
        let plain = try texture(gpu, width, height) { x, y in (x / 13 + y / 9).isMultiple(of: 3) ? 1.13 : 0.06 + self.noise(x, y, 0.01) }
        let reduced = try texture(gpu, width, height) { x, y in (x / 13 + y / 9).isMultiple(of: 3) ? 1.13 : -0.2 + Float(x % 7) * 0.02 }
        let edge = NoiseCeilingRepair.reach
        let whole = try texture(gpu, width, height) { _, _ in 0 }, pieced = try texture(gpu, width, height) { _, _ in 0 }
        try repair(gpu, reduced: reduced, plain: plain, scale: 1, gain: 1, to: whole)
        func cut(_ source: MTLTexture, _ x: Range<Int>, _ y: Range<Int>) throws -> MTLTexture {
            let halves = levels(source)
            let piece = try texture(gpu, x.count, y.count) { _, _ in 0 }
            var part: [Float16] = []
            for row in y { part += halves[((row * width + x.lowerBound) * 4)..<((row * width + x.upperBound) * 4)] }
            part.withUnsafeBytes {
                piece.replace(region: MTLRegionMake2D(0, 0, x.count, y.count), mipmapLevel: 0, withBytes: $0.baseAddress!, bytesPerRow: x.count * 8)
            }
            return piece
        }
        for (x, y) in [(0..<70, 0..<50), (70..<160, 0..<50), (0..<70, 50..<120), (70..<160, 50..<120)] {
            let seenX = max(0, x.lowerBound - edge)..<min(width, x.upperBound + edge)
            let seenY = max(0, y.lowerBound - edge)..<min(height, y.upperBound + edge)
            try repair(gpu, reduced: try cut(reduced, seenX, seenY), plain: try cut(plain, seenX, seenY), scale: 1, gain: 1,
                       origin: (x.lowerBound - seenX.lowerBound, y.lowerBound - seenY.lowerBound), size: (x.count, y.count),
                       to: pieced, at: (x.lowerBound, y.lowerBound))
        }
        #expect(levels(whole) == levels(pieced))
        #expect(levels(whole) != levels(reduced))
    }

    @Test func aLosslessMOrSDecodeIsCurrentOnlyRepaired() {
        func pins(_ mode: String?, repaired: Bool?, version: String = DecodePins.currentVersion) -> DecodePins {
            DecodePins(version: version, decoderVersion: "8", baselineExposure: 0, shadowBias: 0, sharpness: 0, boost: 0, boostShadow: 0,
                       gamutMapping: false, highlightRecovery: true, extendedDynamicRange: 1, neutralChromaticity: .init(x: 0.33, y: 0.35),
                       moireReduction: 1, contrast: 0, detail: 0, anchorDecodedMidTone: 0.08, anchorVersion: "1", exposureGainStops: 1,
                       luminanceNoiseReduction: 0.4, colorNoiseReduction: 0.5, lensCorrection: false, scale: 1, draftMode: false,
                       rawMode: mode, repairsNoiseCeiling: repaired)
        }
        for mode in ["lossless M", "lossless S"] {
            #expect(!pins(mode, repaired: nil).isCurrent)
            #expect(pins(mode, repaired: true).isCurrent)
        }
        for mode in ["lossless L", "uncompressed", "compressed", nil] { #expect(pins(mode, repaired: nil).isCurrent) }
        #expect(!pins("lossless L", repaired: nil, version: "2026-01-01-1").isCurrent)
    }
}

struct NoiseCeilingSampleTests {
    private static let samples = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent("samples")
    private static func sample(_ name: String) -> URL { samples.appendingPathComponent("ILCE-7M4_\(name).ARW") }
    private static let medium = sample("DSC06675_FullFrame-LossLess-Compressed-Medium")
    private static let small = sample("DSC06676_FullFrame-LossLess-Compressed-Small")
    private static let large = sample("DSC06674_FullFrame-LossLess-Compressed-Large")
    static let hasSamples = [medium, small, large].allSatisfy { FileManager.default.fileExists(atPath: $0.path) }

    /// The filter's own picture with the decode's settings, noise reduction on or off.
    private func applePicture(_ url: URL, _ options: DecodeOptions, reducing: Bool, gpu: GPU) throws -> (halves: [Float16], width: Int, height: Int) {
        let filter = try #require(CIRAWFilter(imageURL: url))
        filter.orientation = .up
        AppleRawDecoder.configure(filter, options: options, iso: AppleRawDecoder.isoSpeed(of: filter), layout: try ARWLayout.read(from: url))
        if !reducing {
            filter.moireReductionAmount = 0
            filter.luminanceNoiseReductionAmount = 0
            filter.colorNoiseReductionAmount = 0
        }
        let image = try #require(filter.outputImage), extent = image.extent.integral
        let texture = try GPU.makeTexture(device: gpu.device, width: Int(extent.width), height: Int(extent.height), usage: [.shaderRead, .shaderWrite])
        let destination = CIRenderDestination(mtlTexture: texture, commandBuffer: nil)
        destination.colorSpace = gpu.workingColorSpace
        _ = try gpu.makeContext().startTask(toRender: image, from: extent, to: destination, at: .zero).waitUntilCompleted()
        return (NoiseCeilingRepairTests.halves(texture), texture.width, texture.height)
    }

    /// On both samples the noise stage flattened a wall at 0.65 of the decode's light to 0.46 and put the dark edges of a
    /// blown sky under black (measured 2026-12-22, macOS 27.2.1). Within 24 columns and 16 rows of full-frame S's cut
    /// sides its picture has the band Apple reads past the data for.
    @Test(.enabled(if: NoiseCeilingSampleTests.hasSamples), arguments: [Float(1), 0.5, 0.25])
    func brightWallsKeepTheirLevelsAndDarkEdgesStayAboveBlack(scale: Float) throws {
        let gpu = try GPU()
        for url in [Self.medium, Self.small] {
            var options = DecodeOptions()
            options.scale = scale
            options.lensCorrection = false
            let name = "\(url.lastPathComponent) at \(scale)"
            let frame = try AppleRawDecoder(gpu: gpu).decode(url, options: options)
            #expect(frame.pins?.repairsNoiseCeiling == true && frame.pins?.moireReduction == 1 && frame.pins?.colorNoiseReduction == 0.5)
            let plain = try applePicture(url, options, reducing: false, gpu: gpu), apple = try applePicture(url, options, reducing: true, gpu: gpu)
            let ours = NoiseCeilingRepairTests.halves(frame.texture)
            let pins = try #require(frame.pins), gain = exp2(pins.exposureGainStops + pins.modeExposureStops)
            func level(_ halves: [Float16], _ width: Int, _ x: Int, _ y: Int) -> Float {
                let i = (y * width + x) * 4
                return (0.2627 * Float(halves[i]) + 0.678 * Float(halves[i + 1]) + 0.0593 * Float(halves[i + 2])) / gain
            }
            var bright = 0, flattened = 0, stillFlat = 0, black = 0, stillBlack = 0, untouched = 0, moved = 0
            let edge = 8
            // Core Image's rows run up from the bottom, and the trim is off the picture's bottom and right.
            let rowsOff = frame.height < plain.height ? pins.trimRows : 0
            try #require(plain.width == apple.width && plain.height == apple.height && frame.width <= plain.width
                && frame.height + rowsOff == plain.height && ours.count == frame.width * frame.height * 4)
            for y in edge..<(frame.height - edge) {
                for x in edge..<(frame.width - edge) {
                    let clean = level(plain.halves, plain.width, x, y + rowsOff)
                    let theirs = level(apple.halves, apple.width, x, y + rowsOff), our = level(ours, frame.width, x, y)
                    if clean > 0.55, clean < 0.8 {
                        bright += 1
                        if theirs < 0.8 * clean { flattened += 1 }
                        if our < 0.8 * clean { stillFlat += 1 }
                    }
                    if theirs < -0.01 { black += 1 }
                    if our < -0.01 { stillBlack += 1 }
                    if clean < 0.2 { untouched += our == theirs ? 1 : 0; moved += our == theirs ? 0 : 1 }
                }
            }
            #expect(bright > Int(20_000 * scale * scale) && flattened > bright / 2, "\(name): Apple flattens \(flattened) of \(bright)")
            #expect(stillFlat < bright / 200, "\(name): \(stillFlat) of \(bright) still flat")
            #expect(black > 0 || scale < 0.5, "\(name): Apple puts \(black) under black")
            #expect(stillBlack <= black / 50, "\(name): \(stillBlack) of \(black) still under black")
            #expect(untouched > 5 * moved, "\(name): \(moved) dark pixels moved, \(untouched) kept")
        }
    }

    @Test(.enabled(if: NoiseCeilingSampleTests.hasSamples))
    func aRepairedDecodeIsTheSameInTilesAndABayerRawIsLeftAlone() throws {
        let gpu = try GPU(), decoder = AppleRawDecoder(gpu: gpu)
        var options = DecodeOptions()
        options.lensCorrection = false
        let whole = try decoder.decode(Self.small, options: options)
        options.tileSize = 1024
        let tiled = try decoder.decode(Self.small, options: options)
        let (a, b) = (NoiseCeilingRepairTests.halves(whole.texture), NoiseCeilingRepairTests.halves(tiled.texture))
        try #require(a.count == b.count)
        #expect(zip(a, b).allSatisfy { abs($0 - $1) <= 0.002 * max(1, abs($0)) })

        options.tileSize = nil
        options.scale = 0.25
        let bayer = try decoder.decode(Self.large, options: options)
        #expect(bayer.pins?.repairsNoiseCeiling == nil && bayer.pins?.isCurrent == true)
        #expect(NoiseCeilingRepairTests.halves(bayer.texture) == (try applePicture(Self.large, options, reducing: true, gpu: gpu)).halves)
    }
}

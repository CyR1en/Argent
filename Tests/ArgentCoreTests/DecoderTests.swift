import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation
import ImageIO
import Metal
import Testing
@testable import ArgentCore

@Suite struct ExposureAnchorTests {
    @Test func movesTheBaselineZeroMidToneToTheFilmMidGray() {
        let stops = ExposureAnchor.gainStops()
        let decoded = ExposureAnchor.decodedMidTone * exp2(stops)
        #expect(abs(decoded - ExposureAnchor.filmMidGray) < 1e-6)
        #expect(abs(stops - log2(Float(2.25))) < 1e-5)
    }

    @Test func subtractsApplesDefaultBaselineWhenItIsLeftOn() {
        let stops = ExposureAnchor.gainStops(baselineExposure: 0.3)
        let lifted = ExposureAnchor.decodedMidTone * exp2(Float(0.3))
        #expect(abs(lifted * exp2(stops) - ExposureAnchor.filmMidGray) < 1e-5)
        #expect(abs(stops - 0.87) < 0.01)
    }

    @Test func leavesISO100AndAboveAlone() {
        let reference = ExposureAnchor.gainStops()
        for iso: Float in [100, 250, 640, 3200, 51200] {
            #expect(ExposureAnchor.gainStops(iso: iso) == reference, "ISO \(iso)")
        }
    }

    @Test func keepsISO100GainBelowISO100() {
        let reference = ExposureAnchor.gainStops()
        #expect(abs(ExposureAnchor.gainStops(iso: 50) - (reference - 1)) < 1e-5)
        let sixtyFour = reference - log2(Float(100) / 64)
        #expect(abs(ExposureAnchor.gainStops(iso: 64) - sixtyFour) < 1e-5)
    }

    @Test func ignoresAnISOItCannotUse() {
        let reference = ExposureAnchor.gainStops()
        #expect(ExposureAnchor.gainStops(iso: 0) == reference)
        #expect(ExposureAnchor.gainStops(iso: -50) == reference)
        #expect(ExposureAnchor.gainStops(iso: nil) == reference)
    }
}

@Suite struct NoiseReductionTests {
    @Test func luminanceTiersFollowTheISO() {
        for iso: Float in [50, 100, 400, 1599] {
            #expect(NoiseReduction.luminanceAmount(iso: iso) == 0.4, "ISO \(iso)")
        }
        for iso: Float in [1600, 3200, 6400] {
            #expect(NoiseReduction.luminanceAmount(iso: iso) == 0.6, "ISO \(iso)")
        }
        for iso: Float in [6401, 12800, 102400, 204800] {
            #expect(NoiseReduction.luminanceAmount(iso: iso) == 0.9, "ISO \(iso)")
        }
    }

    @Test func anUnknownISOGetsTheLowTier() {
        #expect(NoiseReduction.luminanceAmount(iso: nil) == 0.4)
        #expect(NoiseReduction.luminanceAmount(iso: 0) == 0.4)
        #expect(NoiseReduction.luminanceAmount(iso: -1) == 0.4)
    }

    @Test func raw9AmountsFollowItsTable() {
        let table = NoiseReduction.learnedLuminanceTable
        for knot in table { #expect(NoiseReduction.learnedLuminanceAmount(iso: knot.iso) == knot.amount, "ISO \(knot.iso)") }
        for iso: Float in [50, 100, 250, 400, 640] { #expect(NoiseReduction.learnedLuminanceAmount(iso: iso) == table.first!.amount) }
        for iso: Float in [32000, 51200, 102400, 204800] { #expect(NoiseReduction.learnedLuminanceAmount(iso: iso) == table.last!.amount) }
        let between = NoiseReduction.learnedLuminanceAmount(iso: 1600 * Float(1.25).squareRoot())
        let low = table.first { $0.iso == 1600 }!.amount, high = table.first { $0.iso == 2000 }!.amount
        #expect(abs(between - (low + high) / 2) < 1e-5)
        for (iso, amount): (Float, Float) in [(800, 0.012408), (3200, 0.175559), (6400, 0.297300), (12800, 0.400002)] {
            #expect(abs(NoiseReduction.learnedLuminanceAmount(iso: iso) - amount) < 1e-6, "ISO \(iso)")
        }
        var previous: Float = 0
        var iso: Float = 50
        while iso <= 204800 {
            let amount = NoiseReduction.learnedLuminanceAmount(iso: iso)
            #expect(amount >= previous && amount >= 0 && amount <= 1, "ISO \(iso)")
            previous = amount
            iso *= 1.05
        }
        for iso: Float? in [nil, 0, -1] { #expect(NoiseReduction.learnedLuminanceAmount(iso: iso) == table.first!.amount) }
        #expect(zip(table, table.dropFirst()).allSatisfy { $0.iso < $1.iso && $0.amount <= $1.amount })
    }
}

@Suite struct ExifISOTests {
    private let ratings = kCGImagePropertyExifISOSpeedRatings as String
    private let recommended = kCGImagePropertyExifRecommendedExposureIndex as String

    @Test func readsTheRatingWhenItIsUsable() {
        #expect(AppleRawDecoder.isoSpeed(exif: [ratings: [400], recommended: 400]) == 400)
        #expect(AppleRawDecoder.isoSpeed(exif: [ratings: [250]]) == 250)
        #expect(AppleRawDecoder.isoSpeed(exif: [ratings: [800, 1600]]) == 800)
    }

    @Test func fallsBackToTheRecommendedIndexWhenTheRatingIsAbsentOrSaturated() {
        #expect(AppleRawDecoder.isoSpeed(exif: [recommended: 800]) == 800)
        // ISOSpeedRatings is an Exif SHORT: 102400 and 204800 files carry 65535.
        #expect(AppleRawDecoder.isoSpeed(exif: [ratings: [65535], recommended: 102400]) == 102400)
        #expect(AppleRawDecoder.isoSpeed(exif: [ratings: [65535], recommended: 204800]) == 204800)
    }

    @Test func keepsASaturatedRatingWhenNothingBetterExists() {
        #expect(AppleRawDecoder.isoSpeed(exif: [ratings: [65535]]) == 65535)
    }

    @Test func returnsNilWithoutEitherKey() {
        #expect(AppleRawDecoder.isoSpeed(exif: [:]) == nil)
        #expect(AppleRawDecoder.isoSpeed(exif: [ratings: [] as [Int]]) == nil)
    }
}

@Suite struct DecodePinsTests {
    @Test func roundTripsThroughJSON() throws {
        let pins = DecodePins(
            version: DecodePins.currentVersion, decoderVersion: "8", baselineExposure: 0, shadowBias: 0, sharpness: 0,
            boost: 0, boostShadow: 0, gamutMapping: false, highlightRecovery: true, extendedDynamicRange: 1,
            neutralChromaticity: AppleRawDecoder.daylightNeutral, moireReduction: nil, contrast: 0, detail: 0,
            anchorDecodedMidTone: ExposureAnchor.decodedMidTone, anchorVersion: AppleRawDecoder.anchorVersion,
            exposureGainStops: ExposureAnchor.gainStops(), luminanceNoiseReduction: 0.4, colorNoiseReduction: 0.5,
            lensCorrection: true, scale: 1, draftMode: false)
        let data = try JSONEncoder().encode(pins)
        #expect(try JSONDecoder().decode(DecodePins.self, from: data) == pins)

        let readback = DecodeReadback(asShotTemperature: 5052, asShotTint: 12, neutralTemperature: 5501, neutralTint: 10)
        let readbackData = try JSONEncoder().encode(readback)
        #expect(try JSONDecoder().decode(DecodeReadback.self, from: readbackData) == readback)
    }

    @Test func controlsADecoderDoesNotTakeReadAsAbsent() throws {
        var pins = DecodePins(
            version: DecodePins.currentVersion, decoderVersion: "9", baselineExposure: 0, shadowBias: 0, sharpness: 0,
            boost: 0, boostShadow: 0, gamutMapping: false, highlightRecovery: true, extendedDynamicRange: 1,
            neutralChromaticity: AppleRawDecoder.daylightNeutral, moireReduction: nil, contrast: 0, detail: nil,
            anchorDecodedMidTone: ExposureAnchor.decodedMidTone, anchorVersion: AppleRawDecoder.anchorVersion,
            exposureGainStops: ExposureAnchor.gainStops(), luminanceNoiseReduction: 0.176, colorNoiseReduction: nil,
            lensCorrection: true, scale: 1, draftMode: false)
        let data = try JSONEncoder().encode(pins)
        let text = try #require(String(data: data, encoding: .utf8))
        #expect(!text.contains("colorNoiseReduction") && !text.contains("\"detail\"") && !text.contains("moireReduction"))
        #expect(try JSONDecoder().decode(DecodePins.self, from: data) == pins)
        pins.decoderVersion = "8"
        pins.colorNoiseReduction = 0.5
        pins.detail = 0
        let older = try JSONEncoder().encode(pins)
        #expect(try JSONDecoder().decode(DecodePins.self, from: older).colorNoiseReduction == 0.5)
        #expect(try JSONDecoder().decode(DecodePins.self, from: older).detail == 0)
    }

    @Test func theDaylightNeutralIsD55() {
        #expect(abs(AppleRawDecoder.daylightNeutral.x - 0.33243) < 1e-6)
        #expect(abs(AppleRawDecoder.daylightNeutral.y - 0.34744) < 1e-6)
    }
}

@Suite struct AppleRawDecoderTests {
    private static let sample = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("samples/ILCE-7M4_DSC06674_FullFrame-LossLess-Compressed-Large.ARW")

    private static var hasSample: Bool { FileManager.default.fileExists(atPath: sample.path) }

    private func geometricMeanLuminance(_ texture: MTLTexture) -> Double {
        let width = texture.width
        let height = texture.height
        var halves = [Float16](repeating: 0, count: width * height * 4)
        halves.withUnsafeMutableBytes { buffer in
            texture.getBytes(buffer.baseAddress!, bytesPerRow: width * 8,
                             from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
        }
        var logSum = 0.0
        var count = 0.0
        for i in 0..<(width * height) {
            let base = i * 4
            let red = Double(halves[base])
            let green = Double(halves[base + 1])
            let blue = Double(halves[base + 2])
            let luminance = 0.2627 * red + 0.6780 * green + 0.0593 * blue
            if luminance > 1e-5 {
                logSum += log2(luminance)
                count += 1
            }
        }
        return exp2(logSum / count)
    }

    @Test(.enabled(if: AppleRawDecoderTests.hasSample))
    func putsAMeteredFrameNearMidGray() throws {
        let gpu = try GPU()
        var options = DecodeOptions()
        options.scale = 0.125
        options.lensCorrection = false
        options.colorNoiseReduction = 0
        options.luminanceNoiseReduction = 0
        let frame = try AppleRawDecoder(gpu: gpu).decode(Self.sample, options: options)

        #expect(frame.decoderVersion == "8")
        #expect(frame.pins?.version == DecodePins.currentVersion)
        #expect(frame.pins?.luminanceNoiseReduction == 0)
        let measured = geometricMeanLuminance(frame.texture)
        let offByStops = log2(measured / 0.172)
        print(String(format: "MEASURE metered frame: geometric-mean luminance %.5f, %+.4f stops from 0.172", measured, offByStops))
        #expect(abs(offByStops) < 0.15, "geometric-mean luminance \(measured), \(offByStops) stops from 0.172")
    }

    @Test func onlyAFiniteExtentWithAreaHasPixels() {
        #expect(AppleRawDecoder.hasPixels(CGRect(x: 0, y: 12, width: 7008, height: 4660)))
        #expect(AppleRawDecoder.hasPixels(CGRect(x: 0, y: 0, width: 1, height: 1)))
        #expect(!AppleRawDecoder.hasPixels(.zero) && !AppleRawDecoder.hasPixels(CGRect(x: 0, y: 0, width: 7008, height: 0)))
        #expect(!AppleRawDecoder.hasPixels(.infinite) && !AppleRawDecoder.hasPixels(.null))
        #expect(!AppleRawDecoder.hasPixels(CGRect(x: 0, y: 0, width: CGFloat.nan, height: 4672)))
        #expect(!AppleRawDecoder.hasPixels(CGRect(x: 0, y: 0, width: 7008, height: CGFloat.infinity)))
    }

    @Test func rowShiftMovesRowsUp() throws {
        let gpu = try GPU()
        let extent = CGRect(x: 0, y: 0, width: 4, height: 32)
        let line = CIImage(color: CIColor(red: 1, green: 1, blue: 1)).cropped(to: CGRect(x: 0, y: 16, width: 4, height: 1))
        let image = line.composited(over: CIImage(color: CIColor(red: 0, green: 0, blue: 0)).cropped(to: extent))
        func rows(_ image: CIImage) throws -> [Double] {
            let texture = try gpu.texturePool.acquire(width: Int(extent.width), height: Int(extent.height))
            let commandBuffer = try #require(gpu.queue.makeCommandBuffer())
            gpu.ciContext.render(image, to: texture.texture, commandBuffer: commandBuffer, bounds: extent, colorSpace: gpu.workingColorSpace)
            commandBuffer.commit()
            commandBuffer.waitUntilCompleted()
            let pixels = ExposureAnalyzer.pixels(of: texture.texture)
            var green: [Double] = []
            for row in 0..<Int(extent.height) { green.append(Double(pixels[row * Int(extent.width) * 4 + 1])) }
            return green
        }
        func centroid(_ values: [Double]) -> Double {
            var moment = 0.0, total = 0.0
            for (row, value) in values.enumerated() {
                moment += (Double(row) + 0.5) * value
                total += value
            }
            return moment / total
        }
        let plain = try rows(image)
        #expect(abs(centroid(plain) - 16.5) < 1e-3)
        for (phase, moment) in [(-0.4, -0.3893), (0.25, 0.2302)] {
            let shift = CIFilter.convolution9Vertical()
            shift.inputImage = image.clampedToExtent()
            shift.weights = AppleRawDecoder.rowShiftWeights(phase)
            shift.bias = 0
            let moved = try rows(try #require(shift.outputImage).cropped(to: extent))
            #expect(abs(centroid(moved) - (16.5 - moment)) < 0.01, "phase \(phase): centroid \(centroid(moved))")
            #expect(abs(moved.reduce(0, +) - plain.reduce(0, +)) < 0.01, "phase \(phase)")
        }
    }

    @Test func onlyAPartCoveredRowOrColumnIsRepeated() throws {
        let gpu = try GPU()
        // Each pixel its own value, and Core Image's y up, as `values` reads its rows.
        func picture(_ width: Int, _ height: Int) -> CIImage {
            (0..<(width * height)).reduce(CIImage.empty()) { picture, i in
                CIImage(color: CIColor(red: CGFloat(i + 1) / 64, green: 0, blue: 0))
                    .cropped(to: CGRect(x: i % width, y: i / width, width: 1, height: 1)).composited(over: picture)
            }
        }
        func values(_ image: CIImage) throws -> [[Float]] {
            let extent = image.extent
            let texture = try gpu.texturePool.acquire(width: Int(extent.width), height: Int(extent.height)).texture
            let destination = CIRenderDestination(mtlTexture: texture, commandBuffer: nil)
            destination.colorSpace = gpu.workingColorSpace
            _ = try gpu.ciContext.startTask(toRender: image, from: extent, to: destination, at: .zero).waitUntilCompleted()
            let pixels = ExposureAnalyzer.pixels(of: texture)
            return (0..<texture.height).map { y in (0..<texture.width).map { Float(pixels[(y * texture.width + $0) * 4]) } }
        }
        let image = picture(6, 5), given = try values(image)
        func repaired(_ native: CGSize, _ scale: Float) throws -> [[Float]] {
            let repaired = AppleRawDecoder.repeatingWholeEdges(of: image, native: native, scale: scale)
            #expect(repaired.extent == image.extent)
            return try values(repaired)
        }
        #expect(try repaired(CGSize(width: 12, height: 8.7), 0.5) == Array(given[0..<4]) + [given[3]])
        #expect(try repaired(CGSize(width: 11, height: 10), 0.5) == given.map { Array($0[0..<5]) + [$0[4]] })
        let both = given.map { Array($0[0..<5]) + [$0[4]] }
        #expect(try repaired(CGSize(width: 11, height: 9), 0.5) == Array(both[0..<4]) + [both[3]])
        // Whole sides, a side a Float's rounding short of whole, one the native size does not explain, and full size.
        for (native, scale) in [(CGSize(width: 12, height: 10), Float(0.5)), (CGSize(width: 11.9999, height: 9.9999), 0.5),
                                (CGSize(width: 8, height: 6), 0.5), (CGSize(width: 5.5, height: 4.5), 1)] {
            #expect(try repaired(native, scale) == given, "\(native) at \(scale)")
        }
    }

    @Test(.enabled(if: AppleRawDecoderTests.hasSample))
    func configureAppliesEveryPinAndReadsThemBack() throws {
        let filter = try #require(CIRAWFilter(imageURL: Self.sample))
        var options = DecodeOptions()
        options.scale = 0.25
        options.lensCorrection = false
        options.colorNoiseReduction = 0.3
        let iso = AppleRawDecoder.isoSpeed(of: filter)
        #expect(iso != nil && iso! > 0)
        let (pins, readback) = AppleRawDecoder.configure(filter, options: options, iso: iso)

        #expect(filter.decoderVersion == .version8)
        #expect(filter.baselineExposure == 0)
        #expect(filter.shadowBias == 0)
        #expect(filter.sharpnessAmount == 0)
        #expect(filter.boostAmount == 0)
        #expect(filter.boostShadowAmount == 0)
        #expect(filter.isGamutMappingEnabled == false)
        #expect(filter.isHighlightRecoveryEnabled == true)
        #expect(filter.extendedDynamicRangeAmount == 1)
        #expect(abs(filter.neutralChromaticity.x - 0.33243) < 1e-4)
        #expect(abs(filter.neutralChromaticity.y - 0.34744) < 1e-4)
        #expect(filter.isMoireReductionSupported)
        #expect(filter.moireReductionAmount == 1)
        #expect(filter.contrastAmount == 0)
        #expect(filter.detailAmount == 0)
        #expect(filter.exposure == ExposureAnchor.gainStops(iso: iso))
        #expect(filter.scaleFactor == 0.25)
        #expect(filter.isDraftModeEnabled)
        #expect(filter.isLensCorrectionEnabled == false)
        #expect(filter.luminanceNoiseReductionAmount == NoiseReduction.luminanceAmount(iso: iso))
        #expect(filter.colorNoiseReductionAmount == 0.3)

        #expect(pins.version == DecodePins.currentVersion)
        #expect(pins.decoderVersion == "8")
        #expect(pins.neutralChromaticity == AppleRawDecoder.daylightNeutral)
        #expect(pins.moireReduction == 1)
        #expect(pins.anchorDecodedMidTone == ExposureAnchor.decodedMidTone)
        #expect(pins.anchorVersion == "1")
        #expect(pins.exposureGainStops == ExposureAnchor.gainStops(iso: iso))
        #expect(pins.luminanceNoiseReduction == NoiseReduction.luminanceAmount(iso: iso))
        #expect(pins.colorNoiseReduction == 0.3)
        #expect(pins.lensCorrection == false)
        #expect(pins.scale == 0.25)
        #expect(pins.draftMode)

        print(String(format: "MEASURE ISO %.0f, as shot %.0f K tint %.1f, D55 reads back %.0f K tint %.1f", iso ?? 0,
                     readback.asShotTemperature, readback.asShotTint, readback.neutralTemperature, readback.neutralTint))
        #expect(abs(readback.neutralTemperature - 5501) < 10)
        #expect(abs(readback.neutralTint - 10) < 1)
        #expect(readback.asShotTemperature >= 2000 && readback.asShotTemperature <= 50000)

        options.luminanceNoiseReduction = 0.15
        let explicit = AppleRawDecoder.configure(filter, options: options, iso: iso)
        #expect(filter.luminanceNoiseReductionAmount == 0.15)
        #expect(explicit.pins.luminanceNoiseReduction == 0.15)
    }

    @Test(.enabled(if: AppleRawDecoderTests.hasSample))
    func raw8BayerPreviewMatchesTheConfiguredDraft() throws {
        let side = 960
        let gpu = try GPU()
        var options = DecodeOptions()
        options.appleDecoder = .classic
        options.lensCorrection = false
        options.maxLongSide = side
        let frame = try AppleRawDecoder(gpu: gpu, contextPerDecode: true).decode(Self.sample, options: options)
        #expect(frame.decoderVersion == "8")

        // RAW 8 can report the same settings with different fine detail.
        func draftFromNativeOutput() throws -> CIImage {
            let filter = try #require(CIRAWFilter(imageURL: Self.sample))
            let layout = try ARWLayout.read(from: Self.sample)
            var native = options
            native.maxLongSide = nil
            _ = AppleRawDecoder.configure(filter, options: native, iso: AppleRawDecoder.isoSpeed(of: filter), layout: layout)
            let output = try #require(filter.outputImage)
            filter.scaleFactor = Float(side) / Float(max(output.extent.width, output.extent.height))
            filter.isDraftModeEnabled = true
            return try #require(filter.outputImage)
        }
        try expectPreview(frame, matching: draftFromNativeOutput(), gpu: gpu, context: gpu.makeContext())
    }

    private func expectPreview(_ frame: LinearFrame, matching image: CIImage, gpu: GPU, context: CIContext) throws {
        let extent = image.extent.integral
        try #require(frame.width == Int(extent.width) && frame.height == Int(extent.height))
        let reference = try gpu.texturePool.acquire(width: Int(extent.width), height: Int(extent.height))
        let destination = CIRenderDestination(mtlTexture: reference.texture, commandBuffer: nil)
        destination.colorSpace = gpu.workingColorSpace
        let task = try context.startTask(toRender: image, from: extent, to: destination, at: .zero)
        _ = try task.waitUntilCompleted()
        let actual = ExposureAnalyzer.pixels(of: frame.texture)
        let expected = ExposureAnalyzer.pixels(of: reference.texture)
        let same = actual.withUnsafeBytes { a in expected.withUnsafeBytes { b in a.elementsEqual(b) } }
        #expect(same, "the RAW \(frame.decoderVersion) preview must retain the configured pixels")
    }

    private static let medium = sample.deletingLastPathComponent()
        .appendingPathComponent("ILCE-7M4_DSC06675_FullFrame-LossLess-Compressed-Medium.ARW")

    @Test(.enabled(if: AppleRawDecoderTests.hasSample))
    func raw9AppliesItsPinsAndLeavesWhatItDoesNotTake() throws {
        let filter = try #require(CIRAWFilter(imageURL: Self.sample))
        var options = DecodeOptions()
        options.scale = 0.25
        options.appleDecoder = .learned
        options.luminanceNoiseReduction = 0.9
        let iso = AppleRawDecoder.isoSpeed(of: filter)
        let (pins, readback) = AppleRawDecoder.configure(filter, options: options, iso: iso, layout: try ARWLayout.read(from: Self.sample))

        #expect(filter.decoderVersion.rawValue == "9" && pins.decoderVersion == AppleRawDecoder.learnedDecoderVersion)
        #expect(!filter.isColorNoiseReductionSupported && !filter.isDetailSupported && !filter.isMoireReductionSupported)
        #expect(pins.colorNoiseReduction == nil && pins.detail == nil && pins.moireReduction == nil)
        let amount = NoiseReduction.learnedLuminanceAmount(iso: iso)
        #expect(filter.luminanceNoiseReductionAmount == amount && pins.luminanceNoiseReduction == amount)
        #expect(filter.sharpnessAmount == 0 && filter.contrastAmount == 0 && filter.boostAmount == 0 && filter.boostShadowAmount == 0)
        #expect(filter.baselineExposure == 0 && filter.shadowBias == 0 && !filter.isGamutMappingEnabled)
        #expect(filter.isHighlightRecoveryEnabled && filter.extendedDynamicRangeAmount == 1)
        #expect(abs(filter.neutralChromaticity.x - 0.33243) < 1e-4 && abs(filter.neutralChromaticity.y - 0.34744) < 1e-4)
        #expect(filter.exposure == ExposureAnchor.gainStops(iso: iso) && pins.exposureGainStops == ExposureAnchor.gainStops(iso: iso))
        #expect(filter.scaleFactor == 0.25 && filter.isLensCorrectionEnabled == options.lensCorrection)
        #expect(pins.neutralChromaticity == AppleRawDecoder.daylightNeutral && pins.highlightRecovery && pins.sharpness == 0)
        #expect(pins.version == DecodePins.currentVersion && pins.rawMode == "lossless L")

        let fresh = try #require(CIRAWFilter(imageURL: Self.sample))
        fresh.decoderVersion = CIRAWDecoderVersion(rawValue: "9")
        print(String(format: "MEASURE RAW 9 at ISO %.0f: Apple's default luminance amount %.4f, the table's %.4f; D55 reads back %.0f K tint %.1f, as shot %.0f K tint %.1f",
                     iso ?? 0, fresh.luminanceNoiseReductionAmount, amount, readback.neutralTemperature, readback.neutralTint,
                     readback.asShotTemperature, readback.asShotTint))

        options.learnedLuminanceNoiseReduction = 0.2
        let explicit = AppleRawDecoder.configure(filter, options: options, iso: iso)
        #expect(filter.luminanceNoiseReductionAmount == 0.2 && explicit.pins.luminanceNoiseReduction == 0.2)

        let gpu = try GPU()
        #expect(throws: DecodeError.self) { try AppleRawDecoder(gpu: gpu).decode(Self.medium, options: options) }
        let classic = AppleRawDecoder.configure(try #require(CIRAWFilter(imageURL: Self.medium)), options: options, iso: iso)
        #expect(classic.pins.decoderVersion == AppleRawDecoder.pinnedDecoderVersion)
    }

    private static func colour(_ texture: MTLTexture) -> (mean: SIMD3<Double>, blocks: [SIMD3<Double>]) {
        let pixels = ExposureAnalyzer.pixels(of: texture), width = texture.width, height = texture.height
        var sum = SIMD3<Double>(repeating: 0)
        var blocks: [SIMD3<Double>] = []
        for by in stride(from: 0, to: height - 15, by: 16) {
            for bx in stride(from: 0, to: width - 15, by: 16) {
                var block = SIMD3<Double>(repeating: 0)
                for y in by..<(by + 16) {
                    for x in bx..<(bx + 16) {
                        let i = (y * width + x) * 4
                        block += SIMD3(Double(pixels[i]), Double(pixels[i + 1]), Double(pixels[i + 2]))
                    }
                }
                sum += block
                blocks.append(block / 256)
            }
        }
        return (sum, blocks)
    }

    /// RAW 9 renders the colour RAW 8 does. In a wide working space RAW 9 collapses red and turns a
    /// frame cyan (red against green 2.5 to 3.6 stops low), so its decodes work in extended linear sRGB
    /// (`GPU.learnedWorkingColorSpace`); this fails if that colour drifts. The lossless sample at the
    /// sheet's 960 pixels: the whole frame's red and blue against green within 0.06 stops of RAW 8's and
    /// its luminance within 0.05 (measured 2026-10-19: -0.030, -0.018 and +0.025),
    /// and of the 16-pixel blocks lit above 4 stops under mid-gray, no more than one in a hundred with
    /// its red against green half a stop below RAW 8's.
    @Test(.enabled(if: AppleRawDecoderTests.hasSample))
    func raw9ColourStaysWithRAW8s() throws {
        let gpu = try GPU()
        let decoder = AppleRawDecoder(gpu: gpu)
        var options = DecodeOptions()
        options.maxLongSide = 960
        let classic = try decoder.decode(Self.sample, options: options)
        options.appleDecoder = .learned
        let learned = try decoder.decode(Self.sample, options: options)
        #expect(classic.decoderVersion == "8" && learned.decoderVersion == "9")
        #expect(learned.width == classic.width && learned.height == classic.height)
        let a = Self.colour(classic.texture), b = Self.colour(learned.texture)
        let luma = SIMD3<Double>(0.2627, 0.6780, 0.0593)
        let redGreen = log2((b.mean.x / b.mean.y) / (a.mean.x / a.mean.y))
        let blueGreen = log2((b.mean.z / b.mean.y) / (a.mean.z / a.mean.y))
        let level = log2((b.mean * luma).sum() / (a.mean * luma).sum())
        let lit = zip(a.blocks, b.blocks).filter { $0.min() > 0.18 / 16 && $1.min() > 0.18 / 16 }
        let cyan = lit.filter { log2($1.x / $1.y) < log2($0.x / $0.y) - 0.5 }.count
        print(String(format: "MEASURE RAW 9 colour against RAW 8: red/green %+.4f, blue/green %+.4f, luminance %+.4f stops; %d of %d lit blocks half a stop or more less red",
                     redGreen, blueGreen, level, cyan, lit.count))
        #expect(abs(redGreen) < 0.06 && abs(blueGreen) < 0.06 && abs(level) < 0.05)
        #expect(lit.count > a.blocks.count / 4 && cyan * 100 < lit.count)
    }

    @Test func raw9sWorkingSpaceKeepsColoursOutsideSRGB() throws {
        let gpu = try GPU()
        let extent = CGRect(x: 0, y: 0, width: 4, height: 4)
        for colour in [SIMD3<Float>(1, 0, 0), SIMD3(0, 1, 0), SIMD3(0, 0, 1), SIMD3(0, 0.6, 0.6), SIMD3(0.9, 0.05, 0.4), SIMD3(0.18, 0.18, 0.18)] {
            let ci = try #require(CIColor(red: CGFloat(colour.x), green: CGFloat(colour.y), blue: CGFloat(colour.z), alpha: 1,
                                          colorSpace: gpu.workingColorSpace))
            let image = CIImage(color: ci).cropped(to: extent)
            let texture = try gpu.texturePool.acquire(width: 4, height: 4)
            let commandBuffer = try #require(gpu.queue.makeCommandBuffer())
            gpu.learnedContext.render(image, to: texture.texture, commandBuffer: commandBuffer, bounds: extent, colorSpace: gpu.workingColorSpace)
            commandBuffer.commit()
            commandBuffer.waitUntilCompleted()
            let pixel = ExposureAnalyzer.pixels(of: texture.texture)
            let out = SIMD3(Float(pixel[0]), Float(pixel[1]), Float(pixel[2]))
            let d = out - colour
            #expect(max(abs(d.x), abs(d.y), abs(d.z)) < 2e-3, "\(colour) came out \(out)")
        }
    }

    @Test(.enabled(if: AppleRawDecoderTests.hasSample))
    func raw9RepeatsBitForBit() throws {
        let gpu = try GPU(), other = try GPU()
        var options = DecodeOptions()
        options.maxLongSide = 960
        options.appleDecoder = .learned
        let decoder = AppleRawDecoder(gpu: gpu)
        func bits(_ frame: LinearFrame) -> [UInt16] { ExposureAnalyzer.pixels(of: frame.texture).map(\.bitPattern) }
        let first = bits(try decoder.decode(Self.sample, options: options))
        let again = bits(try decoder.decode(Self.sample, options: options))
        let elsewhere = bits(try AppleRawDecoder(gpu: other, contextPerDecode: true).decode(Self.sample, options: options))
        #expect(first.count == 960 * 640 * 4)
        #expect(first == again && first == elsewhere)
    }

    @Test func raw9StripsCoverTheUprightPictureWithinTheTileBudget() {
        for side in [1024, 2048] {
            for portrait in [false, true] {
                let extent = CGRect(x: -7, y: 12, width: portrait ? 4672 : 7008, height: portrait ? 7008 : 4672)
                let squares = AppleRawDecoder.tiles(of: extent, side: side)
                let strips = AppleRawDecoder.tiles(of: extent, side: side, strips: true)
                #expect(strips.count == squares.count)
                var edge = portrait ? extent.minY : extent.minX
                for strip in strips {
                    #expect(!strip.isEmpty && strip == strip.integral && extent.contains(strip))
                    #expect(strip.width * strip.height <= CGFloat(side * side))
                    #expect((portrait ? strip.width : strip.height) == 4672)
                    #expect((portrait ? strip.minY : strip.minX) == edge)
                    edge = portrait ? strip.maxY : strip.maxX
                }
                #expect(edge == (portrait ? extent.maxY : extent.maxX))
            }
        }
    }

    @Test func raw9KeepsSquaresWhenRoundingWouldExceedTheBudgetOrLoseAStop() {
        for extent in [CGRect(x: 0, y: 0, width: 10, height: 10), CGRect(x: 0, y: 0, width: 32, height: 24)] {
            let squares = AppleRawDecoder.tiles(of: extent, side: 5)
            #expect(AppleRawDecoder.tiles(of: extent, side: 5, strips: true) == squares)
        }
    }

    @Test(.enabled(if: AppleRawDecoderTests.hasSample))
    func raw9DevelopTilesAreTheSameBits() throws {
        let gpu = try GPU(maxIdlePoolBytes: 0)
        let decoder = AppleRawDecoder(gpu: gpu, contextPerDecode: true)
        func pixels(tile: Int, strips: Bool) throws -> [Float16] {
            try autoreleasepool {
                var options = DecodeOptions()
                options.appleDecoder = .learned
                options.tileSize = strips ? 768 : tile
                options.learnedTileSize = strips ? tile : nil
                options.lensCorrection = false
                let frame = try decoder.decode(Self.sample, options: options)
                let pins = try #require(frame.pins)
                try #require(pins.decoderVersion == AppleRawDecoder.learnedDecoderVersion)
                try #require(pins.tileSize == tile && !pins.lensCorrection)
                try #require(frame.width == 7008 && frame.height == 4672)
                let extent = CGRect(x: 0, y: 0, width: frame.width, height: frame.height)
                let plan = decoder.renderTiles(of: extent, options: options, pins: pins)
                try #require(plan.count > 1 && plan.allSatisfy { ($0.height == extent.height) == strips })
                let values = ExposureAnalyzer.pixels(of: frame.texture)
                try #require(values.count == frame.width * frame.height * 4)
                let green = stride(from: 1, to: values.count, by: 4 * 1024).map { values[$0] }
                try #require(green.allSatisfy(\.isFinite) && green.min() != green.max())
                return values
            }
        }
        let reference = try pixels(tile: 1536, strips: false)
        for (tile, strips) in [(1024, false), (2048, false), (1024, true), (2048, true)] {
            let other = try pixels(tile: tile, strips: strips)
            let same = reference.withUnsafeBytes { a in
                other.withUnsafeBytes { b in a.count == b.count && memcmp(a.baseAddress, b.baseAddress, a.count) == 0 }
            }
            #expect(same, "RAW 9 pixels changed at tile \(tile), strips \(strips)")
        }
    }

    private static let uncompressed = sample.deletingLastPathComponent()
        .appendingPathComponent("ILCE-7M4_DSC06673_FullFrame-Raw-Uncompressed.ARW")

    private static let compressed = sample.deletingLastPathComponent()
        .appendingPathComponent("ILCE-7M4_DSC06677_FullFrame-Raw-Compressed.ARW")

    @Test(.enabled(if: [AppleRawDecoderTests.uncompressed, AppleRawDecoderTests.sample, AppleRawDecoderTests.compressed]
        .allSatisfy { FileManager.default.fileExists(atPath: $0.path) }))
    func raw9PreviewUsesTheSameSensorSizeAsTheDefaultDecoder() throws {
        let gpu = try GPU()
        let decoder = AppleRawDecoder(gpu: gpu, contextPerDecode: true)
        var options = DecodeOptions()
        options.appleDecoder = .learned
        options.maxLongSide = 960
        options.lensCorrection = false
        for url in [Self.uncompressed, Self.sample, Self.compressed] {
            let filter = try #require(CIRAWFilter(imageURL: url))
            let orientation = filter.orientation
            filter.orientation = .up
            let native = filter.nativeSize
            let learned = try #require(CIRAWFilter(imageURL: url))
            learned.orientation = .up
            try #require(AppleRawDecoder.offers(.learned, learned))
            learned.decoderVersion = AppleDecoderVersion.learned.coreImage
            #expect(learned.nativeSize == native)

            let reference = AppleRawDecoder.configure(filter, options: options, iso: AppleRawDecoder.isoSpeed(of: filter),
                                                       layout: try ARWLayout.read(from: url))
            let image = try #require(filter.outputImage)
            let preview = try decoder.decode(url, options: options)
            #expect(preview.pins == reference.pins)
            #expect(preview.readback == reference.readback)
            #expect(max(preview.width, preview.height) == 960)
            try expectPreview(preview, matching: image.oriented(orientation), gpu: gpu, context: gpu.makeLearnedContext())
        }
    }

    @Test(.enabled(if: [AppleRawDecoderTests.uncompressed, AppleRawDecoderTests.compressed].allSatisfy {
        FileManager.default.fileExists(atPath: $0.path)
    }))
    func raw8RecoversClippedSkyWithoutMagenta() throws {
        let decoder = AppleRawDecoder(gpu: try GPU())
        var options = DecodeOptions()
        options.lensCorrection = false
        for (file, left, top) in [(Self.uncompressed, 5546, 90), (Self.compressed, 616, 10)] {
            let frame = try decoder.decode(file, options: options)
            let side = 8
            try #require(frame.width >= left + side && frame.height >= top + side)
            let patch = MTLRegionMake2D(left, frame.height - top - side, side, side)
            var pixels = [Float16](repeating: 0, count: side * side * 4)
            pixels.withUnsafeMutableBytes {
                frame.texture.getBytes($0.baseAddress!, bytesPerRow: side * 8, from: patch, mipmapLevel: 0)
            }
            var rgb = SIMD3<Float>.zero
            for i in stride(from: 0, to: pixels.count, by: 4) {
                rgb += SIMD3(Float(pixels[i]), Float(pixels[i + 1]), Float(pixels[i + 2]))
            }
            rgb /= Float(side * side)
            #expect(rgb.min() > 2, "recovered sky should retain scene-linear headroom: \(file.lastPathComponent) \(rgb)")
            #expect(rgb.max() - rgb.min() < 0.05 * rgb.max(), "clipped sky should be near-neutral: \(file.lastPathComponent) \(rgb)")
        }
    }

    private static var raw9Samples: [URL] { [uncompressed, sample, compressed].filter { FileManager.default.fileExists(atPath: $0.path) } }

    /// What a removal's input is decoded with (`FilmPreviews.removalInput`).
    private static func removalOptions(learnedTile: Int = 1024) -> DecodeOptions {
        var options = DecodeOptions()
        options.appleDecoder = .learned
        options.tileSize = 768
        options.learnedTileSize = learnedTile
        options.lensCorrection = false
        return options
    }

    /// The box's rows of a texture that holds the whole frame, or of the box's own.
    private static func bits(_ texture: MTLTexture, x: Int, row: Int, width: Int, height: Int) -> [UInt64] {
        var out = [UInt64](repeating: 0, count: width * height)
        out.withUnsafeMutableBytes {
            texture.getBytes($0.baseAddress!, bytesPerRow: width * 8, from: MTLRegionMake2D(x, row, width, height), mipmapLevel: 0)
        }
        return out
    }

    private static func differing(_ alone: DecodedBox, from whole: LinearFrame) -> Int {
        let box = alone.box
        guard alone.texture.width == box.width, alone.texture.height == box.height,
              whole.texture.width == whole.width, whole.texture.height == whole.height,
              box.x + box.width <= whole.width, box.y + box.height <= whole.height else { return -1 }
        let a = bits(alone.texture, x: 0, row: 0, width: box.width, height: box.height)
        let b = bits(whole.texture, x: box.x, row: whole.height - box.y - box.height, width: box.width, height: box.height)
        return a == b ? 0 : zip(a, b).reduce(0) { $0 + ($1.0 == $1.1 ? 0 : 1) }
    }

    /// The decode's corners and edges, odd places and sizes, its square tiles' corners, and the least and the most a removal cuts.
    /// Its strips are some 200 pixels wide, so every box but the smallest crosses their seams.
    private static func boxes(width: Int, height: Int) throws -> [RemovalPatch.Box] {
        func box(_ x: Int, _ y: Int, _ w: Int, _ h: Int) throws -> RemovalPatch.Box { try RemovalPatch.Box(x: x, y: y, width: w, height: h) }
        func cropped(_ x0: Int, _ y0: Int, _ x1: Int, _ y1: Int) throws -> RemovalPatch.Box {
            try RemovalPipeline.cropBox(around: .init(x0: x0, y0: y0, x1: x1, y1: y1), frameWidth: width, frameHeight: height)
        }
        return [
            try box(0, 0, 640, 640), try box(width - 640, 0, 640, 640), try box(0, height - 640, 640, 640), try box(width - 640, height - 640, 640, 640),
            try box(width / 2 - 351, 0, 703, 517), try box(width / 2 - 351, height - 517, 703, 517),
            try box(0, height / 2 - 259, 517, 519), try box(width - 517, height / 2 - 259, 517, 519),
            try box(1001, 777, 641, 899), try box(2047, 1023, 3, 3), try box(1313, 2121, 1, 1), try box(width - 1, height - 1, 1, 1),
            try box(704, height - 1344, 640, 640), try box(1536, 512, 1344, 1344),
            try cropped(2500, 1900, 2500, 1900), try cropped(900, 1000, 2600, 2200), try cropped(0, 0, width - 1, height - 1),
        ]
    }

    @Test(.enabled(if: !AppleRawDecoderTests.raw9Samples.isEmpty))
    func aBoxDecodedAloneIsTheWholeRAW9DecodesBits() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("argent-box-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        var files = Self.raw9Samples.map { ($0, CGImagePropertyOrientation.up) }
        // No sample is a portrait, so one is turned by its Exif tag, each way a camera is held.
        for orientation in [CGImagePropertyOrientation.left, .right] {
            let turned = folder.appendingPathComponent("turned-\(orientation.rawValue).ARW")
            try copyRaw(files[0].0, to: turned, orientation: orientation)
            files.append((turned, orientation))
        }
        let gpu = try GPU(maxIdlePoolBytes: 0), decoder = AppleRawDecoder(gpu: gpu, contextPerDecode: true)
        for (url, orientation) in files {
            try autoreleasepool {
                let whole = try decoder.decode(url, options: Self.removalOptions())
                let size = orientation == .up ? (7008, 4672) : (4672, 7008)
                try #require(whole.width == size.0 && whole.height == size.1, "\(url.lastPathComponent)")
                for box in try Self.boxes(width: whole.width, height: whole.height) {
                    let alone: DecodedBox = try decoder.decode(url, options: Self.removalOptions(), box: box, stopped: { false })
                    #expect(Self.differing(alone, from: whole) == 0, "\(url.lastPathComponent) \(box)")
                    #expect(alone.box == box && alone.pins == whole.pins && alone.decoderVersion == whole.decoderVersion)
                    #expect(alone.frameWidth == whole.width && alone.frameHeight == whole.height)
                }
                let box = try RemovalPatch.Box(x: 1001, y: 777, width: 1501, height: 1203)
                let larger: DecodedBox = try decoder.decode(url, options: Self.removalOptions(learnedTile: 2048), box: box, stopped: { false })
                #expect(Self.differing(larger, from: whole) == 0 && larger.pins.tileSize == 2048, "\(url.lastPathComponent) in 2048-pixel tiles")
            }
        }
    }

    @Test(.enabled(if: AppleRawDecoderTests.hasSample))
    func onlyAFullSizeRAW9BoxInsideTheFrameIsDecodedAloneAndItStopsBetweenTiles() throws {
        let decoder = AppleRawDecoder(gpu: try GPU(), contextPerDecode: true), box = try RemovalPatch.Box(x: 700, y: 900, width: 2100, height: 1300)
        func decode(_ box: RemovalPatch.Box, _ change: (inout DecodeOptions) -> Void = { _ in }, stopped: () -> Bool = { false }) throws -> DecodedBox {
            var options = Self.removalOptions()
            change(&options)
            return try decoder.decode(Self.sample, options: options, box: box, stopped: stopped)
        }
        let alone = RemovalError.invalid("a box is decoded alone from RAW 9 at full size")
        #expect(throws: alone) { try decode(box) { $0.appleDecoder = .classic } }
        #expect(throws: alone) { try decode(box) { $0.scale = 0.5 } }
        #expect(throws: alone) { try decode(box) { $0.lensCorrection = true } }
        for outside in [try RemovalPatch.Box(x: 6500, y: 0, width: 509, height: 640), try RemovalPatch.Box(x: 0, y: 4033, width: 640, height: 640),
                        try RemovalPatch.Box(x: 9000, y: 9000, width: 640, height: 640)] {
            #expect(throws: RemovalError.invalid("a removal's input lies inside the frame")) { try decode(outside) }
        }
        var checks = 0
        do {
            _ = try decode(box, stopped: { checks += 1; return checks == 2 })
            Issue.record("a stopped box was decoded")
        } catch DecodeError.stopped(let url) { #expect(url == Self.sample && checks == 2) }
    }

    /// A removal's box is decoded while the frame view and the sheet decode, each in a context of its own. `raw9DecodesAtOnce…` says
    /// what a RAW 9 decode outside Core Image's tasks came to.
    @Test(.enabled(if: AppleRawDecoderTests.hasSample))
    func boxesDecodedBesideOtherRAW9DecodesAreEachTheWholeDecodesBits() throws {
        final class Lanes: @unchecked Sendable {
            let decoder: AppleRawDecoder, whole: LinearFrame, wholeBits: [UInt64], preview: LinearFrame, previewBits: [UInt64], previewOptions: DecodeOptions
            private let lock = NSLock()
            private var mismatches: [String] = [], working = 2, decoded = 0
            var differing: [String] { lock.withLock { mismatches } }
            var beside: Int { lock.withLock { decoded } }
            private var boxesLeft: Bool { lock.withLock { working > 0 } }
            init() throws {
                decoder = AppleRawDecoder(gpu: try GPU(), contextPerDecode: true)
                whole = try decoder.decode(AppleRawDecoderTests.sample, options: AppleRawDecoderTests.removalOptions())
                var options = DecodeOptions()
                options.appleDecoder = .learned
                options.maxLongSide = 960
                previewOptions = options
                preview = try decoder.decode(AppleRawDecoderTests.sample, options: options)
                try #require(whole.width == 7008 && whole.height == 4672 && preview.width == 960 && preview.height == 640)
                wholeBits = try #require(Self.bits(whole))
                previewBits = try #require(Self.bits(preview))
                for bits in [wholeBits, previewBits] { try #require(bits.contains { $0 != bits[0] }, "a decode made nothing to compare") }
            }
            /// Nil where the texture is not the frame's size: a read past its edge is no answer.
            private static func bits(_ frame: LinearFrame) -> [UInt64]? {
                guard frame.texture.width == frame.width, frame.texture.height == frame.height else { return nil }
                return AppleRawDecoderTests.bits(frame.texture, x: 0, row: 0, width: frame.width, height: frame.height)
            }
            private func differs(_ what: String) { lock.withLock { mismatches.append(what) } }
            func boxes(lane: Int) {
                defer { lock.withLock { working -= 1 } }
                for round in 0..<30 {
                    autoreleasepool {
                        let side = 512 + 64 * (round % 9)
                        guard let box = try? RemovalPatch.Box(x: (round * 977 + lane * 211) % (7008 - side), y: (round * 613 + lane * 97) % (4672 - side),
                                                              width: side, height: side),
                              let alone: DecodedBox = try? decoder.decode(AppleRawDecoderTests.sample, options: AppleRawDecoderTests.removalOptions(),
                                                                          box: box, stopped: { false }) else { return differs("box \(round) failed") }
                        let count = AppleRawDecoderTests.differing(alone, from: whole)
                        if count != 0 { differs("lane \(lane) \(box): \(count) pixels") }
                    }
                }
            }
            func others(whole full: Bool) {
                // Once at least, however late a busy machine starts it.
                repeat {
                    autoreleasepool {
                        let options = full ? AppleRawDecoderTests.removalOptions() : previewOptions
                        guard let made = try? decoder.decode(AppleRawDecoderTests.sample, options: options) else { return differs("a decode failed") }
                        lock.withLock { decoded += 1 }
                        let serial = full ? whole : preview
                        guard made.width == serial.width, made.height == serial.height, let bits = Self.bits(made) else { return differs("a decode's size") }
                        if bits != (full ? wholeBits : previewBits) { differs(full ? "a whole decode" : "a preview") }
                    }
                } while boxesLeft
            }
        }
        let lanes = try Lanes()
        DispatchQueue.concurrentPerform(iterations: 4) { if $0 < 2 { lanes.boxes(lane: $0) } else { lanes.others(whole: $0 == 2) } }
        #expect(lanes.differing.isEmpty, "\(lanes.differing)")
        #expect(lanes.beside > 1)
    }

    /// RAW 9 decodes made two at once through one GPU, each in a Core Image context of its own as the
    /// previews make them, are each a lone decode's bits. Rendered into command buffers of the GPU's one
    /// queue, such decodes came back with a tile of RAW 9's network black or garbled: on the uncompressed
    /// sample at 960 pixels, 37 of 40 in five processes, and none alone or through Core Image's own tasks
    /// (measured 2026-10-29, docs/decoder.md section 18).
    @Test(.enabled(if: AppleRawDecoderTests.hasSample))
    func raw9DecodesAtOnceAreEachALoneDecode() throws {
        final class Lanes: @unchecked Sendable {
            let decoder: AppleRawDecoder
            let options: DecodeOptions
            let files: [URL]
            let lone: [[UInt16]]
            private let lock = NSLock()
            private var mismatches: [String] = []
            var differing: [String] { lock.withLock { mismatches } }
            init(decoder: AppleRawDecoder, options: DecodeOptions, files: [URL]) throws {
                self.decoder = decoder
                self.options = options
                self.files = files
                lone = try files.map { try Self.bits(decoder, $0, options) }
            }
            static func bits(_ decoder: AppleRawDecoder, _ url: URL, _ options: DecodeOptions) throws -> [UInt16] {
                try autoreleasepool { ExposureAnalyzer.pixels(of: try decoder.decode(url, options: options).texture).map(\.bitPattern) }
            }
            func run(lane: Int, rounds: Int) {
                for round in 0..<rounds {
                    for (index, url) in files.enumerated() {
                        let bits = (try? Self.bits(decoder, url, options)) ?? []
                        if bits != lone[index] { lock.withLock { mismatches.append("lane \(lane) round \(round) \(url.lastPathComponent)") } }
                    }
                }
            }
        }
        var options = DecodeOptions()
        options.maxLongSide = 960
        options.appleDecoder = .learned
        let lanes = try Lanes(decoder: AppleRawDecoder(gpu: try GPU(), contextPerDecode: true), options: options,
                              files: [Self.uncompressed, Self.sample])
        #expect(lanes.lone.allSatisfy { $0.count == 960 * 640 * 4 })
        DispatchQueue.concurrentPerform(iterations: 2) { lanes.run(lane: $0, rounds: 3) }
        #expect(lanes.differing.isEmpty, "\(lanes.differing)")
    }
}

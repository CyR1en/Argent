import Foundation
import Metal
import simd
import Testing
@testable import ArgentCore
@testable import ArgentRoll

/// Gate G2 of docs/bracket-merge-plan.md section 6 on `BracketSynth`'s brackets of the CC0 uncompressed sample,
/// where `scripts/fetch-samples.sh` has fetched it, decoded by the app's default decoder at 2048 pixels as a
/// merge fits them: a member shifted by whole Bayer periods is found within a quarter pixel, an unshifted one is
/// exact identity, and two different pictures, or headers that lie by a stop, are refused.
@Suite(.serialized, .syntheticRaws) struct BracketRegistrationTests {
    static var hasSample: Bool { FileManager.default.fileExists(atPath: SyntheticRaw.base.path) }

    static func decode(_ urls: [URL], gpu: GPU) throws -> [LinearFrame] {
        let decoder = ChosenDecoder(gpu: gpu, choices: DecoderChoices(route: .raw9))
        var options = DecodeOptions()
        options.maxLongSide = 2048
        options.lensCorrection = false
        return try urls.map { try decoder.decode($0, options: options) }
    }

    /// Where the fit sends a base pixel, in pixels at the fitted size.
    static func apply(_ fit: BracketRegistration.Fit, _ p: SIMD2<Double>, width: Int, height: Int) -> SIMD2<Double> {
        let m = fit.toMember, n = SIMD2((p.x + 0.5) / Double(width), (p.y + 0.5) / Double(height))
        let z = m[6] * n.x + m[7] * n.y + m[8]
        let q = SIMD2(m[0] * n.x + m[1] * n.y + m[2], m[3] * n.x + m[4] * n.y + m[5]) / z
        return SIMD2(q.x * Double(width) - 0.5, q.y * Double(height) - 0.5)
    }

    @Test(.enabled(if: hasSample))
    func aBracketRegisters() throws {
        let folder = SyntheticRaw.folder.appendingPathComponent("registration")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        // Three periods right and two down on the sensor: six and four sensor pixels.
        let shift = SIMD2(3, 2)
        let members = [
            BracketSynth.Member(stops: -1),
            BracketSynth.Member(stops: 0, secondsAfterFirst: 0.3),
            BracketSynth.Member(stops: 1, shift: shift, secondsAfterFirst: 0.6),
        ]
        let urls = try BracketSynth.write(from: SyntheticRaw.base, into: folder, members: members,
                                          noise: .modelled(seed: 5), firstNumber: 201)
        let gpu = try GPU()
        let frames = try Self.decode(urls, gpu: gpu)
        let base = frames[1], width = base.width, height = base.height

        let still = try BracketRegistration.fit(member: frames[0], to: base, headerStops: -1)
        #expect(still.isIdentity)
        #expect(still.toMember == BracketMerge.Member.identity)
        #expect(abs(still.measuredStops + 1) < 0.05, "\(still.measuredStops)")

        let moved = try BracketRegistration.fit(member: frames[2], to: base, headerStops: 1)
        #expect(!moved.isIdentity)
        #expect(abs(moved.measuredStops - 1) < 0.05, "\(moved.measuredStops)")
        // The member's picture moved right and down on the sensor; the texture's first row is the picture's bottom.
        let expected = SIMD2(2 * Double(shift.x), -2 * Double(shift.y)) * Double(base.scale)
        let points = [SIMD2<Double>(0, 0), SIMD2(Double(width - 1), 0), SIMD2(0, Double(height - 1)),
                      SIMD2(Double(width - 1), Double(height - 1)), SIMD2(Double(width) / 2, Double(height) / 2)]
        for p in points {
            let found = Self.apply(moved, p, width: width, height: height) - p
            #expect(simd_distance(found, expected) <= 0.25, "at \(p): \(found) against \(expected)")
        }
        #expect(moved.residual < 0.25, "residual \(moved.residual)")
        print("G2 at \(width) by \(height): shift \(expected) found \(Self.apply(moved, points[4], width: width, height: height) - points[4]), residual \(moved.residual), measured \(moved.measuredStops) and \(still.measuredStops)")

        // Headers that say the darker member is the base's exposure.
        #expect {
            _ = try BracketRegistration.fit(member: frames[0], to: base, headerStops: 0)
        } throws: { error in
            guard case .exposureDisagrees(let header, let measured) = error as? BracketRegistration.Failure else { return false }
            return header == 0 && abs(measured + 1) < 0.05
        }
    }

    /// The base against itself turned upside down: no one homography a hand-held bracket can make.
    @Test(.enabled(if: hasSample))
    func twoPicturesAreRefused() throws {
        let gpu = try GPU()
        let base = try Self.decode([SyntheticRaw.base], gpu: gpu)[0]
        let pixels = ExposureAnalyzer.pixels(of: base.texture)
        let row = base.width * 4
        var flipped = [Float16](repeating: 0, count: pixels.count)
        for y in 0..<base.height {
            flipped[(y * row)..<((y + 1) * row)] = pixels[((base.height - 1 - y) * row)..<((base.height - y) * row)]
        }
        let texture = try gpu.makeTexture(width: base.width, height: base.height)
        flipped.withUnsafeBytes {
            texture.replace(region: MTLRegionMake2D(0, 0, base.width, base.height), mipmapLevel: 0,
                            withBytes: $0.baseAddress!, bytesPerRow: row * 2)
        }
        let other = LinearFrame(image: PooledTexture(unpooled: texture), decoderVersion: base.decoderVersion, scale: base.scale,
                                pins: base.pins)
        #expect(throws: BracketRegistration.Failure.differentScene) {
            _ = try BracketRegistration.fit(member: other, to: base, headerStops: 0)
        }
    }

    /// `clipLevel(of:iso:model:)` matches `BodyProfile.clip(for:iso:)`: scaled down by 100/ISO below ISO 100 and
    /// unscaled from ISO 100 upward, per mode and body profile.
    @Test func clipLevelScalesBelowISO100() throws {
        let gpu = try GPU()
        let texture = try gpu.makeTexture(width: 4, height: 4)
        let uncompressed = LinearFrame(image: PooledTexture(unpooled: texture), decoderVersion: "test", scale: 1)
        let baseClip = try #require(BodyProfile.a7IV.modes.first { $0.name == "uncompressed" }?.clip)
        #expect(abs(BracketRegistration.clipLevel(of: uncompressed, iso: nil, model: BodyProfile.a7IV.model) - baseClip) < 1e-6)
        #expect(abs(BracketRegistration.clipLevel(of: uncompressed, iso: 100, model: BodyProfile.a7IV.model) - baseClip) < 1e-6)
        #expect(abs(BracketRegistration.clipLevel(of: uncompressed, iso: 400, model: BodyProfile.a7IV.model) - baseClip) < 1e-6)
        #expect(abs(BracketRegistration.clipLevel(of: uncompressed, iso: 50, model: BodyProfile.a7IV.model) - baseClip * 0.5) < 1e-6)

        let pins = DecodePins(version: DecodePins.currentVersion, decoderVersion: "test", baselineExposure: 0,
                              shadowBias: 0, sharpness: 0, boost: 0, boostShadow: 0, gamutMapping: false,
                              highlightRecovery: true, extendedDynamicRange: 0,
                              neutralChromaticity: .init(x: 0.33, y: 0.33), moireReduction: nil, contrast: 0,
                              detail: nil, anchorDecodedMidTone: ExposureAnchor.decodedMidTone, anchorVersion: "test",
                              exposureGainStops: ExposureAnchor.gainStops(), luminanceNoiseReduction: 0,
                              colorNoiseReduction: nil, lensCorrection: false, scale: 1, draftMode: false,
                              rawMode: "lossless M")
        let medium = LinearFrame(image: PooledTexture(unpooled: texture), decoderVersion: "test", scale: 1, pins: pins)
        let mediumClip = try #require(BodyProfile.a7IV.modes.first { $0.name == "lossless M" }?.clip)
        #expect(abs(BracketRegistration.clipLevel(of: medium, iso: 100, model: BodyProfile.a7IV.model) - mediumClip) < 1e-6)
        #expect(abs(BracketRegistration.clipLevel(of: medium, iso: 50, model: BodyProfile.a7IV.model) - mediumClip * 0.5) < 1e-6)
    }
}

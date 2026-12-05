import CoreGraphics
import Foundation
import Metal
import Testing
@testable import ArgentCore

/// The header arithmetic, on no file.
@Suite struct BracketSynthHeaderTests {
    typealias Header = BracketSynth.Header

    @Test func wholeStopsKeepTheShuttersFraction() {
        #expect(Header.exposureTime((1, 50), stops: 2) == (2, 25))
        #expect(Header.exposureTime((1, 50), stops: -3) == (1, 400))
        #expect(Header.exposureTime((1, 50), stops: 0) == (1, 50))
        let third = Header.exposureTime((1, 50), stops: 1.0 / 3)
        #expect(abs(Double(third.numerator) / Double(third.denominator) - 0.02 * exp2(1.0 / 3)) < 1e-9)
    }

    @Test func compensationStaysOnTheSamplesDenominatorWhenItCan() {
        #expect(Header.compensation((0, 10), plus: -2) == (-20, 10))
        #expect(Header.compensation((0, 10), plus: 0.7) == (7, 10))
        #expect(Header.compensation((0, 10), plus: 1.0 / 3) == (10, 30))
    }

    @Test func aStampCarriesItsFractionIntoTheNextSecond() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let date = calendar.date(from: DateComponents(year: 2023, month: 10, day: 19, hour: 16, minute: 12, second: 37))!
        let stamp = Header.stamp(date.addingTimeInterval(0.961 + 0.3), digits: 3)
        #expect(stamp.date == "2023:10:19 16:12:38")
        #expect(stamp.subseconds == "261")
    }

    @Test func anEvenBracketSpansItsStops() {
        #expect(BracketSynth.evenly(count: 5, span: 2).map(\.stops) == [-2, -1, 0, 1, 2])
        #expect(BracketSynth.evenly(count: 3, span: 1, secondsApart: 0.5).map(\.secondsAfterFirst) == [0, 0.5, 1])
        #expect(BracketSynth.fileName(number: 4101) == "DSC04101.ARW")
    }
}

/// Brackets written from the CC0 uncompressed sample, where `scripts/fetch-samples.sh` has fetched it:
/// the headers read back as a bracket, the mosaic is the sample's scaled and shifted, and both the app's
/// default decoder and the in-house one open the members (gate G0, docs/bracket-merge-plan.md section 6).
@Suite(.serialized) struct BracketSynthTests {
    static let sample = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("samples/ILCE-7M4_DSC06673_FullFrame-Raw-Uncompressed.ARW")
    static var hasSample: Bool { FileManager.default.fileExists(atPath: sample.path) }

    static func folder() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("argent-bracket-synth-\(UUID().uuidString)")
    }

    static func mosaic(_ url: URL) throws -> (raw: SonyUncompressedRaw, samples: [UInt16]) {
        let raw = try SonyUncompressedRaw.read(from: url)
        let data = try Data(contentsOf: url)
        var samples = [UInt16](repeating: 0, count: raw.width * raw.height)
        try data.withUnsafeBytes { bytes in try samples.withUnsafeMutableBytes { try raw.unpack(bytes, into: $0.baseAddress!) } }
        return (raw, samples)
    }

    @Test(.enabled(if: hasSample))
    func aBracketReadsAsOne() throws {
        let folder = Self.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let members = [
            BracketSynth.Member(stops: -1),
            BracketSynth.Member(stops: 0, shift: SIMD2(1, 0), secondsAfterFirst: 0.3),
            BracketSynth.Member(stops: 1, secondsAfterFirst: 0.6),
        ]
        let urls = try BracketSynth.write(from: Self.sample, into: folder, members: members, noise: .scaled, firstNumber: 4101)
        #expect(urls.map(\.lastPathComponent) == ["DSC04101.ARW", "DSC04102.ARW", "DSC04103.ARW"])

        let original = try ARWFrameInfo.read(from: Self.sample)
        let infos = try urls.map(ARWFrameInfo.read)
        #expect(infos.map(\.exposureTime) == [0.01, 0.02, 0.04])
        #expect(infos.map(\.exposureBias) == [-1, 0, 1])
        #expect(infos.allSatisfy { $0.iso == original.iso && $0.fNumber == original.fNumber && $0.model == original.model })
        let start = try #require(original.captureDate)
        for (info, member) in zip(infos, members) {
            let date = try #require(info.captureDate)
            #expect(abs(date.timeIntervalSince(start) - member.secondsAfterFirst) < 0.0011)
        }
        // Each embedded picture was given the member's light: the darker member's preview is darker.
        let previews = try urls.map { url -> Double in
            let info = try ARWFrameInfo.read(from: url)
            let range = try #require(info.preview)
            let image = try EmbeddedJPEG.image(at: range, in: url, maxPixelSize: 64, orientation: .up)
            let context = try #require(CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
                                                 bytesPerRow: image.width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                                 bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            let bytes = context.data!.assumingMemoryBound(to: UInt8.self)
            return (0..<(image.width * image.height)).reduce(0.0) { $0 + Double(bytes[4 * $1 + 1]) } / Double(image.width * image.height)
        }
        #expect(previews[0] < previews[1] && previews[1] < previews[2])

        // The mosaic: scaled about black, clipped at white, and the middle member moved one period right.
        let source = try Self.mosaic(Self.sample), darker = try Self.mosaic(urls[0]), shifted = try Self.mosaic(urls[1])
        let width = source.raw.width, black = Double(source.raw.blackLevels[0])
        var largest = 0.0
        for i in stride(from: 1_000_000, to: source.samples.count, by: 9973) {
            let expected = black + (Double(source.samples[i]) - black) / 2
            largest = max(largest, abs(Double(darker.samples[i]) - expected))
            let (x, y) = (i % width, i / width)
            if x >= 2 { #expect(shifted.samples[y * width + x] == source.samples[y * width + x - 2]) }
        }
        #expect(largest <= 0.5)

        // Both decoders open every member, and a stop more exposure decodes a stop brighter, pixel for
        // pixel over the mid-tones. The default decoder is the app's route, RAW 9 for this mode. The middle
        // member's shift is 0.1 pixel at this size.
        let gpu = try GPU()
        let decoders: [(String, RawDecoder)] = [
            ("default", ChosenDecoder(gpu: gpu, choices: DecoderChoices(route: .raw9))),
            ("in-house", try InHouseDecoder(gpu: gpu)),
        ]
        var options = DecodeOptions()
        options.maxLongSide = 384
        options.lensCorrection = false
        for (name, decoder) in decoders {
            let pixels = try urls.map { ExposureAnalyzer.pixels(of: try decoder.decode($0, options: options).texture) }
            #expect(Set(pixels.map(\.count)).count == 1, "\(name)")
            for pair in [(0, 1), (1, 2)] {
                var logs: [Double] = []
                for i in stride(from: 0, to: pixels[0].count, by: 4) {
                    func y(_ p: [Float16]) -> Double { 0.2627 * Double(p[i]) + 0.6780 * Double(p[i + 1]) + 0.0593 * Double(p[i + 2]) }
                    let a = y(pixels[pair.0]), b = y(pixels[pair.1])
                    if a > 0.02, b < 0.6 { logs.append(log2(b / a)) }
                }
                let median = logs.sorted()[logs.count / 2]
                #expect(abs(median - 1) < 0.05, "\(name) \(pair): \(median) stops over \(logs.count) pixels")
            }
        }
    }

    /// Modelled noise comes from its seed alone, and has the variance the model gives: on a flat
    /// mosaic of a few hundred samples, no file.
    @Test func modelledNoiseRepeatsItsSeed() throws {
        let width = 64, height = 48, level: UInt16 = 2512
        let raw = SonyUncompressedRaw(width: width, height: height, stripOffsets: [0], stripByteCounts: [width * height * 2],
                                      cfa: [0, 1, 1, 2], blackLevels: [512, 512, 512, 512], whiteLevel: 16383,
                                      cropOrigin: .init(x: 0, y: 0), cropSize: .init(width: width, height: height),
                                      validSize: .init(width: width, height: height))
        let flat = [UInt16](repeating: level, count: width * height)
        let sensor = try #require(BodyProfile.a7IV.noise).sensorNoise(iso: 250)
        func exposed(_ seed: UInt64) -> [UInt16] {
            BracketSynth.expose(flat, raw: raw, member: .init(stops: -1), noise: .modelled(seed: seed), index: 0, sensor: sensor)
        }
        let a = exposed(3)
        #expect(a == exposed(3))
        #expect(a != exposed(4))
        let values = a.map { Double($0) - 512 }
        let mean = values.reduce(0, +) / Double(values.count)
        let variance = values.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / Double(values.count - 1)
        // 1000 DN, half the flat's 2000: the model's variance there, within the spread of 3072 samples.
        #expect(abs(mean - 1000) < 2)
        #expect(abs(variance / sensor.variance(at: 1000) - 1) < 0.1, "variance \(variance) against \(sensor.variance(at: 1000))")
        // The scaled noise is the sample's, exactly halved.
        let scaled = BracketSynth.expose(flat, raw: raw, member: .init(stops: -1), noise: .scaled, index: 0, sensor: sensor)
        #expect(scaled.allSatisfy { $0 == 1512 })
    }
}

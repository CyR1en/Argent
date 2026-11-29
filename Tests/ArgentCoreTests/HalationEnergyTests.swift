import Foundation
import Metal
import Testing
@testable import ArgentCore

@Suite struct HalationEnergyTests {
    private let halation = Stock.Halation(strength: 0.015, greenShare: 0.25, radiusMicrometres: 180)
    private let threshold = 0.18 * exp2(Double(HalationField.thresholdStops))

    private func frame(_ gpu: GPU, width: Int, height: Int, background: Float16 = 0,
                       highlight: (x: Int, y: Int, value: Float16)? = nil) throws -> LinearFrame {
        let image = try gpu.texturePool.acquire(width: width, height: height)
        var pixels = [Float16](repeating: background, count: width * height * 4)
        for i in stride(from: 3, to: pixels.count, by: 4) { pixels[i] = 1 }
        if let highlight {
            let i = (highlight.y * width + highlight.x) * 4
            for channel in 0..<3 { pixels[i + channel] = highlight.value }
        }
        pixels.withUnsafeBytes {
            image.texture.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0,
                                  withBytes: $0.baseAddress!, bytesPerRow: width * 8)
        }
        return LinearFrame(image: image, decoderVersion: "test", scale: 1)
    }

    @Test func equalPointHighlightsReturnEqualEnergyAtFractionalReduction() throws {
        let gpu = try GPU()
        let field = try HalationField(gpu: gpu)
        let width = 1504, height = 1003
        let value: Float16 = 1024
        let expected = (Double(value) - threshold) * Double(halation.strength)
        // The old reduction put these pixels in blocks of one and four pixels, respectively.
        for (x, y) in [(1000, 665), (500, 334)] {
            let input = try frame(gpu, width: width, height: height, highlight: (x, y, value))
            let output = try field.field(for: input, exposureStops: 0, halation: halation)
            let pixels = ExposureAnalyzer.pixels(of: output.texture)
            let totalRed = stride(from: 0, to: pixels.count, by: 4).reduce(0.0) { $0 + Double(pixels[$1]) }
            let energy = totalRed * Double(width * height) / Double(output.width * output.height)
            print("MEASURE point at (\(x), \(y)): red halo energy \(energy), expected \(expected)")
            #expect(abs(energy / expected - 1) < 0.01)
        }
    }

    @Test func uniformFieldKeepsItsStrengthAtFractionalReduction() throws {
        let gpu = try GPU()
        let field = try HalationField(gpu: gpu)
        let value: Float16 = 4
        let input = try frame(gpu, width: 1504, height: 1003, background: value)
        let output = try field.field(for: input, exposureStops: 0, halation: halation)
        let pixels = ExposureAnalyzer.pixels(of: output.texture)
        // Measure in the interior, beyond the reach of the blur's zero padding.
        var red = 0.0
        for y in output.height / 2 - 64..<output.height / 2 + 64 {
            for x in output.width / 2 - 64..<output.width / 2 + 64 {
                red += Double(pixels[(y * output.width + x) * 4])
            }
        }
        red /= 128 * 128
        let expected = (Double(value) - threshold) * Double(halation.strength)
        print("MEASURE uniform field: mean red halo \(red), expected \(expected)")
        #expect(abs(red / expected - 1) < 0.01)
    }

    @Test func positiveRatingKeepsBrightIdentityHaloFiniteAndProportional() throws {
        let gpu = try GPU()
        let field = try HalationField(gpu: gpu)
        let value: Float16 = 40000
        let input = try frame(gpu, width: 64, height: 64, background: value)
        let output = try field.field(for: input, exposureStops: 1, halation: halation)
        let pixels = ExposureAnalyzer.pixels(of: output.texture)
        let red = Double(pixels[(32 * 64 + 32) * 4])
        let expected = (Double(value) - threshold / 2) * Double(halation.strength)
        print("MEASURE bright identity at +1 stop: center red halo \(red), expected \(expected)")
        #expect(pixels.allSatisfy { $0.isFinite })
        #expect(abs(red / expected - 1) < 0.01)
    }
}

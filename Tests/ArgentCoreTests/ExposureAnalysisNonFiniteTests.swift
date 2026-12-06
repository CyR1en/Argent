import Foundation
import Testing
import ArgentCore

@Suite struct ExposureAnalysisNonFiniteTests {
    private func frame(_ width: Int, _ height: Int, rgb: (Int, Int) -> SIMD3<Float16>) -> [Float16] {
        var pixels = [Float16](repeating: 1, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let v = rgb(x, y), i = (y * width + x) * 4
                pixels[i] = v.x; pixels[i + 1] = v.y; pixels[i + 2] = v.z
            }
        }
        return pixels
    }

    @Test(arguments: [ExposureAnalyzer.Sampling.cells, .points])
    func emptyCellsDoNotCountAsBlack(sampling: ExposureAnalyzer.Sampling) {
        let width = 480, height = 320
        let pixels = frame(width, height) { x, y in
            let dx = (Float(x / 2) - 119.5) / 119.5, dy = (Float(y / 2) - 79.5) / 79.5
            return dx * dx + dy * dy < 4.0 / 9 ? SIMD3(.nan, .infinity, 0) : SIMD3(repeating: 0.18)
        }
        let analysis = ExposureAnalyzer.analyze(pixels: pixels, width: width, height: height, sampling: sampling)
        #expect(analysis.histogram[0] == 0)
        #expect(analysis.histogram.max() == 1)
        #expect(analysis.validWeight == 1)
        #expect(abs(analysis.meanStops) < 0.01)
    }

    @Test func theAllClippedFallbackUsesOnlyFiniteCells() {
        let pixels = frame(32, 24) { x, _ in x < 16 ? SIMD3(repeating: 4) : SIMD3(4, -.infinity, 4) }
        let analysis = ExposureAnalyzer.analyze(pixels: pixels, width: 32, height: 24)
        #expect(abs(analysis.meanStops - (2 - log2(Float(0.18)))) < 0.001)
        #expect(analysis.validWeight == 0)
        #expect(analysis.histogram[0] == 0)
        #expect(analysis.histogram.max() == 1)
    }

    @Test func aFrameWithoutFiniteSamplesHasNoHistogram() {
        let pixels = frame(16, 16) { _, _ in SIMD3(0.18, .nan, 0.18) }
        let analysis = ExposureAnalyzer.analyze(pixels: pixels, width: 16, height: 16)
        let black = ExposureAnalyzer.analyze(pixels: frame(16, 16) { _, _ in .zero }, width: 16, height: 16)
        #expect(analysis.meanStops == 0)
        #expect(analysis.validWeight == 0)
        #expect(analysis.histogram.isEmpty)
        #expect(analysis.histogramDistance(to: black) == nil)
        #expect(analysis.grayEstimate.isEmpty)
    }

    @Test(arguments: [true, false])
    func aTinyPositiveChannelStillGivesASavableGrayEstimate(useGamut: Bool) throws {
        let pixels = frame(960, 640) { x, y in
            let blue = x % 4 == 0 && y % 4 == 0 ? Float16.leastNonzeroMagnitude : 0
            return SIMD3(0.18, 0.18, blue)
        }
        let analysis = ExposureAnalyzer.analyze(pixels: pixels, width: 960, height: 640,
                                                grayGamut: useGamut ? .plausibleLight : nil)
        try #require(analysis.grayEstimate.count == 3)
        let blueStops = log2(Float(Float16.leastNonzeroMagnitude) / 16 / 0.18)
        #expect(abs(analysis.grayEstimate[0]) < 0.01)
        #expect(abs(analysis.grayEstimate[1]) < 0.01)
        #expect(abs(analysis.grayEstimate[2] - blueStops) < 0.001)
        let bytes = try JSONEncoder().encode(analysis)
        #expect(try JSONDecoder().decode(ExposureAnalysis.self, from: bytes) == analysis)
    }

    @Test func ordinaryFiniteMeasurementsKeepTheirBits() {
        let neutrals = frame(120, 80) { _, _ in SIMD3(repeating: 0.18) }
        let tones: [SIMD3<Float16>] = [
            .zero, SIMD3(0.04, 0.045, 0.05), SIMD3(0.2, 0.18, 0.16),
            SIMD3(0.09, 0.3, 0.06), SIMD3(0.82, 0.7, 0.65),
        ]
        let mixed = frame(480, 320) { x, y in
            if x % 2 == 0 && y % 2 == 0 && (x / 2 + y / 2) % 7 == 0 { return SIMD3(repeating: 8) }
            return tones[(x / 2 + 3 * (y / 2) + x % 2) % tones.count]
        }
        let outsideGamut = frame(24, 16) { _, _ in SIMD3(0.5, 0.25, 0.04) }
        let clipped = frame(24, 16) { _, _ in SIMD3(repeating: 4) }
        let analyses = [
            ExposureAnalyzer.analyze(pixels: neutrals, width: 120, height: 80),
            ExposureAnalyzer.analyze(pixels: mixed, width: 480, height: 320),
            ExposureAnalyzer.analyze(pixels: mixed, width: 480, height: 320, sampling: .points),
            ExposureAnalyzer.analyze(pixels: outsideGamut, width: 24, height: 16),
            ExposureAnalyzer.analyze(pixels: clipped, width: 24, height: 16),
            ExposureAnalyzer.analyze(pixels: frame(24, 16) { _, _ in .zero }, width: 24, height: 16),
        ]
        // Captured on origin/main before the fix. Omitted histogram bins have the bits of +0.
        let reference: [(frame: String, mean: UInt32, valid: UInt32, histogram: [Int: UInt32], gray: [UInt32])] = [
            ("neutral", 0x3a0a8000, 0x3f800000, [10: 0x3f800000], [0x39e1aaff, 0x39e1aaff, 0x39e1aaff]),
            ("mixed cells", 0xbe8b1b60, 0x3f76da07,
             [3: 0x3e2fc2a2, 8: 0x3e2f71d6, 10: 0x3e2f7ad0, 12: 0x3eaf7891, 16: 0x3ce9f915, 17: 0x3dea40e7],
             [0x3f0ae841, 0x3f025e4e, 0x3e8fde7f]),
            ("mixed points", 0xbf87d8d0, 0x3f800000, [0: 0x3e4cb9f3, 5: 0x3e4d01c4, 10: 0x3eccc2ed, 14: 0x3e4cbe70],
             [0x3f7d3791, 0x3f56e69a, 0x3f401743]),
            ("outside the gray gamut", 0x3f409bbc, 0x3f800000, [11: 0x3f800000], [0x3fbca9c7, 0x3ef2a71c, 0xc00adb01]),
            ("all clipped", 0x408f2a71, 0, [18: 0x3f800000], []),
            ("finite black", 0xc09fffda, 0x3f800000, [0: 0x3f800000], []),
        ]
        for (analysis, expected) in zip(analyses, reference) {
            let histogram = (0..<ExposureAnalysis.histogramBins).map { expected.histogram[$0, default: 0] }
            #expect(analysis.meanStops.bitPattern == expected.mean, "\(expected.frame)")
            #expect(analysis.validWeight.bitPattern == expected.valid, "\(expected.frame)")
            #expect(analysis.histogram.map(\.bitPattern) == histogram, "\(expected.frame)")
            #expect(analysis.grayEstimate.map(\.bitPattern) == expected.gray, "\(expected.frame)")
        }
    }
}

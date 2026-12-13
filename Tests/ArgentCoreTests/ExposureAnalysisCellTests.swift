import Testing
@testable import ArgentCore

@Suite struct ExposureAnalysisCellTests {
    @Test func completeAndPartialCellRowsAccumulateInReferenceOrder() {
        // Six-wide cells with four- and five-wide tails, transposed thin crops,
        // and odd cell widths exercise both the fixed loops and the pair loop.
        for (width, height) in [(1440, 23), (1444, 16), (1445, 17), (1, 1445), (11, 1445), (1204, 13), (1685, 11)] {
            for kind in [0, 2] {
                let pixels = ExposureAnalysisParityTests.frame(width, height, kind: kind, seed: UInt64(width))
                let noise = ExposureAnalysisParityTests.noise
                let grid = ExposureAnalyzer.grid(pixels: pixels, width: width, height: height, noise: noise)
                let expected = ReferenceAnalyzer.grid(pixels: pixels, width: width, height: height, noise: noise)
                ExposureAnalysisParityTests().expectSame(grid, expected, "\(width)×\(height), kind \(kind)")
            }
        }
    }

    @Test func invalidRGBDropsTheWholePixelBeforeFindingTheClip() {
        let width = 960, height = 4
        let base: [Float16] = [0.125, 0.25, 0.5, .nan]
        var pixels = Array(repeating: base, count: width * height).flatMap { $0 }
        // The first 4×4 cell has 12 ordinary pixels, three invalid ones with a very
        // bright finite channel, and one clipped pixel. Alpha is never metered.
        pixels[0..<16] = [.nan, 65504, 0, 1, 65504, .infinity, 0, 1, 0, 65504, -.infinity, 1, 0, 8, 0, 1]
        for y in 0..<height {
            for x in 4..<8 { pixels[(y * width + x) * 4] = .nan }
        }
        pixels[8 * 4 + 3] = 65504

        let grid = ExposureAnalyzer.grid(pixels: pixels, width: width, height: height)
        #expect(grid.unclipped[0] == Float(12) / 13)
        #expect(grid.light[0] == SIMD3(0.125, 0.25, 0.5))
        #expect(grid.all[0] == SIMD3<Float>(1.5, 11, 6) / 13)
        #expect(grid.weight[1] == 0 && grid.unclipped[1] == 0)
        #expect(grid.all[1] == .zero && grid.light[1] == .zero)
        #expect(grid.unclipped[2] == 1 && grid.light[2] == grid.light[0])
    }

    @Test func aPeakOutsideTheGridControlsClippingAcrossBands() {
        // The last column is three pixels wide. The last two rows set the frame peak
        // but have no cell centre, so they contribute no light to the grid.
        let width = 963, height = 138
        var pixels = [Float16](repeating: 1, count: width * height * 4)
        for i in 0..<(width * height) {
            let level = Float16(i % 17) / 4096
            pixels[4 * i] = level
            pixels[4 * i + 1] = level * 2
            pixels[4 * i + 2] = level / 4
        }
        pixels[0] = 9.75
        pixels[4 * (width * 64 + 12) + 1] = 9.5
        pixels[4 * (width * 135 + 962) + 2] = 9.75
        pixels[4 * (width * 137)] = 10
        let noise = DecodedNoise(read: SIMD3(2e-6, 1e-6, 3e-6), shot: SIMD3(2e-4, 1e-4, 3e-4))
        let grid = ExposureAnalyzer.grid(pixels: pixels, width: width, height: height, noise: noise)
        let reference = ReferenceAnalyzer.grid(pixels: pixels, width: width, height: height, noise: noise)
        ExposureAnalysisParityTests().expectSame(grid, reference, "partial edge and peak outside the grid")
        #expect(grid.unclipped.first == Float(15) / 16)
        #expect(grid.unclipped[grid.width * 16 + 3] == 1)
        #expect(grid.unclipped.last == Float(11) / 12)
    }

    @Test func equalLevelsKeepTheirCellOrderWhenOnlySomeBitsVary() {
        // Change one, two or all three digits of the level. A unique weight identifies
        // each cell even where levels tie, including the two signs of zero.
        for mask: UInt32 in [1, 1 << 12, 1 << 23, 0x0080_0001, 0x0080_1001, 0] {
            let a: Float = mask == 0 ? -0.0 : 1
            let b = mask == 0 ? Float.zero : Float(bitPattern: a.bitPattern ^ mask)
            var samples = (0..<513).map { i in
                ExposureAnalyzer.LevelSample(value: i.isMultiple(of: 3) ? a : b, weight: Float(i))
            }
            let reference = samples.sorted { $0.value < $1.value }
            ExposureAnalyzer.sortByLevel(&samples)
            #expect(samples.map(\.value.bitPattern) == reference.map(\.value.bitPattern))
            #expect(samples.map(\.weight) == reference.map(\.weight))
        }
    }
}

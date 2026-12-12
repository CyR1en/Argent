import Testing
@testable import ArgentCore

@Suite struct SequenceDescriptorBlockTests {
    /// The grids cover block widths one through eight. The narrow portrait rounds to a
    /// single descriptor column, so all nine grid columns take the general path together.
    @Test(arguments: [(63, 37), (97, 49), (160, 240), (240, 160), (316, 211),
                      (352, 53), (416, 39), (479, 47), (9, 479)])
    func blockMeansAndDetailKeepTheirBits(width: Int, height: Int) {
        let count = width * height
        var mix = ExposureAnalysisParityTests.Mix(state: UInt64(width))
        var all = [SIMD3<Float>](), shares = [Float]()
        for i in 0..<count {
            let value = SIMD3(mix.unit(), mix.unit(), mix.unit())
            all.append(i % 11 == 0 ? value * 16 : value * 0.1)
            shares.append(i % 7 == 0 ? 0 : mix.unit())
        }
        let grid = ExposureAnalyzer.Grid(width: width, height: height, step: 1, frameWidth: width, frameHeight: height,
                                         light: all, all: all, unclipped: shares, weight: Array(repeating: 1, count: count))
        let reference = ReferenceAnalyzer.descriptor(grid: grid)
        let descriptor = SequenceDescriptor(grid: grid, noise: nil, stops: ExposureAnalyzer.luminanceStops(grid))
        #expect(descriptor.width == reference.width && descriptor.height == reference.height)
        #expect(descriptor.rgb.map(\.bitPattern) == reference.rgb.map(\.bitPattern))
        #expect(descriptor.unclipped.map(\.bitPattern) == reference.unclipped.map(\.bitPattern))
        #expect(descriptor.detail.map(\.bitPattern) == reference.detail.map(\.bitPattern))
    }
}

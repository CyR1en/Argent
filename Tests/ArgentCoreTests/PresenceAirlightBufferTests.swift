import Testing
@testable import ArgentCore

/// Exercise the same Float buffers as the GPU path against the independent, sorted Double reference.
struct PresenceAirlightBufferTests {
    private static func check(_ minima: [Float], colours: [SIMD4<Float>], quantile: Float, brightShare: Float = 0) {
        let constants = PresenceAnalysisBuilderTests.constants(dehaze: .init(
            longSide: 1024, omega: 0.95, airlightRadius: 0.012, airlightQuantile: quantile,
            airlightBrightShare: brightShare, darkRadius: 0.006, guideRadius: 0.06, epsilon: 0.5)).dehaze
        let reference = PresenceAirlightTests.sortedAirlight(
            dark: minima.map(Double.init), colours: colours.map { SIMD3(Double($0.x), Double($0.y), Double($0.z)) }, constants: constants)
        var chosen = [UInt32](repeating: 0, count: minima.count)
        let result = chosen.withUnsafeMutableBufferPointer { indices in
            minima.withUnsafeBufferPointer { dark in
                colours.withUnsafeBufferPointer { light in
                    PresenceAnalysisBuilder.airlightFast(count: dark.count, minima: dark.baseAddress!, colours: light.baseAddress!,
                                                         chosen: indices, constants: constants)
                }
            }
        }
        #expect((0..<3).allSatisfy { result[$0].bitPattern == reference[$0].bitPattern },
                "\(minima.count) pixels, quantile \(quantile), bright share \(brightShare): \(result) against \(reference)")
    }

    @Test func aCutoffBetweenAdjacentFloatsExcludesTheLowerValue() {
        let colours = [SIMD4<Float>(1, 2, 3, 0), SIMD4<Float>(4, 5, 6, 0)]
        for low: Float in [-1, -Float.leastNonzeroMagnitude, 0, 1] {
            for q: Float in [0, 0.25, 0.5, 0.75, 1] {
                Self.check([low, low.nextUp], colours: colours, quantile: q)
            }
        }
    }

    /// The top of a gradient can fall in any block, including a partial one. Equal minima can select the whole field.
    @Test(arguments: [1, 3, 4, 5, 1025, 1027, 2051, 4103, 8213, 17539])
    func gradientsAndTiesMatchTheSort(count: Int) {
        let ramp = (0..<count).map { Float($0) / Float(count) }
        let colours = (0..<count).map { i in
            SIMD4<Float>(Float(i % 37) / 32, Float(i % 67) / 64, Float(i % 101) / 128, 0)
        }
        Self.check(ramp, colours: colours, quantile: 0.999)
        Self.check(Array(ramp.reversed()), colours: colours, quantile: 0.99, brightShare: 0.5)
        Self.check(ramp.map { -abs($0 - 0.5) }, colours: colours, quantile: 0.5)
        Self.check([Float](repeating: 0, count: count), colours: colours, quantile: 0.999)
        Self.check(ramp, colours: [SIMD4<Float>](repeating: SIMD4(-1, 0, 0.2, 0), count: count), quantile: 0)
    }
}

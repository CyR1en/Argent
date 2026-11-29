import ArgentCore
import Testing

@Suite struct GrainScaleHardeningTests {
    @Test func aScaleWithAnUnrepresentableDevelopSizeUsesTheRenderedSize() async {
        await #expect(processExitsWith: .success) {
            try #require(GrainModel.developLongSide(longSide: 1, scale: 1e-20) == 1)
            try #require(GrainModel.developLongSide(longSide: 960, scale: .leastNonzeroMagnitude) == 960)
        }
    }
}

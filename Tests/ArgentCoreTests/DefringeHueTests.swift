import Foundation
import Metal
import Testing

@testable import ArgentCore

struct DefringeHueTests {
    @Test func scoringAtTheTurnKeepsTheFirstStrengthBin() {
        for track in [Defringe.HueTrack.purple, .green] {
            for angle: Float in [-720, -0.00001, -Float.leastNonzeroMagnitude, 0, 360, 720] {
                #expect(track.score(angle: angle, low: 0, high: 100) == track.strength[0])
                #expect(track.coordinate(of: angle) == track.coordinate(of: 0))
            }
            for angle: Float in [.nan, .infinity, -.infinity] {
                #expect(track.score(angle: angle, low: 0, high: 100) == 0)
            }
        }
    }

    @Test func featheredHueWindowsMatchTheFullRepair() throws {
        let gpu = try GPU(), pass = try Defringe(gpu: gpu)
        let reference = try MainOutputStages.Kernels(gpu: gpu)
        let width = 7200, height = 3
        func texture() throws -> MTLTexture {
            try GPU.makeTexture(device: gpu.device, width: width, height: height, usage: [.shaderRead, .shaderWrite])
        }
        let source = try texture(), expected = try texture(), actual = try texture()
        // Each column has just one coloured pixel. A missed hue cannot borrow a flag
        // from another row, and both adjacent neutral rows supply donors.
        var pixels = [SIMD4<Float16>](repeating: SIMD4(0.5, 0.5, 0.5, 0.375), count: width * height)
        for x in 0..<width {
            let angle = Float(x) * 2 * .pi / Float(width)
            pixels[width + x] = SIMD4(Float16(0.5 + 0.25 * cos(angle)), 0.5, Float16(0.5 + 0.25 * sin(angle)), 0.625)
        }
        pixels.withUnsafeBytes {
            source.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0,
                           withBytes: $0.baseAddress!, bytesPerRow: width * 8)
        }
        let original = OutputStagesParityTests.texels(source)
        for settings in try [
            LensSettings.Defringe(purpleAmount: 3, purpleHue: 47.75...57.75),
            LensSettings.Defringe(greenAmount: 2, greenHue: 90...100),
            LensSettings.Defringe(purpleAmount: 3, purpleHue: 90...100, greenAmount: 2, greenHue: 0...10),
            LensSettings.Defringe(purpleAmount: 3, purpleHue: 0...100, greenAmount: 2, greenHue: 0...100),
        ] {
            let parameters = try #require(DefringeParameters(settings))
            try reference.defringed(source, into: expected, with: parameters, scale: 1)
            try pass.repair(source, into: actual, with: parameters, scale: 1)
            let bytes = OutputStagesParityTests.texels(actual)
            #expect(bytes != original)
            #expect(bytes == OutputStagesParityTests.texels(expected), "\(settings)")
        }
    }
}

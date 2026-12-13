import Foundation
import Metal
import Testing
import simd
@testable import ArgentCore

@Suite struct OutputGamutInteriorTests {
    private static let bounds = ShaderSource.outputGamutInterior

    private static func floorForInterior(_ high: Double) -> Double {
        min(bounds.shadows.slope * high + bounds.shadows.offset, bounds.lights.slope * high + bounds.lights.offset)
    }

    /// Each interval uses the floor at its left edge and the ceiling at its right, widened for float rounding.
    /// Thus [lo, hi] holds all three output channels and all three LMS values throughout the interval.
    private static var intervals: [(Double, Double)] {
        (0..<1024).compactMap { i in
            let start = Double(i) / 1024
            guard start <= bounds.ceiling else { return nil }
            let lo = floorForInterior(start) - 2e-5, hi = min(bounds.ceiling, start + 1.0 / 1024) + 2e-5
            return lo <= hi ? (lo, hi) : nil
        }
    }

    /// Bound the point at reach for every colour admitted by output_gamut_linear_inside and every focal gray.
    /// In linear LMS the point is g(x) / threshold^3 where g(x) = (cbrt(x) - z)^3, z = (1 - threshold) * focal.
    @Test func theWholeInteriorHasRoomAtReach() throws {
        for line in [Self.bounds.shadows, Self.bounds.lights] {
            #expect(line.slope >= 0 && line.slope < 1 && line.offset > 0)
        }
        for gamut in OutputGamut.allCases where gamut != .clip {
            for space in OutputSpace.allCases {
                let p = try #require(gamut.parameters(for: space))
                guard p.threshold == 0.95 else { continue }
                #expect(p.rootsFromLab[0] == SIMD3<Float>(repeating: 1))
                let roundTrip = p.rootsFromLab * p.labFromRoots
                for i in 0..<3 {
                    // Each LMS value is an average of the three output channels. In the reverse direction an affine
                    // function commutes with the matrix, and a one-sided error grows by at most the positive row sum.
                    let row = p.spaceFromLMS.transpose[i], inverse = p.spaceFromLMS.inverse.transpose[i]
                    #expect(inverse.min() > 0 && abs(inverse.sum() - 1) < 1e-6)
                    #expect(abs(row.sum() - 1) < 1e-6 && simd_max(row, .zero).sum() < 4.32)
                    #expect(simd_abs(roundTrip[i] - matrix_identity_float3x3[i]).max() < 1e-6)
                }
            }
        }

        let z = 0.05001
        #expect(Self.bounds.ceiling > 0 && Self.bounds.ceiling < 1)
        let intervals = Self.intervals
        #expect(!intervals.isEmpty && intervals.allSatisfy { $0.0 > z * z * z })
        var lower = 1.0, upper = 0.0
        for (lo, hi) in intervals {
            let u = cbrt(lo), v = cbrt(hi)
            // g is increasing and convex here (u > z). Its secant exceeds g by at most 3z times the gap
            // between x^(2/3) and its chord a*x+b. The concave +3z^2*cbrt(x) term only shrinks that error.
            // The gap peaks where (2/3)/cbrt(x) = a.
            let denominator = u * u + u * v + v * v
            let a = (u + v) / denominator, b = u * u * v * v / denominator
            let gap = 4 / (27 * a * a) - b
            lower = min(lower, pow(u - z, 3) - 4.32 * 3 * z * gap)
            // g(hi) = hi - 3z*(v^2 - z*v + z^2/3). Bound the possible excess for every z, including zero.
            upper = max(upper, hi + 3 * z * max(0, 4.32 * gap - v * (v - z)))
        }
        #expect(lower > 4e-4)
        #expect(upper < pow(0.95, 3) - 0.006)
    }

    /// The newer sRGB mapping also tests L + normal.x*a + normal.y*b against (1 - threshold) * focal.
    @Test func theInteriorAlsoClearsTheBlueTangent() throws {
        let p = try #require(OutputGamut.v2026_12_12_1.parameters(for: .sRGB))
        let start = Double(OutputGamut.blueStart), normal = SIMD2<Double>(OutputGamut.blueNormal)
        // On the active arc b < 0 and a/b is largest at the start. Thus L + k*b is a lower bound on the plane.
        #expect(normal.x > 0 && abs(start) < 1)
        let k = normal.y - normal.x * start / sqrt(1 - start * start) + 1e-4
        let lab = p.labFromRoots.transpose
        let weights = SIMD3<Double>(lab[0]) + k * SIMD3<Double>(lab[2])
        #expect(weights.x > 0 && weights.y > 0 && weights.z < 0)

        // With S the third LMS value, each of the first two is at least lo + ratio*(S-lo) by the row ratios.
        // The cube root of that expression has derivative at most cbrt(ratio) with respect to cbrt(S).
        // The weighted sum therefore decreases and takes its lower bound at S = hi.
        let rows = p.spaceFromLMS.inverse.transpose
        let l = Double((rows[0] / rows[2]).min()) - 1e-6, m = Double((rows[1] / rows[2]).min()) - 1e-6
        #expect(l > 0 && m > 0 && weights.x * cbrt(l) + weights.y * cbrt(m) + weights.z < 0)
        var lower = 1.0
        for (lo, hi) in Self.intervals {
            let roots = SIMD3(cbrt(lo + l * (hi - lo)), cbrt(lo + m * (hi - lo)), cbrt(hi))
            lower = min(lower, simd_dot(weights, roots))
        }
        #expect(lower > 1 - Double(p.threshold) + 0.01)
    }

    @Test func theBlueShortcutPreservesTheFullSearchOnBothSidesOfItsCutoff() throws {
        let gpu = try GPU()
        let p = try #require(OutputGamut.current.parameters(for: .sRGB))
        var samples: [SIMD3<Float>] = []
        for step in 0...64 {
            let h = (264 + Double(step) / 64) * .pi / 180
            let direction = SIMD2(cos(h), sin(h))
            let limit = -simd_dot(SIMD2<Double>(OutputGamut.blueNormal), direction)
            for lightness in [0.08, 0.2, 0.35, 0.45, 0.49, 0.62] {
                for margin in [-0.05, -0.0001, 0, 0.00009, 0.00011, 0.001, 0.01] {
                    let c = (lightness - (1 - Double(p.threshold)) - margin) / limit
                    let lab = SIMD3(lightness, c * direction.x, c * direction.y)
                    samples.append(SIMD3<Float>(GamutTestColour.fromOklab(lab)))
                }
            }
        }
        let texture = try GamutTestColour.texture(gpu, samples, format: .rgba32Float)
        let result = try #require(try gpu.mapOutputGamut(texture, into: .sRGB, gamut: .current, inPlace: false))
        try OutputStagesParityTests.requireSameLayout(result.texture, as: texture)
        let pixels = GamutTestColour.pixels(result.texture, count: samples.count)
        try #require(pixels.count == samples.count)
        var unchanged = 0, moved = 0
        for (source, pixel) in zip(samples, pixels) {
            let expected = OutputGamut.current.mapped(source, into: .sRGB)
            let actual = SIMD3(pixel.x, pixel.y, pixel.z)
            if expected == source { unchanged += 1 } else { moved += 1 }
            #expect(simd_abs(actual - expected).max() <= 2e-5, "At \(source), GPU \(actual), CPU \(expected)")
        }
        #expect(unchanged > 0 && moved > 0)
    }

    /// A 16-wide group spans two rows per SIMD group. Walk from zero to 32 saturated
    /// pixels in it and back, including enough sparse groups to overflow the list.
    @Test func sparseAndDenseRunsKeepTheSamePixels() throws {
        let gpu = try GPU()
        var samples: [SIMD3<Float>] = []
        samples.reserveCapacity(65 * 16 * 64)
        for y in 0..<(65 * 16) {
            let count = 32 - abs(y / 16 - 32)
            for x in 0..<64 {
                let lane = x % 16 + (y % 2) * 16
                let vivid = (x + y).isMultiple(of: 2) ? SIMD3<Float>(0, 1, 0) : SIMD3<Float>(1, 0, 0)
                samples.append(lane < count ? vivid : SIMD3(repeating: 0.18))
            }
        }
        try check(samples, into: .sRGB, gpu: gpu, reference: MainOutputStages.Kernels(gpu: gpu))
    }

    private func check(_ samples: [SIMD3<Float>], into space: OutputSpace, gpu: GPU,
                       reference: MainOutputStages.Kernels) throws {
        let stage = try gpu.outputGamutStage(), gamut = OutputGamut.v2026_12_08_1
        for format in [MTLPixelFormat.rgba16Float, .rgba32Float] {
            let input = try GamutTestColour.texture(gpu, samples, format: format)
            let expected = try #require(try reference.mapped(input, into: space, gamut: gamut))
            try OutputStagesParityTests.requireSameLayout(expected, as: input)
            let bytes = OutputStagesParityTests.texels(expected)
            #expect(bytes != OutputStagesParityTests.texels(input))
            let copy = try #require(try stage.map(input, into: space, gamut: gamut, inPlace: false))
            try OutputStagesParityTests.requireSameLayout(copy.texture, as: input)
            #expect(OutputStagesParityTests.texels(copy.texture) == bytes)
            #expect(try stage.map(input, into: space, gamut: gamut, inPlace: true) == nil)
            #expect(OutputStagesParityTests.texels(input) == bytes)
        }
    }

    /// Straddle both lower bounds and the bright cutoff in all channel orders. Compare the actual shader with the
    /// frozen mapper so this also exercises its floating-point round trip through Oklab and the slower path.
    @Test func theEdgesKeepTheOriginalBits() throws {
        let gpu = try GPU()
        let reference = try MainOutputStages.Kernels(gpu: gpu)
        for space in OutputSpace.allCases {
            let working = GamutTestColour.toSpace(space).inverse
            var colours: [SIMD3<Float>] = [.zero, .one, SIMD3(repeating: 1.5), SIMD3(1.4, 1, 0.6)]
            let ceiling = Self.bounds.ceiling
            let highs = (1...256).map { ceiling * Double($0) / 256 } + [0.08, ceiling - 1e-5, ceiling + 1e-5, 1, 1.1]
            for hi in highs {
                for offset in [-0.00002, 0, 0.00002] {
                    let lo = Self.floorForInterior(hi) + offset
                    for mid in [lo, (lo + hi) / 2, hi] {
                        for rgb in [SIMD3(lo, mid, hi), SIMD3(lo, hi, mid), SIMD3(mid, lo, hi),
                                    SIMD3(mid, hi, lo), SIMD3(hi, lo, mid), SIMD3(hi, mid, lo)] {
                            colours.append(SIMD3<Float>(working * rgb))
                        }
                    }
                }
            }
            try check(colours, into: space, gpu: gpu, reference: reference)
        }
    }
}

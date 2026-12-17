import Foundation
import Metal
import Testing
import simd
@testable import ArgentCore

@Suite struct OutputColorAccuracyTests {
    @Test(arguments: OutputSpace.allCases)
    func greenCompressesFromTheThresholdToTheWorkingBoundary(space: OutputSpace) {
        let green = GamutTestColour.oklab(GamutTestColour.toSpace(space).inverse * SIMD3(0, 1, 0))
        let chroma = hypot(green.y, green.z)
        func source(_ fraction: Double) -> SIMD3<Float> {
            SIMD3<Float>(GamutTestColour.fromOklab(SIMD3(green.x, fraction * green.y, fraction * green.z)))
        }
        func mapped(_ fraction: Double) -> SIMD3<Double> {
            GamutTestColour.oklab(SIMD3<Double>(OutputGamut.current.mapped(source(fraction), into: space)))
        }

        let inside = source(0.949)
        #expect(OutputGamut.current.mapped(inside, into: space) == inside)
        let before = GamutTestColour.oklab(SIMD3<Double>(source(0.951)))
        let shoulder = mapped(0.951)
        let after = hypot(shoulder.y, shoulder.z)
        #expect(after > 0.95 * chroma && after < hypot(before.y, before.z))

        let limit = GamutTestColour.rec2020Chroma(lightness: green.x, hue: atan2(green.z, green.y)) / chroma
        var previous = mapped(1)
        var lastStep = Double.infinity
        for i in 1...8 {
            let lab = mapped(1 + (limit - 1) * Double(i) / 8)
            let step = hypot(lab.y, lab.z) - hypot(previous.y, previous.z)
            #expect(step > 0 && step < lastStep, "\(space) step \(i) moved \(step) after \(lastStep)")
            #expect(abs(lab.x - green.x) < 2e-5)
            previous = lab
            lastStep = step
        }
        #expect(simd_distance(previous, green) < 2e-5)
    }

    @Test func blueLimitIsTangentToTheRedBoundary() {
        let hue = 264.0 * .pi / 180
        let roots = OutputGamut.Parameters.m2.inverse
        let red = (GamutTestColour.toSpace(.sRGB) * OutputGamut.Parameters.lmsFromRec2020.inverse).transpose.columns.0
        func at(_ chroma: Double) -> SIMD3<Double> {
            roots * SIMD3(1.0, chroma * cos(hue), chroma * sin(hue))
        }
        var lo = 0.5, hi = 0.62
        for _ in 0..<48 {
            let mid = (lo + hi) / 2
            let v = at(mid)
            if simd_dot(red, v * v * v) > 0 { lo = mid } else { hi = mid }
        }
        let v = at(lo)
        let gradient = roots.transpose * (red * v * v * 3)
        let normal = SIMD2(gradient.y, gradient.z) / gradient.x
        #expect(abs(OutputGamut.blueStart - Float(cos(hue))) < 1e-7)
        #expect(simd_distance(SIMD2<Double>(OutputGamut.blueNormal), normal) < 2e-6)
    }

    @Test(arguments: [false, true])
    func saturatedBlueSweepsStaySmoothAndInsideSRGB(metal: Bool) throws {
        let gpu = metal ? try GPU() : nil
        let toSRGB = GamutTestColour.toSpace(.sRGB)
        for (lightness, chroma) in [(0.30, 0.195), (0.452, 0.29), (0.452, 0.32), (0.45, 0.2925), (0.45, 0.3285)] {
            let end = chroma == 0.3285 ? 26_460 : 26_520
            let ramp = (26_350...end).map { hundredths in
                let hue = Double(hundredths) * .pi / 18_000
                return SIMD3(lightness, chroma * cos(hue), chroma * sin(hue))
            }
            let blues = ramp.map { SIMD3<Float>(GamutTestColour.fromOklab($0)) }
            #expect(blues.allSatisfy { $0.min() >= 0 && $0.max() <= 1 })
            let mapped: [SIMD3<Float>]
            if let gpu {
                let texture = try GamutTestColour.texture(gpu, blues, format: .rgba32Float)
                let result = try #require(try gpu.mapOutputGamut(texture, into: .sRGB, gamut: .current, inPlace: false))
                mapped = GamutTestColour.pixels(result.texture, count: blues.count).map { SIMD3($0.x, $0.y, $0.z) }
            } else {
                mapped = blues.map { OutputGamut.current.mapped($0, into: .sRGB) }
            }

            var previous: SIMD3<Double>?
            for (source, output) in zip(ramp, mapped) {
                let light = toSRGB * SIMD3<Double>(output)
                let lab = GamutTestColour.oklab(SIMD3<Double>(output))
                #expect(light.min() >= -2e-5 && light.max() <= 1 + 2e-5, "\(source) mapped to \(light) in sRGB")
                #expect(GamutTestColour.hueDifference(source, lab) < 0.05)
                if let previous {
                    #expect(simd_distance(previous, lab) < 0.005, "Oklab jump at \(source) from \(previous) to \(lab)")
                }
                previous = lab
            }
        }
    }
}

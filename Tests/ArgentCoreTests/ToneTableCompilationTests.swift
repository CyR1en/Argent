import Foundation
import Testing
@testable import ArgentCore

@Suite struct ToneTableCompilationTests {
    @Test(arguments: PrintTone.versions)
    func silverAndUncorrectedColourUseThePlainPaperOffset(version: String) throws {
        for stock in MonochromeFilm.stocks + [ToyStock.make()] {
            var tone = PrintTone(burn: 0.8, dodge: 0.45, referenceStops: -0.35, version: version)
            if stock.monochrome == nil { tone.holdsColour = false }
            let settings = DevelopSettings(ratedAt: 800, paperGrade: .hard)
            let table = try tone.solved(stock: stock, settings: settings)
            let rated = settings.exposureStops(boxSpeed: stock.boxSpeed)
            let burnColour = try tone.shape().burnColour
            let expected: [SIMD4<Float>] = try (0..<PrintToneTableInfo.entries).map { index in
                let scene = PrintToneTableInfo.firstStops + Float(index) * PrintToneTableInfo.stepStops
                let stops = try tone.stops(baseLog2: log2(Float(0.18)) + scene, ratedStops: rated)
                let share = stock.monochrome == nil ? min(max(-stops, 0) * burnColour, 1) : 0
                return SIMD4(stops * stock.printExposureMap.uniformStop, share)
            }
            #expect(table.values == expected)
            #expect(!table.heldAtWhite.contains(true))
        }
    }

    @Test(arguments: ["2026-10-09-curves-1", "2026-10-09-curves-2"])
    func regionalEditsMatchTheScalarCompilerOnEverySample(version: String) throws {
        let points = try [CurvePoint(input: 0, output: 0), CurvePoint(input: 72, output: 0),
                          CurvePoint(input: 171, output: 255), CurvePoint(input: 255, output: 255)]
        let clipped = try ChannelCurve(points: points, regions: CurveRegions(shadows: -100, darks: 37.5, lights: -61, highlights: 100))
        let lifted = try ToneCurves.Preset.liftedBlacks.curve.setting(.darks, to: -82.75)
        let inverted = try ChannelCurve(points: [CurvePoint(input: 0, output: 255), CurvePoint(input: 255, output: 0)],
                                        regions: CurveRegions(shadows: -91.5, darks: 100, lights: 83.25, highlights: -77))
        let curves = try ToneCurves(tone: clipped, red: lifted, blue: inverted, version: version)
        let channels = try curves.compiled().channels
        for (index, channel) in ToneCurves.Channel.allCases.enumerated() {
            let curve = curves.curve(for: channel)
            let base = try ChannelCurve(points: curve.points).compiled(version: version).samples
            let actual = channels[index].samples
            try #require(actual.count == base.count)
            for i in base.indices {
                let t = Float(i) / Float(base.count - 1)
                var shift: Float = 0
                for region in CurveRegion.allCases {
                    let distance = (t - region.center) / 0.16
                    shift += curve.regions.value(for: region) * 0.00075 * exp(-distance * distance)
                }
                let expected = min(1, max(0, base[i] + shift * (4 * t * (1 - t))))
                if actual[i].bitPattern != expected.bitPattern {
                    Issue.record("\(channel) sample \(i) changed from \(expected) to \(actual[i])")
                    break
                }
            }
        }
    }

    @Test(arguments: ["2026-10-09-curves-1", "2026-10-09-curves-2"])
    func neutralHandlesKeepTheirOwnHermiteRounding(version: String) throws {
        let handles = try ChannelCurve(points: [CurvePoint(input: 0, output: 0), CurvePoint(input: 71, output: 71),
                                                CurvePoint(input: 255, output: 255)])
        let channels = try ToneCurves(red: handles, version: version).compiled().channels
        let count = version == "2026-10-09-curves-1" ? 1025 : 1021
        for (curve, channel) in zip([ChannelCurve.identity, handles], channels) {
            #expect(!channel.active)
            // The graph reads the table even when the renderer bypasses it. Every tangent here is one.
            let knots = curve.points.map { Float($0.input) / 255 }
            let expected: [Float] = (0..<count).map { i in
                let t = Float(i) / Float(count - 1)
                let right = knots.dropFirst().firstIndex { $0 >= t }!
                let a = knots[right - 1], b = knots[right], h = b - a
                let u = (t - a) / h, u2 = u * u, u3 = u2 * u
                return (2 * u3 - 3 * u2 + 1) * a + (u3 - 2 * u2 + u) * h
                    + (-2 * u3 + 3 * u2) * b + (u3 - u2) * h
            }
            #expect(channel.samples.map(\.bitPattern) == expected.map(\.bitPattern))
        }
    }
}

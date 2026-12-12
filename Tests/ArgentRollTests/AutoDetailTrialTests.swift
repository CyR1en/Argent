import Foundation
import Testing
@testable import ArgentCore
@testable import ArgentRoll

@Suite struct AutoDetailTrialTests {
    private func protect(_ low: Float, stock: Stock, prior: PrintAim = PrintAim()) -> PrintAim {
        AutoDetail.protect(prior, descriptor: AutoDetailTests.descriptor(low: low, high: low + 0.5),
                           analysis: AutoDetailTests.analysis, stock: stock, controls: RollControls(),
                           iso: 100)
    }

    @Test func bothPatchesMustReachTheSameHighlightOrShadowRegion() throws {
        // A shorter negative range puts the print's shoulder and toe near the 1.75-stop boundary.
        let base = try AutoDetailTests.compressedStock()
        let encoding = LogEncoding(stopsBelowMidGray: 4, stopsAboveMidGray: 2.5)
        let stock = Stock(id: NeutralAuto.stockID, displayName: "Neutral", status: "digital", boxSpeed: 100,
                          densityRange: base.densityRange, exposurePerUnit: base.exposurePerUnit,
                          negative: .identity(size: 2, encoding: encoding), print: base.print)
        #expect(protect(1.625, stock: stock) == PrintAim())
        #expect(protect(1.875, stock: stock).burn > 0)
        #expect(protect(-2.125, stock: stock) == PrintAim())
        #expect(protect(-2.375, stock: stock).dodge > 0)
    }

    @Test func triesPartialStepsAtBothToneLimits() throws {
        let stock = try AutoDetailTests.compressedStock()
        let prior = PrintAim(burn: 1.15, dodge: 0.45)
        #expect(protect(4.875, stock: stock, prior: prior) == PrintAim(burn: FittedTone.burnLimit, dodge: prior.dodge))
        #expect(protect(-3.875, stock: stock, prior: prior) == PrintAim(burn: prior.burn, dodge: FittedTone.dodgeLimit))
    }

    @Test func levelFallbackRecomputesFiltrationUnderWarmLight() throws {
        let stock = try AutoDetailTests.compressedStock()
        let cast = AutoBalance.cast(redBlue: 1.97, greenMagenta: 0.344)
        let prior = PrintAim(level: -0.25, cast: cast, burn: 1.2, dodge: 0.48, indoorBalance: 1)
        var moved = prior
        moved.level += 0.125
        #expect(protect(2.75, stock: stock, prior: prior) == moved)
        // Reusing the prior level's filtration would also accept this move on the brighter texture.
        #expect(protect(3.5, stock: stock, prior: prior) == prior)
    }

    private func softToe() -> Stock {
        var paper = LUT3D.identity(size: 17)
        paper.values = paper.values.map { 0.02 + 0.96 * pow($0, 6) }
        return Stock(id: "soft-toe", displayName: "Soft", status: "synthetic", boxSpeed: 400,
                     densityRange: 1.5, exposurePerUnit: SIMD3(repeating: 0.35),
                     negative: .identity(size: 2), print: paper)
    }

    @Test func borderlineShadowPairsGetAGradualLiftWithoutMovingTheWholePrint() {
        let stock = softToe()
        let prior = AutoPrint.aim(AutoDetailTests.analysis)
        func protected(_ low: Float) -> PrintAim {
            let grid = AutoDetailTests.descriptor(low: low, high: low + 0.375, midRows: 32)
            return AutoDetail.protect(prior, descriptor: grid, analysis: AutoDetailTests.analysis,
                                      stock: stock, controls: RollControls(), iso: 100)
        }
        let first = protected(-2.8125), next = protected(-2.75)
        #expect(first.dodge > prior.dodge + 0.0625)
        #expect(first.dodge < next.dodge && next.dodge < prior.dodge + 0.125)
        #expect(first.level == prior.level && next.level == prior.level)
        // A larger lift fails the guards in deeper shadows. Retain the smallest safe step.
        let deep = protected(-3.375)
        #expect(deep.dodge == prior.dodge + 0.0625 && deep.level == prior.level)
    }

    @Test func linkedPrintKeepsTheShadowDetailUsedToSolveItsLightness() throws {
        // The shared patches are the same, but only the first frame has
        // enough shadow texture to justify a lift.
        let stock = softToe()
        let frames = (0..<2).map { i in
            Frame(id: i, url: URL(fileURLWithPath: "/linked-detail/\(i).ARW"),
                  info: ARWFrameInfo(captureDate: Date(timeIntervalSince1970: 1_790_050_000 + Double(i)),
                                     exposureTime: 1 / 250, fNumber: 4, iso: 100, flashFired: false))
        }
        let x = frames[0].url, y = frames[1].url
        let input = SequenceAims.Input(
            frames: frames, analyses: [x: AutoDetailTests.analysis, y: AutoDetailTests.analysis],
            descriptors: [x: AutoDetailTests.descriptor(low: -3.375, high: -3, midRows: 32),
                          y: AutoDetailTests.descriptor(low: -3.375, high: -3, flat: true, midRows: 32)],
            stock: stock, controls: RollControls())
        let samples: [SIMD3<Float>] = (-3...1).map { SIMD3(repeating: 0.18 * exp2(Float($0))) }
        let link = SequenceAims.Link(earlier: 0, later: 1, shift: 0, lightChange: 0, confidence: 1, overlap: 1,
                                     correlation: 1, earlierSamples: samples, laterSamples: samples,
                                     weights: Array(repeating: 1, count: samples.count))
        let result = SequenceAims.resolve(input, links: [link], method: .hybrid, parameters: .frozenRender)
        let a = try #require(result.aims[x]), b = try #require(result.aims[y])
        #expect(a.dodge > b.dodge)
        let expected = try #require(result.residual[x])
        let final = try #require(SequenceAims.renderedLinks(input, links: result.links, aims: result.aims).first)
        let gap = abs(final.earlier.lightness(at: a.level) - final.later.lightness(at: b.level))
        #expect(abs(gap - expected) < 0.0001)
    }
}

import ArgentCore
import Testing
@testable import ArgentRoll

@Suite struct AutoDetailTrialTests {
    private func protect(_ low: Float, stock: Stock, prior: PrintAim = PrintAim(), allowLevelMove: Bool = true) -> PrintAim {
        AutoDetail.protect(prior, descriptor: AutoDetailTests.descriptor(low: low, high: low + 0.5),
                           analysis: AutoDetailTests.analysis, stock: stock, controls: RollControls(),
                           iso: 100, allowLevelMove: allowLevelMove)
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
        #expect(protect(2.75, stock: stock, prior: prior, allowLevelMove: false) == prior)
        // Reusing the prior level's filtration would also accept this move on the brighter texture.
        #expect(protect(3.5, stock: stock, prior: prior) == prior)
    }
}

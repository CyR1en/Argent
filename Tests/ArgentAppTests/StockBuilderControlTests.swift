import ArgentCore
import Foundation
import Testing
@testable import ArgentApp

/// The Stock Builder's sliders (`StockBuilderControl`): a recipe's multipliers and fractions read as the panel shows them,
/// and written back as the recipe keeps them.
@Suite struct StockBuilderControlTests {
    private static let all: [StockBuilderControl] = [.contrast, .shadowToe, .highlightShoulder, .warmth, .tint, .saturation, .vibrance,
        .grainStrength, .grainShadowBias, .halationStrength, .halationGreenShare, .halationRadius]
        + StockBuilderControl.Zone.allCases.flatMap { [.splitHue($0), .splitStrength($0)] }
        + CustomStockSpec.Hue.allCases.flatMap { [.mixerHue($0), .mixerSaturation($0)] }
        + (0..<3).map { .paperTone($0) }

    @Test func aRecipeReadsAsThePanelShowsIt() {
        var recipe = CustomStockSpec()
        // Nothing moved: every control from zero either way reads 0, and an amount reads where its base stands.
        #expect(StockBuilderControl.contrast.value(in: recipe, base: nil) == 0)
        #expect(StockBuilderControl.saturation.value(in: recipe, base: nil) == 0)
        #expect(StockBuilderControl.grainStrength.value(in: recipe, base: nil) == 100)
        #expect(StockBuilderControl.paperTone(1).value(in: recipe, base: nil) == 100)
        // Contrast, a quarter to four times, is as far below none as above it.
        StockBuilderControl.contrast.set(100, in: &recipe, base: nil)
        #expect(recipe.contrast == 4)
        StockBuilderControl.contrast.set(-100, in: &recipe, base: nil)
        #expect(recipe.contrast == 0.25)
        StockBuilderControl.contrast.set(50, in: &recipe, base: nil)
        #expect(recipe.contrast == 2)
        // Saturation, none to double.
        StockBuilderControl.saturation.set(-100, in: &recipe, base: nil)
        #expect(recipe.saturation == 0)
        StockBuilderControl.saturation.set(100, in: &recipe, base: nil)
        #expect(recipe.saturation == 2)
        StockBuilderControl.warmth.set(-24, in: &recipe, base: nil)
        #expect(abs(recipe.warmth + 0.24) < 1e-6)
        // Halation's strength is a share of the most a recipe may have.
        StockBuilderControl.halationStrength.set(50, in: &recipe, base: nil)
        #expect(abs(recipe.halation.strength - recipe.halationStrengthRange.upperBound / 2) < 1e-6)
    }

    @Test func everyControlReadsBackWhatItWrote() {
        for control in Self.all {
            let slider = control.slider(foundation: CustomStockSpec(), base: nil)
            for fraction: Float in [0, 0.25, 0.5, 0.8, 1] {
                var recipe = CustomStockSpec()
                let value = slider.snapped(slider.range.lowerBound + fraction * (slider.range.upperBound - slider.range.lowerBound))
                control.set(value, in: &recipe, base: nil)
                #expect(abs(control.value(in: recipe, base: nil) - value) < 0.01, "\(control) at \(value)")
                // What it writes is a recipe the compiler takes.
                #expect(throws: Never.self) { try CustomStockCompiler.compile(recipe, id: "user-check", name: "Check", size: 2) }
            }
        }
    }

    @Test func aSliderRestsWhereItsBaseStandsAndDrawsItsOwnColours() {
        let foundation = CustomStockSpec()
        #expect(StockBuilderControl.contrast.slider(foundation: foundation, base: nil).polarity == .bipolar)
        let grain = StockBuilderControl.grainStrength.slider(foundation: foundation, base: nil)
        #expect(grain.range == 0...200 && grain.defaultValue == 100 && grain.polarity == .unipolar && grain.markFraction == 0.5)
        let radius = StockBuilderControl.halationRadius.slider(foundation: foundation, base: nil)
        #expect(radius.range == 60...350 && radius.defaultValue == 150)
        #expect(StockBuilderControl.warmth.slider(foundation: foundation, base: nil).tint == .warmth)
        #expect(StockBuilderControl.tint.slider(foundation: foundation, base: nil).tint == .magenta)
        #expect(StockBuilderControl.splitHue(.shadows).slider(foundation: foundation, base: nil).tint == .hue)
        let green = CustomStockSpec.Hue.green
        let turn = StockBuilderControl.mixerHue(green).slider(foundation: foundation, base: nil)
        #expect(turn.range == -60...60 && turn.tint == .hueShift(center: green.center, reach: 60))
        #expect(StockBuilderControl.mixerSaturation(green).slider(foundation: foundation, base: nil).tint == .chroma(hue: green.center))
    }

    @Test func aMonochromeMixIsTheBasesUntilItIsMovedAndNeverGoesDark() {
        var recipe = CustomStockSpec(base: .monochrome)
        let inherited = try! #require(recipe.defaultMonochromeMixer(inheriting: nil))
        #expect(abs(StockBuilderControl.monochromeMix(1).value(in: recipe, base: nil) - 100 * inherited.y) < 1e-4)
        StockBuilderControl.monochromeMix(0).set(80, in: &recipe, base: nil)
        #expect(recipe.monochromeMixer?.x == 0.8 && recipe.monochromeMixer?.y == inherited.y)
        for channel in 0..<3 { StockBuilderControl.monochromeMix(channel).set(0, in: &recipe, base: nil) }
        #expect((recipe.monochromeMixer?.sum() ?? 0) > 0)
        // A colour recipe has no mix to set.
        var colour = CustomStockSpec()
        StockBuilderControl.monochromeMix(0).set(40, in: &colour, base: nil)
        #expect(colour.monochromeMixer == nil)
        // A paper put back to white is no paper tone.
        StockBuilderControl.paperTone(2).set(80, in: &colour, base: nil)
        #expect(colour.paperTone?.z == 0.8)
        StockBuilderControl.paperTone(2).set(100, in: &colour, base: nil)
        #expect(colour.paperTone == nil)
    }

    /// The colours a hue's track and dot are drawn in are the hue the stock takes: Oklab's, in gamut all the way round.
    @Test func oklabHuesAreTheirNamedColoursInGamut() {
        let red = OklabHue.srgb(CustomStockSpec.Hue.red.center), green = OklabHue.srgb(CustomStockSpec.Hue.green.center)
        let blue = OklabHue.srgb(CustomStockSpec.Hue.blue.center), yellow = OklabHue.srgb(CustomStockSpec.Hue.yellow.center)
        #expect(red.x > red.y && red.x > red.z)
        #expect(green.y > green.x && green.y > green.z)
        #expect(blue.z > blue.x && blue.z > blue.y)
        #expect(yellow.x > yellow.z && yellow.y > yellow.z)
        for degrees in stride(from: Float(0), through: 360, by: 15) {
            let rgb = OklabHue.srgb(degrees)
            #expect(rgb.min() > 0.02 && rgb.max() < 0.999, "\(degrees) degrees leaves sRGB")
        }
        // No chroma is grey.
        let grey = OklabHue.srgb(120, chroma: 0)
        #expect(abs(grey.x - grey.y) < 1e-3 && abs(grey.y - grey.z) < 1e-3)
    }
}

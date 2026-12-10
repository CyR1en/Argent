import Foundation

/// A small CPU prediction of a stock print before grain, sharpening, halation and output conversion.
/// The caller supplies the patch's approximate local tone base; the renderer uses a guided field.
package struct PrintPatchResponse {
    private let stock: Stock
    private let gain: Float
    private let offset: SIMD3<Float>
    private let tone: [SIMD4<Float>]
    /// The gray a burn takes colour toward where it is not the scene's (`PrintTone.stockGray`).
    private let toneGray: SIMD3<Float>?
    private let filter: MonochromeFilter
    private let illuminant: String?
    private let grade: PaperGrade

    package init(stock: Stock, settings: DevelopSettings) throws {
        let stock = (try? stock.resolved(processID: settings.processID, printMediumID: settings.printMediumID)) ?? stock
        self.stock = stock
        illuminant = settings.captureIlluminantID
        filter = settings.monochromeFilter
        grade = settings.paperGrade
        gain = exp2(settings.exposureStops(boxSpeed: stock.boxSpeed))
        offset = settings.printOffset(for: stock)
        tone = settings.tone.isActive ? try settings.tone.table(stock: stock, settings: settings) : []
        toneGray = settings.tone.isActive ? settings.tone.stockGray(stock: stock, settings: settings) : nil
    }

    package func sample(_ rgb: SIMD3<Float>, baseStops: Float) -> (rgb: SIMD3<Float>, clamped: Bool) {
        var scene = rgb
        var adjustment = SIMD4<Float>.zero
        if !tone.isEmpty {
            let t = min(max((baseStops - PrintToneTableInfo.firstStops) / PrintToneTableInfo.stepStops, 0), Float(tone.count - 1))
            let low = min(Int(t), tone.count - 2)
            adjustment = tone[low] + (t - Float(low)) * (tone[low + 1] - tone[low])
            // As `print_tone_colour` in the Metal source: on the light as a share of the stock's own gray where that is not the
            // scene's and the entry has a share of colour to take. Light with none is left as it is, to the bit.
            let gray = adjustment.w > 0 ? toneGray : nil
            if let gray { scene /= gray }
            let y = (scene * Rec2020.luma).sum()
            let spread = (scene.max() - scene.min()) / max(y, 1e-4)
            let x = min(max((spread - 0.5) * 2, 0), 1)
            scene += adjustment.w * (1 - x * x * (3 - 2 * x)) * (SIMD3(repeating: y) - scene)
            if let gray { scene *= gray }
        }
        let exposed = GamutCompression.compress(scene * gain)
        let dye = stock.negativeAmounts(exposed: exposed, filter: filter, illuminantID: illuminant)
        let amounts = stock.paperAmounts(dye + offset + SIMD3(adjustment.x, adjustment.y, adjustment.z), grade: grade)
        if let paper = stock.silverPaper {
            let amount = dye.x + offset.x + adjustment.x
            return (SIMD3(repeating:paper.light(amount:amount,range:stock.densityRange,grade:grade)),false)
        }
        let address = amounts.clamped(lowerBound:.zero,upperBound:.one)
        return (stock.negativeCoordinateSpace == .layerLog ? stock.print.storedSample(address) : stock.print.sample(encoded: address),
                amounts.min() < 0 || amounts.max() > 1)
    }
}

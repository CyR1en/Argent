import ArgentCore
import Foundation
import Testing
@testable import ArgentRoll

@Suite struct HalationDevelopVersionTests {
    private let file = URL(fileURLWithPath: "/tmp/halation-receipt.jpg")
    private let output = OutputSettings()

    private func recipe(halation: Bool, recordedLens: ResolvedLensCorrection?) -> Recipe {
        let stock = Stock(id: "halation-test", displayName: "Halation test", status: "synthetic", boxSpeed: 400,
                          densityRange: 2.5, exposurePerUnit: SIMD3(0.8, 0.85, 0.8),
                          negative: LUT3D.identity(size: 5), print: LUT3D.identity(size: 5),
                          halation: halation ? Stock.Halation(strength: 0.015, greenShare: 0.25, radiusMicrometres: 180) : nil)
        let raw = file.deletingPathExtension().appendingPathExtension("ARW")
        let frame = Frame(id: 0, url: raw, info: ARWFrameInfo())
        var recipe = Recipe(frame: frame, byteCount: 3, stock: stock, stockDigest: stock.digest,
                            roll: RollControls(), own: FrameControls(), grain: output.grain)
        let pins = DecodePins(version: DecodePins.currentVersion, decoderVersion: AppleRawDecoder.pinnedDecoderVersion,
                              baselineExposure: 0, shadowBias: 0, sharpness: 0, boost: 0, boostShadow: 0,
                              gamutMapping: false, highlightRecovery: true, extendedDynamicRange: 1,
                              neutralChromaticity: .init(x: 0.33, y: 0.35), moireReduction: nil, contrast: 0, detail: 0,
                              anchorDecodedMidTone: 0.08, anchorVersion: "1", exposureGainStops: 1,
                              luminanceNoiseReduction: 0.4, colorNoiseReduction: 0.5,
                              lensCorrection: recordedLens == nil, scale: 1, draftMode: false)
        let previousVersion = RenderGraph.version + (recordedLens.map { "+lens-" + $0.digest } ?? "")
        recipe.develops = [.init(date: Date(timeIntervalSince1970: 1000), software: "Argent test", output: output,
                                 file: file.path, width: 10, height: 10, render: recipe.render, decode: pins, readback: nil,
                                 stockDigest: stock.digest, renderVersion: previousVersion)]
        return recipe
    }

    @Test func previousDevelopMatchesOnlyWithHalationOff() {
        let lens = ResolvedLensCorrection.identity
        let off = recipe(halation: false, recordedLens: lens)
        #expect(off.lastDevelopMatches(file: file, output: output, lens: lens))

        var on = recipe(halation: true, recordedLens: lens)
        #expect(!on.lastDevelopMatches(file: file, output: output, lens: lens))
        on.develops[0].renderVersion = RenderGraph.version(for: on.render.settings, lens: lens)
        #expect(on.lastDevelopMatches(file: file, output: output, lens: lens))
    }

    @Test func decoderCorrectedDevelopRequiresTheHalationVersionToo() {
        let lens = ResolvedLensCorrection.identity
        let off = recipe(halation: false, recordedLens: nil)
        #expect(off.lastDevelopMatches(file: file, output: output, lens: lens))

        var on = recipe(halation: true, recordedLens: nil)
        #expect(!on.lastDevelopMatches(file: file, output: output, lens: lens))
        on.develops[0].renderVersion = RenderGraph.version(for: on.render.settings)
        #expect(on.lastDevelopMatches(file: file, output: output, lens: lens))
    }
}

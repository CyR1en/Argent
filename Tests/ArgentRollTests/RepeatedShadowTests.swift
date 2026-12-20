import Foundation
import Testing
@testable import ArgentCore
@testable import ArgentRoll

@Suite struct RepeatedShadowTests {
    private func roll(_ isos: [Int]) throws -> SequenceAims.Input {
        let frames = isos.enumerated().map { i, iso in
            Frame(id: i, url: URL(fileURLWithPath: "/iso/\(i).ARW"), info: ARWFrameInfo(iso: iso))
        }
        let dark = AutoDetailTests.descriptor(low: -3.7, high: -3.3)
        return SequenceAims.Input(frames: frames,
            analyses: Dictionary(uniqueKeysWithValues: frames.map { ($0.url, AutoDetailTests.analysis) }),
            descriptors: Dictionary(uniqueKeysWithValues: frames.map { ($0.url, dark) }),
            stock: try AutoDetailTests.compressedStock(), controls: RollControls())
    }

    private func pair(_ i: Int, _ j: Int) -> SequenceAims.Link {
        let samples = (-4...1).map { SIMD3<Float>(repeating: 0.18 * exp2(Float($0))) }
        return SequenceAims.Link(earlier: i, later: j, shift: 0, lightChange: 0, confidence: 1, overlap: 1,
                                 correlation: 1, earlierSamples: samples, laterSamples: samples,
                                 weights: Array(repeating: 1, count: samples.count))
    }

    @Test func eachStockRevisionKeepsItsOwnShadowProtection() throws {
        var input = try roll([400, 400])
        let a = input.frames[0].url, b = input.frames[1].url
        let other = Stock(id: input.stock.id, displayName: "Earlier print", status: "synthetic", boxSpeed: 400,
                          densityRange: 1.5, negative: .identity(size: 2), print: .identity(size: 17))
        let descriptor = try #require(input.descriptors[a])
        func individual(_ stock: Stock) -> PrintAim {
            AutoDetail.protect(PrintAim(), descriptor: descriptor, analysis: AutoDetailTests.analysis,
                               stock: stock, controls: input.controls, iso: 400)
        }
        let first = individual(input.stock), second = individual(other)
        #expect(first != second)
        input.frameStocks[b] = other
        var aims = [a: PrintAim(), b: PrintAim()]
        SequenceAims.protectAll(in: input, aims: &aims)
        #expect(aims == [a: first, b: second])
    }

    @Test func measuredNeighboursCountOnceAndCannotIncreaseALift() throws {
        let input = try roll([400, 800, 1600])
        let limits = AutoDetail.repeatLiftLimits(in: input, links: [pair(0, 1), pair(0, 1), pair(0, 2)],
                                                 lifts: [0.1875, 0, 0.125])
        #expect(limits[0] == 0.0625)
        #expect(limits[1] == nil)
        let a = input.frames[0].url, b = input.frames[1].url, c = input.frames[2].url
        let prior = PrintAim(dodge: 0.125)
        var same = [a: prior, b: prior, c: prior]
        SequenceAims.protectAll(in: input, aims: &same, repeatLinks: [pair(0, 1), pair(0, 2)])
        let individual = AutoDetail.protect(prior, descriptor: try #require(input.descriptors[a]),
                                            analysis: AutoDetailTests.analysis, stock: input.stock,
                                            controls: input.controls, iso: 400)
        #expect(individual.dodge > prior.dodge)
        #expect(same == [a: individual, b: individual, c: individual])
    }

    @Test func differentNoiseFloorsCannotAddAnIsolatedLiftOrEraseTheOriginalDodge() throws {
        for isos in [[800, 12800], [12800, 800]] {
            let input = try roll(isos)
            let a = input.frames[0].url, b = input.frames[1].url
            let prior = PrintAim(dodge: 0.125)
            var single = [a: prior, b: prior]
            SequenceAims.protectAll(in: input, aims: &single)
            #expect(single[a]?.dodge != single[b]?.dodge)
            var paired = [a: prior, b: prior]
            SequenceAims.protectAll(in: input, aims: &paired, repeatLinks: [pair(0, 1)])
            #expect(paired == [a: prior, b: prior])
        }
    }

    @Test func aSmallerTrialStillHasToProtectThePrint() throws {
        var input = try roll([400, 800, 1600])
        let a = input.frames[0].url, b = input.frames[1].url, c = input.frames[2].url
        input.descriptors[c] = AutoDetailTests.descriptor(low: -3.7, high: -3.3, flat: true)
        var aims = [a: PrintAim(), b: PrintAim(), c: PrintAim()]
        SequenceAims.protectAll(in: input, aims: &aims, repeatLinks: [pair(0, 1), pair(0, 2)])
        let supported = try #require(aims[b]).dodge / 2
        #expect(supported >= AutoDetail.minimumLift)
        let checked = AutoDetail.protect(PrintAim(), descriptor: try #require(input.descriptors[a]),
                                         analysis: AutoDetailTests.analysis, stock: input.stock,
                                         controls: input.controls, iso: 400, maximumLift: supported)
        #expect(aims[a] == checked)
        #expect(checked.dodge <= supported)
        #expect(aims[c]?.dodge == 0)
    }

    @Test func roundingAtTheDodgeLimitDoesNotCancelAFullSixteenth() throws {
        var input = try roll([400, 800])
        let a = input.frames[0].url, b = input.frames[1].url
        input.descriptors[b] = AutoDetailTests.descriptor(low: -3.875, high: -3.375)
        let nearLimit = PrintAim(dodge: Float(0.4375).nextUp)
        var aims = [a: PrintAim(), b: nearLimit]
        SequenceAims.protectAll(in: input, aims: &aims, repeatLinks: [pair(0, 1)])
        #expect(aims[a]?.dodge == 0)
        input.descriptors[a] = AutoDetailTests.descriptor(low: -3.6875, high: -3.1875)
        aims = [a: PrintAim(), b: nearLimit]
        SequenceAims.protectAll(in: input, aims: &aims, repeatLinks: [pair(0, 1)])
        #expect(aims[b]?.dodge == FittedTone.dodgeLimit)
        #expect(aims[a]?.dodge == 0.0625)
    }

    @Test func aChangeOfLightCompositionMeterOrPrintLeavesIndependentLiftsAlone() throws {
        let input = try roll([400, 800])
        let a = input.frames[0].url
        func eligible(_ sample: SequenceAims.Input, _ link: SequenceAims.Link) -> Bool {
            !AutoDetail.repeatLiftLimits(in: sample, links: [link], lifts: [0.125, 0]).isEmpty
        }
        let match = pair(0, 1)
        #expect(eligible(input, match))
        #expect(!eligible(try roll([400, 400]), match))
        var edited = input
        edited.frameControls[a] = FrameControls(stock: "other")
        #expect(!eligible(edited, match))
        edited = input
        edited.frameStocks[a] = input.stock
        #expect(!eligible(edited, match))
        edited = input
        edited.analyses[a]?.asShotTemperature = 3500
        #expect(!eligible(edited, match))
        edited = input
        edited.analyses[a]?.faces = [FaceMeasure(box: [0.2, 0.2, 0.2, 0.2], levelStops: 0, area: 0.04)]
        #expect(!eligible(edited, match))
        edited = input
        edited.descriptors[a]?.noise = DecodedNoise(read: SIMD3(repeating: 0.01), shot: .zero)
        #expect(!eligible(edited, match))
        var moved = match
        moved.lightChange = 0.25
        #expect(!eligible(input, moved))
        moved = match
        moved.shift = -0.25
        #expect(!eligible(input, moved))
        moved = match
        moved.overlap = 0.8
        #expect(!eligible(input, moved))
        moved = match
        moved.correlation = 0.8
        #expect(!eligible(input, moved))
    }
}

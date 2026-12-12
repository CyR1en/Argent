import ArgentCore
import Foundation
import Testing
@testable import ArgentRoll

@Suite struct AutoDecisionFailureTests {
    private static let stock = Stock(id: "failure", displayName: "Failure", status: "synthetic", boxSpeed: 400,
                                     densityRange: 2.5, exposurePerUnit: SIMD3(0.8, 0.85, 0.8),
                                     negative: .identity(size: 5), print: .identity(size: 5))
    private static let frames = (0..<2).map { index in
        Frame(id: index, url: URL(fileURLWithPath: "/roll/frame-\(index).ARW"),
              info: ARWFrameInfo(captureDate: Date(timeIntervalSince1970: Double(index)),
                                 exposureTime: 1 / 64, fNumber: 4, iso: 100, flashFired: false))
    }

    private var snapshot: AutoDecisions.Snapshot {
        let frames = Self.frames
        let analyses = [
            frames[0].url: ExposureAnalysis(meanStops: -1, validWeight: 1, grayEstimate: [0, 0, 0]),
            frames[1].url: ExposureAnalysis(meanStops: 3, validWeight: 1, grayEstimate: [1, 0, -1]),
        ]
        let input = SequenceAims.Input(frames: frames, analyses: analyses, descriptors: [:], stock: Self.stock,
                                       controls: RollControls(), frameControls: [frames[0].url: FrameControls(labBalance: .warm)])
        return AutoDecisions.Snapshot(input: input, stockDigest: Self.stock.digest, identities: [:])
    }

    @Test(arguments: SequenceAims.Method.allCases)
    func aFailedOutlierCannotMoveItsNeighbor(_ method: SequenceAims.Method) {
        var roll = snapshot
        let failed = Self.frames[1].url
        roll.failed.insert(failed)
        let stale = AutoDecisions.decide(roll, method: method)
        roll.input.analyses[failed] = nil
        let clean = AutoDecisions.decide(roll, method: method)
        #expect(stale == clean)
        #expect(stale.failed == [failed])
        #expect(stale.aims[failed] == PrintAim())
    }

    @Test func aFailedFlashStillSeparatesTheSurroundingCaptures() {
        var roll = snapshot
        var info = Self.frames[0].info
        info.flashFired = true
        let flash = Frame(id: 1, url: URL(fileURLWithPath: "/roll/flash.ARW"), info: info)
        roll.input.frames = [Self.frames[0], flash, Self.frames[1].renumbered(2)]
        roll.failed = [flash.url]
        let decision = AutoDecisions.decide(roll)
        for frame in Self.frames {
            #expect(decision.aims[frame.url] == AutoPrint.aim(roll.input.analyses[frame.url]))
        }
    }

    @Test(arguments: [SequenceAims.Method.smoothing, .render, .sequenceConsistent, .hybrid])
    func aFailedFrameCannotFormOrReuseALink(_ method: SequenceAims.Method) throws {
        var roll = snapshot
        let scene = SequenceScenes.descriptor(stops: SequenceScenes.texture(1))
        for frame in Self.frames { roll.input.descriptors[frame.url] = scene }
        let links = AutoDecisions.resolveLinks(of: roll, method: method)
        try #require(links.count == 1)

        let failed = Self.frames[1].url
        roll.failed.insert(failed)
        #expect(AutoDecisions.resolveLinks(of: roll, method: method).isEmpty)
        let cached = AutoDecisions.decide(roll, links: links, method: method)
        roll.input.analyses[failed] = nil
        #expect(cached == AutoDecisions.decide(roll, method: method))
    }
}

import ArgentCore
import Foundation
import Testing
@testable import ArgentRoll

@Suite struct RepeatColorTests {
    private typealias S = SequenceAims

    private func series(_ direction: SIMD2<Float> = SIMD2(1, -1)) throws -> (S.Input, S.Link) {
        let frames = [400, 800, 1600].enumerated().map { i, iso in
            var info = ARWFrameInfo(captureDate: Date(timeIntervalSince1970: Double(i * 2)),
                                    exposureTime: 1.0 / Double(iso), fNumber: 4, iso: iso,
                                    flashFired: false, exposureBias: 0)
            info.model = "Test"
            return Frame(id: i, url: URL(fileURLWithPath: "/series/\(i).ARW"), info: info)
        }
        var roll = S.Input(frames: frames, analyses: [:], descriptors: [:],
                           stock: try AutoDetailTests.compressedStock(), controls: RollControls())
        for (frame, amount) in zip(frames, [Float(0), 0.014, 0.04]) {
            let cast = AutoBalance.cast(redBlue: direction.x * amount, greenMagenta: direction.y * amount)
            var a = ExposureAnalysis(meanStops: 0, validWeight: 1, faces: [])
            a.grayEstimate = [cast.x, cast.y, cast.z]
            a.asShotTemperature = 5400
            roll.analyses[frame.url] = a
            let gain = SIMD3(exp2(cast.x), exp2(cast.y), exp2(cast.z))
            roll.descriptors[frame.url] = SequenceScenes.descriptor(width: 24, height: 16,
                stops: SequenceScenes.texture(72), tint: { _ in gain })
        }
        let samples = [SIMD3<Float>](repeating: SIMD3(repeating: 0.18), count: 8)
        var link = S.Link(earlier: 0, later: 1, shift: 0, lightChange: 0, confidence: 1, overlap: 1, correlation: 1,
                          earlierSamples: samples, laterSamples: samples, weights: samples.map { _ in 1 })
        link.castChange = direction * 0.014
        return (roll, link)
    }

    private let prior = PrintAim(level: 0.13, burn: 0.22, dodge: 0.07)

    private func result(_ roll: S.Input, _ link: S.Link) throws -> PrintAim {
        var aims = Dictionary(uniqueKeysWithValues: roll.frames.map { ($0.url, prior) })
        S.restoreRepeatColor(roll, links: [link], aims: &aims)
        return try #require(aims[URL(fileURLWithPath: "/series/2.ARW")])
    }

    @Test func isolatedEndpointCanKeepOnlyItsOwnGrayOnEitherAxisInEitherDirection() throws {
        for direction: SIMD2<Float> in [SIMD2(1, -1), SIMD2(-1, 1)] {
            var (roll, link) = try series(direction)
            let corrected = try result(roll, link)
            let axes = AutoBalance.axes(corrected.cast)
            #expect(abs(axes.redBlue - direction.x * 0.04) < 1e-6)
            #expect(abs(axes.greenMagenta - direction.y * 0.04) < 1e-6)
            var rest = corrected
            rest.cast = .zero
            #expect(rest == prior)
            roll.frames.reverse()
            link.earlier = 1
            link.later = 2
            link.castChange = -link.castChange
            #expect(try result(roll, link) == corrected)
        }
    }

    @Test func oneContradictoryRegionVetoesOnlyTheUnsupportedAxis() throws {
        var (roll, link) = try series()
        let c = roll.frames[2].url
        var d = try #require(roll.descriptors[c])
        for y in 0..<4 {
            for x in 0..<6 {
                d.rgb[3 * (y * d.width + x) + 1] *= exp2(Float(0.08))
            }
        }
        roll.descriptors[c] = d
        let axes = AutoBalance.axes(try result(roll, link).cast)
        #expect(abs(axes.redBlue - 0.04) < 1e-6)
        #expect(abs(axes.greenMagenta) < 1e-6)
    }

    @Test func aNonuniformShiftStaysUnlinkedAndCannotChangeTheOtherPrints() throws {
        var (roll, link) = try series(SIMD2(0, -1))
        let a = roll.frames[0], b = roll.frames[1], c = roll.frames[2]
        // Two earlier observations keep the median gray at zero.
        for id in [-1, -2] {
            let frame = Frame(id: id, url: URL(fileURLWithPath: "/series/\(id).ARW"), info: a.info)
            roll.frames.insert(frame, at: 0)
            roll.analyses[frame.url] = roll.analyses[a.url]
        }
        link.earlier = 2
        link.later = 3
        var patches = SequenceEvidence.Patches()
        let first = try #require(roll.descriptors[b.url])
        var last = try #require(roll.descriptors[c.url])
        for y in 0..<last.height {
            for x in 0..<last.width {
                let k = 3 * (y * last.width + x)
                let tile = (y / 4) * 4 + x / 6
                if tile == 5 { last.rgb[k + 1] *= exp2(Float(-0.15)) }
                patches.tiles.append(tile)
                patches.a.append(SIMD3(first.rgb[k], first.rgb[k + 1], first.rgb[k + 2]))
                patches.b.append(SIMD3(last.rgb[k], last.rgb[k + 1], last.rgb[k + 2]))
            }
        }
        #expect(SequenceEvidence.measuredShift(patches, expected: 0) == nil)
        roll.descriptors[c.url] = last
        let result = S.resolve(roll, links: [link], method: .hybrid, parameters: AutoDecisions.parameters)
        #expect(result.links == [link])
        let end = try #require(result.aims[c.url])
        #expect(abs(AutoBalance.axes(end.cast).greenMagenta + 0.04) < 1e-6)
        roll.descriptors[c.url] = first
        let uncorrected = S.resolve(roll, links: [link], method: .hybrid, parameters: AutoDecisions.parameters)
        #expect(result.aims[a.url] == uncorrected.aims[a.url])
        #expect(result.aims[b.url] == uncorrected.aims[b.url])
        #expect(end.level == uncorrected.aims[c.url]?.level)
        #expect(uncorrected.aims[c.url]?.cast == .zero)
    }

    @Test func noRestorationWithoutASharedTexturedViewAndSufficientShift() throws {
        var (roll, link) = try series()
        let b = roll.frames[1].url, c = roll.frames[2].url
        var small = try #require(roll.descriptors[b])
        // Both axes move the right way but by less than half the proposed step.
        for k in stride(from: 0, to: small.rgb.count, by: 3) {
            small.rgb[k] *= exp2(Float(0.005))
            small.rgb[k + 1] *= exp2(Float(-0.005))
        }
        roll.descriptors[c] = small
        #expect(try result(roll, link) == prior)
        roll.descriptors[c] = SequenceScenes.descriptor(width: 24, height: 16, stops: SequenceScenes.texture(83))
        #expect(try result(roll, link) == prior)
        roll.descriptors[b] = SequenceScenes.descriptor(width: 24, height: 16, stops: { _ in 0 })
        roll.descriptors[c] = SequenceScenes.descriptor(width: 24, height: 16, stops: { _ in 0 },
                                                        tint: { _ in SIMD3(1.04, 0.97, 1) })
        #expect(try result(roll, link) == prior)
        roll.descriptors[c]?.rgb.removeLast()
        #expect(try result(roll, link) == prior)
    }

    @Test func noChangeAcrossCaptureEditOrPortraitBoundaries() throws {
        let (initial, link) = try series()
        let frame = initial.frames[2], c = frame.url
        for change in 0..<9 {
            var roll = initial, info = frame.info
            switch change {
            case 0: info.flashFired = true
            case 1: info.flashFired = nil
            case 2: info.exposureBias = 1
            case 3: info.exposureTime = 0.05
            case 4: roll.confirmedBracketMembers.insert(c)
            case 5: roll.frameControls[c] = FrameControls(stock: "other")
            case 6: roll.analyses[c]?.asShotTemperature = 5200
            case 7: roll.analyses[c]?.faces = [FaceMeasure(box: [0, 0, 1, 1], levelStops: 0, area: 1)]
            default: roll.analyses[c]?.grayEstimate = []
            }
            roll.frames[2] = Frame(id: frame.id, url: c, info: info)
            #expect(try result(roll, link) == prior)
        }
    }
}

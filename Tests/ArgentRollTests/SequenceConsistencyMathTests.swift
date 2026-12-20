import ArgentCore
import Foundation
import simd
import Testing
@testable import ArgentRoll

@Suite struct SequenceConsistencyMathTests {
    typealias S = SequenceAims
    typealias E = SequenceEvidence

    private let stock = Stock(id: "sequence", displayName: "Sequence", status: "synthetic", boxSpeed: 400,
                              densityRange: 2.5, exposurePerUnit: SIMD3(0.8, 0.85, 0.8),
                              negative: .identity(size: 9), print: .identity(size: 9))

    private func frame(_ i: Int, ev: Double = 10, focal: Double = 24, flash: Bool = false, bias: Double = 0) -> Frame {
        var lens = LensMetadata()
        lens.focalLength = focal
        let info = ARWFrameInfo(captureDate: Date(timeIntervalSince1970: Double(i * 5)), exposureTime: 16 / exp2(ev),
                                fNumber: 4, iso: 100, flashFired: flash, lensMetadata: lens, exposureBias: bias)
        return Frame(id: i, url: URL(fileURLWithPath: "/roll/seq-\(i).ARW"), info: info)
    }

    private func face(_ area: Float, level: Float = -1) -> FaceMeasure {
        FaceMeasure(box: [0.4, 0.4, 0.2, 0.2], levelStops: level, area: area, skin: [0.3,0.2,0.1],
                    skinArea: area, confidence: 1, clipped: 0)
    }

    private func analysis(_ mean: Float = 0, _ faces: [FaceMeasure] = []) -> ExposureAnalysis {
        ExposureAnalysis(meanStops: mean, validWeight: 1, faces: faces)
    }

    private func input(_ frames: [Frame], _ analyses: [ExposureAnalysis]) -> S.Input {
        S.Input(frames: frames, analyses: Dictionary(uniqueKeysWithValues: zip(frames.map(\.url), analyses)),
                descriptors: [:], stock: stock, controls: RollControls())
    }

    private func link(_ i: Int, _ j: Int, shift: Float = 0) -> S.Link {
        let values: [SIMD3<Float>] = [0.03, 0.10, 0.22, 0.52].map { SIMD3(repeating: $0) }
        var e = S.Link(earlier: i, later: j, shift: shift, lightChange: 0, confidence: 1, overlap: 1, correlation: 1,
                       earlierSamples: values, laterSamples: values.map { $0 * exp2(shift) }, weights: [1,1,1,1])
        e.regions = [0,3,12,15]
        return e
    }

    @Test func isolatedReturnsOriginalFloatBitsAtTheDecisionEntryPoint() {
        let frames = [frame(0), frame(1, ev: 8), frame(2)], analyses = [analysis(-1), analysis(0, [face(0.0019)]), analysis(1.2)]
        let roll = input(frames, analyses)
        let snapshot = AutoDecisions.Snapshot(input: roll, stockDigest: stock.digest, identities: [:])
        let result = AutoDecisions.decide(snapshot, method: .sequenceConsistent)
        for (frame, a) in zip(frames, analyses) {
            #expect(result.aims[frame.url]?.level.bitPattern == AutoPrint.levelStops(a).bitPattern)
        }
    }

    @Test func facePriorIsContinuousAndRejectsBystanders() {
        let portrait = face(0.02)
        for area: Float in [0.0013, 0.0019, 0.0020] {
            let bystander = face(area, level: -3)
            #expect(S.faceContribution(analysis(0, [bystander])) == 0)
            #expect(S.faceContribution(analysis(0, [portrait, bystander])).bitPattern ==
                    S.faceContribution(analysis(0, [portrait])).bitPattern)
        }
        #expect(abs(S.faceContribution(analysis(0, [portrait])) + 0.451) < 1e-7)
        var missing = portrait
        missing.clipped = nil
        #expect(S.faceContribution(analysis(0, [face(0), missing])) == 0)
        missing.clipped = .nan
        #expect(S.faceContribution(analysis(0, [missing])) == 0)
        #expect(S.faceContribution(analysis(0, [face(0.002001)])) == 0 ||
                abs(S.faceContribution(analysis(0, [face(0.002001)]))) < 1e-5)
    }

    @Test func renderedLinksUseEachRevisionOfTheSameStock() throws {
        let frames = [frame(0), frame(1)]
        let a = frames[0].url, b = frames[1].url
        let other = Stock(id: stock.id, displayName: stock.displayName, status: stock.status, boxSpeed: stock.boxSpeed,
                          densityRange: stock.densityRange, negative: .identity(size: 9), print: .neutralPrint(size: 9))
        var roll = input(frames, [analysis(), analysis()])
        let aim = PrintAim(burn: 0.4, dodge: 0.1)
        let aims = [a: aim, b: aim]
        func response(_ input: S.Input) throws -> S.RenderedLink {
            try #require(S.renderedLinks(input, links: [link(0, 1)], aims: aims).first)
        }
        let first = try response(roll).earlier
        roll.stock = other
        let second = try response(roll).later
        #expect(first != second)
        roll.frameStocks[a] = stock
        let mixed = try response(roll)
        #expect(mixed.earlier == first)
        #expect(mixed.later == second)
    }

    @Test func cachedAndNewPrintsStayInLinkOrderAcrossBatches() throws {
        let frames = (0..<10).map { frame($0) }
        let roll = input(frames, frames.map { _ in analysis() })
        let aims = [frames[9].url: PrintAim(level: 0.25, burn: 0.4),
                    frames[3].url: PrintAim(level: -0.125, dodge: 0.1),
                    frames[0].url: PrintAim(level: 0.5)]
        let a = link(9, 3), b = link(3, 0, shift: 0.25), missing = link(5, 9)
        func render(_ edges: [S.Link]) -> [S.RenderedLink] {
            S.renderedLinks(roll, links: edges, aims: aims, maximumMove: 0.125)
        }
        let first = try #require(render([a]).first)
        let second = try #require(render([b]).first)
        let batchA = Array(repeating: a, count: 255) + [missing]
        let batchB = Array(repeating: b, count: 255) + [missing]
        // The last batch must use only cached prints, with no live slots from either prior batch.
        let result = render(batchA + batchB + [b, missing, a])
        try #require(result.count == 512)
        for (i, response) in result.enumerated() {
            let expected = i < 255 || i == 511 ? first : second
            #expect(response.link == expected.link)
            #expect(response.earlier == expected.earlier)
            #expect(response.later == expected.later)
        }
    }

    @Test func physicalResponseUsesEachFramesSettingsAndLocalBase() throws {
        var roll = input([frame(0), frame(1)], [analysis(), analysis()])
        let b = roll.frames[1].url, a = roll.frames[0].url
        let process = ProcessVariant(id: "push", displayName: "Push", provenance: "synthetic", densityRange: 1.8,
                                     negative: .identity(size: 7))
        let medium = PrintMediumVariant(id: "paper", displayName: "Paper", medium: .reflection,
                                        print: .identity(size: 7), exposurePerUnit: SIMD3(0.9, 0.7, 1))
        let base = Stock(id: "other", displayName: "Other", status: "synthetic", boxSpeed: 200, densityRange: 2.4,
                         negative: .identity(size: 5), print: .identity(size: 5), manifestSchema: 3,
                         processVariants: [process], printVariants: [medium])
        let other = try base.resolved(processID: process.id, printMediumID: medium.id)
        roll.frameStocks[b] = other
        roll.frameControls[b] = FrameControls(ratedAt: .oneStopOver)
        let aims = [a: PrintAim(cast: SIMD3(0.4,0,-0.4), burn: 1.2, dodge: 0.45, indoorBalance: 0.9),
                    b: PrintAim(cast: SIMD3(0.8,0,-0.8), burn: 0.45, dodge: 0.25, indoorBalance: 0.6)]
        var edge = link(0,1)
        edge.earlierSamples = [0.008,0.045,0.30,0.96].map { SIMD3(repeating: $0) }
        edge.laterSamples = edge.earlierSamples
        edge.earlierBaseStops = [-2.75,-1.5,1.5,2.75]
        edge.laterBaseStops = [-3,-2,1.25,2.5]
        let response = try #require(S.renderedLinks(roll, links: [edge], aims: aims).first)
        for (url, actual) in [(a,response.earlier),(b,response.later)] {
            let effective = roll.frameStocks[url] ?? stock
            for level: Float in [-0.75,0,0.625] {
                var aim = try #require(aims[url]); aim.level = level
                let settings = roll.controls(for: url).settings(for: effective, aim: aim)
                let patch = try PrintPatchResponse(stock: effective, settings: settings)
                let bases = url == a ? edge.earlierBaseStops : edge.laterBaseStops
                let expected = zip(edge.earlierSamples,bases).map {
                    let rgb = patch.sample($0, baseStops: $1).rgb
                    return S.lightness(simd_dot(rgb, Rec2020.luma))
                }.reduce(0,+) / 4
                #expect(abs(actual.lightness(at: level) - expected) < 0.0001)
            }
        }
        #expect(response.earlier.lightness != response.later.lightness)
    }

    @Test(.enabled(if: RollControlsTests.bakedStock != nil))
    func physicalResponseFollowsATungstenStocksOwnGrayUnderTheToneStep() throws {
        let stocks = StockLibrary.load(from: try #require(RollControlsTests.bakedStock).deletingLastPathComponent()).stocks
        let tungsten = try #require(stocks.first { $0.id == "cinestill-800t" })
        let gray = try #require(tungsten.exposureTransform?.nativeReferenceGray)
        #expect(gray != SIMD3(repeating: 1), "a tungsten stock's own gray is not the scene's")
        var roll = input([frame(0), frame(1)], [analysis(), analysis()])
        let a = roll.frames[0].url, b = roll.frames[1].url
        roll.frameStocks[a] = tungsten
        roll.frameStocks[b] = tungsten
        let reference = RollControls.referenceCast(for: tungsten)
        let aims = [a: PrintAim(cast: reference, burn: 1.0, dodge: 0.4), b: PrintAim(cast: reference * 0.5, burn: 0.45, dodge: 0.25)]
        var edge = link(0, 1)
        edge.earlierSamples = [0.008, 0.045, 0.30, 0.96].map { gray * $0 }
        edge.laterSamples = [0.008, 0.045, 0.30, 0.96].map { gray * SIMD3(1.12, 1, 0.82) * $0 }
        edge.earlierBaseStops = [-2.75, -1.5, 1.5, 2.75]
        edge.laterBaseStops = [-3, -2, 1.25, 2.5]
        let response = try #require(S.renderedLinks(roll, links: [edge], aims: aims).first)
        for (url, actual, samples, bases) in [(a, response.earlier, edge.earlierSamples, edge.earlierBaseStops),
                                              (b, response.later, edge.laterSamples, edge.laterBaseStops)] {
            for level: Float in [-0.75, 0, 0.625] {
                var aim = try #require(aims[url]); aim.level = level
                let settings = roll.controls(for: url).settings(for: tungsten, aim: aim)
                #expect(settings.tone.version == PrintTone.currentVersion && settings.tone.isActive)
                let patch = try PrintPatchResponse(stock: tungsten, settings: settings)
                let expected = zip(samples, bases).map {
                    S.lightness(simd_dot(patch.sample($0, baseStops: $1).rgb, Rec2020.luma))
                }.reduce(0, +) / 4
                #expect(abs(actual.lightness(at: level) - expected) < 0.0001, "\(url.lastPathComponent) at \(level): \(actual.lightness(at: level)) against \(expected)")
            }
        }
    }

    @Test func photometryRejectsEmptyChromaAndNegativeTail() {
        func patches(_ shifts: [Float], _ rgb: SIMD3<Float>) -> E.Patches {
            var p = E.Patches()
            for t in [0,3,12,15] {
                for r in shifts {
                    p.a.append(rgb); p.b.append(rgb * exp2(r)); p.tiles.append(t)
                }
            }
            return p
        }
        #expect(E.measuredShift(patches([0,0,0,0], SIMD3(0.2,0.2,0)), expected: 0) == nil)
        #expect(E.measuredShift(patches([-3,0,0,0], SIMD3(repeating: 0.18)), expected: 0) == nil)
        #expect(E.measuredShift(patches([2,2,2,2], SIMD3(repeating: 0.18)), expected: 2)?.light == 2)
        var local = patches([0,0,0,0], SIMD3(repeating: 0.18))
        for i in local.tiles.indices where local.tiles[i] == 3 { local.b[i].x *= exp2(0.17) }
        #expect(E.measuredShift(local, expected: 0) == nil)
    }

    @Test func aRepeatNeedsSpatialAgreementOnEachColorAxis() throws {
        func change(_ agreeing: Int, green: Float) throws -> SIMD2<Float> {
            var patches = E.Patches()
            for tile in 0..<16 {
                let tint = tile < agreeing ? green : -green
                let gain = SIMD3(exp2(Float(-0.008)), exp2(tint), exp2(Float(0.008)))
                for y: Float in [0.03, 0.10, 0.22, 0.52] {
                    patches.a.append(SIMD3(repeating: y))
                    patches.b.append(y * gain)
                    patches.tiles.append(tile)
                }
            }
            return try #require(E.measuredShift(patches, expected: 0)).cast
        }
        let supported = try change(14, green: 0.02)
        #expect(abs(supported.x + 0.016) < 0.00001 && abs(supported.y - 0.02) < 0.00001)
        let mixed = try change(13, green: 0.02)
        #expect(mixed.x == supported.x && mixed.y == 0)
        #expect(try change(16, green: 0.001).y == 0)
        #expect(try change(16, green: -0.07).y == 0)
    }

    private func repeatInput(iso: Int = 800, model: String = "A") -> S.Input {
        func shot(_ i: Int, _ gain: Int, _ body: String) -> Frame {
            let f = frame(i)
            var info = f.info
            info.model = body
            info.iso = gain
            info.exposureTime = info.exposureTime.map { $0 * 100 / Double(gain) }
            return Frame(id: i, url: f.url, info: info)
        }
        var first = analysis(), last = analysis()
        first.grayEstimate = [0.01, -0.01, -0.01]
        last.grayEstimate = [-0.01, 0.03, 0.01]
        first.asShotTemperature = 5400
        last.asShotTemperature = 5400
        return input([shot(0, 100, "A"), shot(1, iso, model)], [first, last])
    }

    @Test func verifiedIsoRepeatRestoresOnlyTheSmallerSupportedColorDifference() throws {
        let roll = repeatInput(), a = roll.frames[0].url, b = roll.frames[1].url
        let original = [a: PrintAim(level: 0.2, burn: 0.4), b: PrintAim(level: -0.1, dodge: 0.3)]
        var edge = link(0, 1)
        edge.castChange = SIMD2(-0.02, 0.048)
        var aims = original
        S.restoreRepeatColor(roll, links: [edge, edge], aims: &aims)
        let first = AutoBalance.axes(try #require(aims[a]).cast)
        let last = AutoBalance.axes(try #require(aims[b]).cast)
        #expect(abs(first.redBlue - 0.01) < 1e-6 && abs(last.redBlue + 0.01) < 1e-6)
        #expect(abs(first.greenMagenta + 0.01) < 1e-6 && abs(last.greenMagenta - 0.03) < 1e-6)
        for url in [a, b] { aims[url]?.cast = .zero }
        #expect(aims == original)

        var weaker = edge
        weaker.castChange = SIMD2(-0.01, 0.025)
        var reversed = original
        S.restoreRepeatColor(roll, links: [edge, weaker, edge], aims: &aims)
        S.restoreRepeatColor(roll, links: [weaker, edge], aims: &reversed)
        #expect(aims == reversed)
        let delta = RepeatColor.axes(try #require(aims[b]).cast) - RepeatColor.axes(try #require(aims[a]).cast)
        #expect(abs(delta.x + 0.01) < 1e-6 && abs(delta.y - 0.025) < 1e-6)
    }

    @Test func linkedIsoCorrectionsStayOrderedAndBoundedInBothDirections() throws {
        try checkRepeats([-0.002, 0.018, 0.043, 0.052, 0.083],
                         observed: [(0, 1, 0.02), (1, 2, 0.024), (2, 3, 0.005), (3, 4, 0.03)],
                         expected: [-0.002, 0.018, 0.042, 0.047, 0.05])
    }

    @Test func overlappingIsoPairsRespectEveryMeasuredDifference() throws {
        try checkRepeats([-0.02, 0.01, 0.02], observed: [(0, 1, 0.005), (0, 2, 0.04)],
                         expected: [-0.005 * 2 / 3, 0.005 / 3, 0.02])
        try checkRepeats([0.002, 0.018, 0.03, 0.04],
                         observed: [(0, 1, 0.016), (1, 2, 0.012), (0, 2, 0.005), (1, 3, 0.006)],
                         expected: [0, 0.005, 0.005, 0.011])
    }

    private func checkRepeats(_ offsets: [Float], observed: [(Int, Int, Float)], expected: [Float]) throws {
        for reverse in [false, true] {
            let ids = reverse ? Array(offsets.indices.reversed()) : Array(offsets.indices)
            let frames = ids.map { i in
                let f = frame(i)
                var info = f.info
                info.model = "A"
                info.iso = 100 << i
                return Frame(id: i, url: f.url, info: info)
            }
            let roll = input(frames, ids.map { i in
                var a = analysis()
                a.grayEstimate = [offsets[i] / 2, -offsets[i], -offsets[i] / 2]
                a.asShotTemperature = 5400
                return a
            })
            let links = observed.map { i, j, value in
                var pair = reverse ? link(ids[j], ids[i]) : link(i, j)
                let step = reverse ? -value : value
                pair.castChange = SIMD2(step, -step)
                return pair
            }
            var aims = Dictionary(uniqueKeysWithValues: frames.map { ($0.url, PrintAim()) })
            var shuffled = aims
            S.restoreRepeatColor(roll, links: links, aims: &aims)
            S.restoreRepeatColor(roll, links: Array(links.reversed()) + [links[0]], aims: &shuffled)
            #expect(aims == shuffled)
            for (frame, i) in zip(frames, ids) {
                let color = AutoBalance.axes(try #require(aims[frame.url]).cast)
                #expect(abs(color.redBlue - expected[i]) < 1e-6)
                #expect(abs(color.greenMagenta + expected[i]) < 1e-6)
            }
        }
    }

    @Test func aRepeatCannotOverrideAConflictOrAnExistingColorDecision() {
        let roll = repeatInput(), a = roll.frames[0].url, b = roll.frames[1].url
        let original = [a: PrintAim(), b: PrintAim()]
        var edge = link(0, 1)
        edge.castChange = SIMD2(-0.02, 0.03)
        func unchanged(_ input: S.Input, _ link: S.Link, _ base: [URL: PrintAim]) -> Bool {
            var aims = base
            S.restoreRepeatColor(input, links: [link], aims: &aims)
            return aims == base
        }
        #expect(unchanged(repeatInput(iso: 100), edge, original))
        #expect(unchanged(repeatInput(model: "B"), edge, original))
        var changed = roll
        changed.analyses[b]?.asShotTemperature = 5100
        #expect(unchanged(changed, edge, original))
        changed = roll
        changed.analyses[b]?.faces = [face(0.1)]
        #expect(unchanged(changed, edge, original))
        changed = roll
        changed.analyses[b] = changed.analyses[a]
        #expect(unchanged(changed, edge, original))
        var conflict = edge
        conflict.castChange = -edge.castChange
        #expect(unchanged(roll, conflict, original))
        conflict = edge
        conflict.overlap = 0.7
        #expect(unchanged(roll, conflict, original))
        conflict = edge
        conflict.lightChange = 0.25
        #expect(unchanged(roll, conflict, original))
        var prior = original
        prior[a]?.cast = SIMD3(0.01, 0, -0.01)
        #expect(unchanged(roll, edge, prior))
    }

    @Test func captureIntentAndMeasuredCyclesCutLinks() {
        let a = frame(0), b = frame(1, bias: 0.011), flash = frame(2, flash: true)
        #expect(E.captureBoundary(a,b,confirmed: []))
        #expect(!E.captureBoundary(a,frame(1, bias: 0.01),confirmed: []))
        #expect(E.captureBoundary(flash,frame(3, flash: true),confirmed: []))
        #expect(E.captureBoundary(a,frame(1),confirmed: [a.url]))
        let good = [link(0,1,shift: 1), link(1,2,shift: 1), link(0,2,shift: 2)]
        #expect(E.cycleChecked(good) == good)
        var bad = good
        bad[2].shift += 0.201
        #expect(E.cycleChecked(bad).isEmpty)
        var crop = a.info
        crop.lensMetadata.crop = .apsC
        #expect(E.focalRatio(a.info, crop) == 1.5)
        #expect(E.focalRatio(a.info, b.info) == 1)
    }

    @Test func aSkinCheckRejectsOnlyTheGroupWithTheFailedStockRevision() throws {
        let frames = [frame(0), frame(1), frame(2), frame(3)]
        let a = frames[0].url, b = frames[1].url, c = frames[2].url, d = frames[3].url
        let portrait = analysis(0, [face(0.02)])
        var roll = input(frames, Array(repeating: portrait, count: frames.count))
        func constantPrint(_ value: Float) throws -> Stock {
            Stock(id: stock.id, displayName: stock.displayName, status: stock.status, boxSpeed: stock.boxSpeed,
                  densityRange: stock.densityRange, negative: stock.negative,
                  print: try LUT3D(size: 2, values: Array(repeating: value, count: 24)))
        }
        let warm = PrintAim(cast: SIMD3(0.05, 0, -0.05)), cool = PrintAim(cast: SIMD3(-0.05, 0, 0.05))
        let own = [a: warm, b: cool, c: warm, d: cool]
        roll.stock = try constantPrint(0.4)
        let edges = [link(0, 1), link(2, 3)]
        var expected = S.sharedColor(roll, links: edges, own: own)
        #expect(expected[a] == expected[b] && expected[c] == expected[d])
        roll.frameStocks[b] = try constantPrint(0)
        expected[a] = warm
        expected[b] = cool
        #expect(S.sharedColor(roll, links: edges, own: own) == expected)
    }

    @Test func uniformNeutralTilesShareColorWhileMixedTilesAndStableSkinAbstain() throws {
        let fs = [frame(0, ev: 7), frame(1, ev: 7)]
        var warm = analysis()
        warm.asShotTemperature = 3200
        let roll = input(fs, [analysis(), warm]), a = fs[0].url, b = fs[1].url
        let own = [a: PrintAim(cast: SIMD3(0.20,0,-0.20)), b: PrintAim(cast: SIMD3(0.42,0,-0.42), indoorBalance: 0.8)]
        var edge = link(0,1)
        let neutral = SIMD3<Float>(exp2(0.3), 1, exp2(-0.3))
        edge.earlierSamples = edge.earlierSamples.map { $0 * neutral }
        edge.laterSamples = edge.earlierSamples
        let shared = S.sharedColor(roll, links: [edge], own: own)
        #expect(shared[a]?.cast == shared[b]?.cast)
        #expect(shared[a]?.indoorBalance == 0.5 && shared[b]?.indoorBalance == 0.5)
        let skin = input(fs,[analysis(), analysis(0, [face(0.02)])])
        #expect(S.sharedColor(skin, links: [edge], own: own) == own)
        for i in [2,3] {
            edge.earlierSamples[i].x *= exp2(0.4); edge.laterSamples[i].x *= exp2(0.4)
        }
        #expect(S.sharedColor(roll, links: [edge], own: own) == own)
        #expect(S.resolve(roll, links: [edge], method: .sequenceConsistent, parameters: .frozenRender).links.count == 1)
    }

    @Test func matchedSurfacesCannotSplitFramesWithTheSameMeasuredWhiteBalance() {
        let frames = (0..<4).map { frame($0) }
        var measured = analysis()
        measured.grayEstimate = [0, 0, 0]
        measured.asShotTemperature = 5500
        let roll = input(frames, Array(repeating: measured, count: frames.count))
        let own = roll.analyses.mapValues { AutoPrint.aim($0) }
        var links = [link(0, 1), link(2, 3)]
        for i in links.indices {
            let tint: Float = i == 0 ? 0.2 : -0.2
            let surface = SIMD3<Float>(exp2(tint), 1, exp2(-tint))
            links[i].earlierSamples = links[i].earlierSamples.map { $0 * surface }
            links[i].laterSamples = links[i].earlierSamples
        }
        #expect(S.sharedColor(roll, links: links, own: own) == own)
        #expect(S.sharedColor(roll, links: links.reversed(), own: own) == own)
    }

    @Test func anOverlapCanRecoverItsOwnIlluminantAfterBroaderRollSmoothing() throws {
        let frames = [frame(0), frame(1)]
        var near = analysis(), far = analysis(), neutral = analysis()
        near.grayEstimate = [0.30, 0, -0.30]
        far.grayEstimate = [0.36, 0, -0.36]
        neutral.grayEstimate = [0, 0, 0]
        let baseline = PrintAim(cast: SIMD3(0.18, 0, -0.18))
        let own = [frames[0].url: baseline, frames[1].url: baseline]
        func shared(_ first: ExposureAnalysis, tint: Float) throws -> Float {
            var edge = link(0, 1)
            let surface = SIMD3<Float>(exp2(tint), 1, exp2(-tint))
            edge.earlierSamples = edge.earlierSamples.map { $0 * surface }
            edge.laterSamples = edge.earlierSamples
            let result = S.sharedColor(input(frames, [first, far]), links: [edge], own: own)
            #expect(result[frames[0].url] == result[frames[1].url])
            return try #require(result[frames[0].url]).cast.x
        }
        #expect(abs(try shared(near, tint: 0.27) - 0.27) < 1e-6)
        #expect(abs(try shared(near, tint: 0.33) - 0.30) < 1e-6)
        #expect(try shared(neutral, tint: 0.27) == 0.18)
    }

    @Test func anOverlapMayReconcileDifferentEstimatesWithoutExtrapolating() throws {
        let frames = [frame(0), frame(1)]
        var cooler = analysis(), warmer = analysis()
        cooler.grayEstimate = [0.05, 0, -0.05]
        warmer.grayEstimate = [0.10, 0, -0.10]
        let roll = input(frames, [cooler, warmer])
        let a = frames[0].url, b = frames[1].url
        let own = [a: PrintAim(cast: AutoBalance.cast(redBlue: 0.10, greenMagenta: -0.1), indoorBalance: 0.1),
                   b: PrintAim(cast: AutoBalance.cast(redBlue: 0.20, greenMagenta: 0.1), indoorBalance: 0.2)]
        let shared = S.sharedColor(roll, links: [link(0, 1)], own: own)
        let result = try #require(shared[a])
        #expect(shared[b] == result)
        let axes = AutoBalance.axes(result.cast)
        #expect(abs(axes.redBlue - 0.1) < 1e-6 && abs(axes.greenMagenta) < 1e-6)
        #expect(result.indoorBalance == 0.1)
    }

    private func analytic(_ e: S.Link, offsets: [Float], prior: [Float?], ev: [Double?], move: Float) throws -> S.BalancedEdge {
        let print = S.FramePrint(stock: stock, controls: RollControls(), cast: .zero)
        var r = S.Response(samples: [SIMD3(repeating: 0.18)], weights: [1], print: print, stock: stock)
        func curve(_ i: Int) -> S.Response {
            let index = i
            r.lightness = S.Response.levels.map { p in
                let x = p - offsets[index]
                return 52 - 25*x + 1.25*x*x
            }
            return r
        }
        let physical = S.RenderedLink(link: e, earlier: curve(e.earlier), later: curve(e.later))
        return try #require(S.BalancedEdge(physical, exposure: ev, prior: prior, move: move))
    }

    @Test func nominalShutterRoundingDoesNotCreateABrightnessStep() throws {
        // Both shots were made at f/8. At ISO 200 the header calls 1/12 s 1/13 s.
        let a = ARWFrameInfo(exposureTime: 1.0 / 6, fNumber: 8, iso: 100)
        let b = ARWFrameInfo(exposureTime: 1.0 / 13, fNumber: 8, iso: 200)
        let ev = [a.sceneEV100, b.sceneEV100]
        let prior: [Float?] = [0, 0]
        let pair = try analytic(link(0, 1), offsets: [0, 0], prior: prior, ev: ev, move: 0.75)
        #expect(pair.loss(0, 0) == 0)
        let levels = S.balancedLevels(prior: prior, original: prior, edges: [pair], keys: ["a", "b"], move: 0.75)
        #expect(levels == prior)
    }

    @Test func exposureEvidenceCanOnlyReduceASmallCameraDelta() {
        func delta(_ camera: Double, _ observed: Float, overlap: Float = 1, confidence: Float = 1) -> Double {
            var e = link(0, 1, shift: -observed)
            e.lightChange = Float(camera) - observed
            e.overlap = overlap
            e.confidence = confidence
            return S.BalancedEdge.exposureDifference(camera, verifiedBy: e)
        }
        #expect(delta(0.125, 0.0625) == 0.0625)
        #expect(delta(-0.125, -0.0625) == -0.0625)
        #expect(delta(0.125, 0, overlap: 0.5, confidence: 0.5) == 0.09375)
        #expect(delta(0.125, -0.125) == 0)
        #expect(delta(0.125, 0.2) == 0.125)
        #expect(delta(0, 0.125) == 0)
        #expect(delta(0.25, 0) == 0.125)
        #expect(delta(1.0 / 3, 0) == 1.0 / 3)
        #expect(delta(1, 0) == 1)
        #expect(delta(0.125, .nan) == 0.125)
    }

    @Test func cameraWobbleCancelsExactlyOnMatchedPatches() throws {
        let fs = [frame(0), frame(1, ev: 9), frame(2, ev: 8)], ev = fs.map(\.info.sceneEV100)
        let priors: [Float?] = [-1,0,1], offsets: [Float] = [-1,0,1]
        let edges = try [(0,1),(0,2),(1,2)].map { i,j in
            let edge = link(i,j,shift: Float(j-i))
            #expect(edge.laterSamples[1] / edge.earlierSamples[1] == SIMD3(repeating: exp2(Float(j-i))))
            let balanced = try analytic(edge, offsets: offsets, prior: priors, ev: ev, move: 0.75)
            #expect(balanced.loss(Double(offsets[i]),Double(offsets[j])) == 0)
            return balanced
        }
        #expect(S.balancedLevels(prior: priors, original: priors, edges: edges, keys: fs.map(\.url.path), move: 0.75) == priors)
    }

    @Test func denseGroupKeepsTheKnownZeroLossSolution() throws {
        let count = 16
        let offsets = (0..<count).map { Float($0 % 5 - 2) * 0.25 }
        let priors = offsets.map(Optional.some)
        let ev: [Double?] = offsets.map { 9 - Double($0) }
        var edges: [S.BalancedEdge] = []
        for i in 0..<count {
            for j in (i + 1)..<min(count, i + 7) {
                let edge = link(i, j, shift: offsets[j] - offsets[i])
                edges.append(try analytic(edge, offsets: offsets, prior: priors, ev: ev, move: 0.75))
            }
        }
        #expect(edges.count == 75)
        let keys = (0..<count).map(String.init)
        #expect(S.balancedLevels(prior: priors, original: priors, edges: edges, keys: keys, move: 0.75) == priors)
    }

    @Test func solverMatchesExhaustiveTwoAndThreeFrameLattice() throws {
        for n in [2,3] {
            let offsets = Array(([0.01, -0.13, 0.07] as [Float]).prefix(n))
            let priors = Array(([0.125, -0.125, 0] as [Float?]).prefix(n)), ev = [Double?](repeating: 9, count: n)
            let keys = (0..<n).map(String.init), cap: Float = 0.125
            var edges: [S.BalancedEdge] = []
            for i in 0..<n {
                for j in (i+1)..<n { edges.append(try analytic(link(i,j), offsets: offsets, prior: priors, ev: ev, move: cap)) }
            }
            let solution = S.balancedLevels(prior: priors, original: priors, edges: edges, keys: keys, move: cap).map { Double($0!) }
            let reversedP = Array(priors.reversed())
            let backward = try edges.map { e in
                try analytic(link(n-1-e.j,n-1-e.i), offsets: offsets.reversed(), prior: reversedP, ev: ev, move: cap)
            }
            let reversed = S.balancedLevels(prior: reversedP, original: reversedP, edges: backward, keys: keys.reversed(), move: cap)
            #expect(zip(solution,reversed.reversed()).allSatisfy { abs($0 - Double($1!)) < 0.0001 })
            let grid = priors.map { p in (-32...32).map { Double(p!) + Double($0)/256 } }
            let costs = edges.map { edge in
                grid[edge.i].map { x in grid[edge.j].map { y in edge.loss(x,y) / Double(n-1) } }
            }
            var best = Double.infinity, winner: [Double] = []
            for a in grid[0].indices {
                for b in grid[1].indices {
                    let pair = pow(grid[0][a] - Double(priors[0]!), 2) + pow(grid[1][b] - Double(priors[1]!), 2) + costs[0][a][b]
                    for c in 0..<(n == 3 ? grid[2].count : 1) {
                        let sum = n == 3 ? pair + pow(grid[2][c] - Double(priors[2]!),2) + costs[1][a][c] + costs[2][b][c] : pair
                        if sum < best {
                            best = sum
                            winner = [grid[0][a],grid[1][b]] + (n == 3 ? [grid[2][c]] : [])
                        }
                    }
                }
            }
            let error = zip(solution,winner).map { abs($0-$1) }.max()!
            print("Sequence oracle: \(n) frames, \(n == 2 ? 4225 : 274625) lattice states, max displacement \(error) stops")
            #expect(error <= 1.0/256)
        }
    }
}

extension SequenceConsistencyMathTests {
    private func raster(zoom: Float = 1, seed: UInt64 = 71) throws -> SequenceRaster {
        let w = 240, h = 160
        var pixels: [Float] = []
        for y in 0..<h {
            for x in 0..<w {
                let p = SIMD2((Float(x)+0.5)/Float(w)*64, (Float(y)+0.5)/Float(h)*43)
                let q = (p - SIMD2(32,21.5)) / zoom + SIMD2(32,21.5)
                pixels.append(Self.texture(q, seed))
            }
        }
        return try #require(SequenceRaster(width: w, height: h, light: pixels))
    }

    private static func texture(_ q: SIMD2<Float>, _ seed: UInt64) -> Float {
        0.65 * SequenceScenes.noise(q/1.5,seed) + 0.42 * SequenceScenes.noise(q/0.8,seed+1)
            + 0.75 * SequenceScenes.noise(q/4,seed+2)
    }

    @Test(arguments: [Float(2.6), Float(3.5)])
    func sparseRescueRecoversZoomAcrossElevenInterveningFrames(zoom: Float) throws {
        let fs = (0..<13).map { frame($0, ev: $0 == 12 ? 9 : 10, focal: $0 == 12 ? 24*Double(zoom) : 24) }
        let rasters = [0: try raster(), 12: try raster(zoom: zoom)]
        var roll = input(fs, fs.map { _ in analysis() })
        for i in [0,12] {
            let scale: Float = i == 12 ? zoom : 1
            let d = SequenceScenes.descriptor(view: { ($0-SIMD2(32,21.5))/scale + SIMD2(32,21.5) },
                                              stops: { Self.texture($0,71) }, brighter: i == 12 ? 1 : 0)
            roll.descriptors[fs[i].url] = d
        }
        var window = E.SparseWindow()
        func resolve(_ roll: S.Input) -> [S.Link] {
            E.consistentLinks(roll, parameters: .frozenRender, load: { rasters[$0.id] }, window: &window)
        }
        let edge = try #require(resolve(roll).only)
        #expect(edge.earlier == 0 && edge.later == 12 && abs(edge.shift - 1) < 0.05)
        #expect(window.peakFrames == 2 && window.peakBytes > 0)
        roll.frames[5] = frame(5, flash: true)
        #expect(resolve(roll).isEmpty)
        roll.frames[5] = frame(5)
        roll.confirmedBracketMembers = [fs[7].url]
        #expect(resolve(roll).isEmpty)
    }

    @Test func independentSpatialHoldoutAcceptsPerspectiveAndRejectsConcentratedMatches() throws {
        let size = E.XY(240,160)
        let matrix = simd_double3x3(rows: [SIMD3(1.02,0.04,3),SIMD3(-0.025,1.04,2),SIMD3(0.00045,-0.0003,1)])
        let warp = E.Warp(matrix)
        let ps: [E.Correspondence] = (0..<7).flatMap { j in (0..<10).map { i in
            let p = E.XY(Double(i*20+15),Double(j*20+15))
            return (p, warp.apply(p))
        } }
        let found = try #require(E.registration(ps, sizeA: size, sizeB: size))
        #expect(simd_distance(found.warp.apply(E.XY(209,151)), warp.apply(E.XY(209,151))) < 0.01)
        #expect(E.registration(ps.filter { $0.a.x < 60 }, sizeA: size, sizeB: size) == nil)
    }

    @Test func leaveOneOutIncludesTheLastLinkOfAFace() throws {
        let fs = [frame(0),frame(1),frame(2),frame(3)]
        let portrait = face(0.02), small = face(0.0019,level: -2)
        let roll = input(fs, [analysis(0,[portrait,small]), analysis(0.04,[portrait]),
                              analysis(0.06,[portrait]),analysis(0.07,[portrait])])
        func run(_ roll: S.Input, _ edges: [S.Link]) -> S.Result {
            S.resolve(roll, links: edges, method: .sequenceConsistent, parameters: .frozenRender)
        }
        let full = run(roll, [link(0,1),link(1,2),link(2,3)])
        #expect(full.links.count == 3)
        var changes: [Float] = []
        for missing in fs.indices {
            var cut = roll
            cut.frames.remove(at: missing)
            cut.analyses[fs[missing].url] = nil
            let remapped = (1..<cut.frames.count).compactMap { j in
                cut.frames[j].id == cut.frames[j-1].id+1 ? link(j-1,j) : nil
            }
            let result = run(cut,remapped)
            for f in cut.frames {
                changes.append(abs(try #require(full.aims[f.url]).level - (try #require(result.aims[f.url])).level))
            }
            if missing == 1 {
                #expect(result.aims[fs[0].url]?.level.bitPattern == AutoPrint.levelStops(roll.analyses[fs[0].url]).bitPattern)
            }
        }
        let p95 = changes.sorted()[Int(ceil(0.95*Double(changes.count)))-1]
        print("Sequence synthetic leave-one-out: \(changes.count) retained levels, p95 \(p95) stops")
        #expect(p95 <= 0.10)
    }

    @Test func rollingFeaturesStayBoundedOn340Frames() throws {
        let base = try raster()
        var window = E.SparseWindow()
        let start = ContinuousClock.now
        for i in 0..<340 {
            window.advance(to: i)
            let entry = window.entry(i) { base }
            #expect((entry?.features.descriptorBytes ?? 0) > 0)
        }
        let elapsed = start.duration(to: .now)
        print("Sequence sparse window: 340 real extractions, \(window.peakFrames) frames, \(window.peakBytes) peak descriptor bytes, \(elapsed)")
        #expect(window.peakFrames == 13)
        #expect(window.peakBytes > 0 && window.peakBytes < 8 * 1024 * 1024)
    }
}

private extension Array {
    var only: Element? { count == 1 ? first : nil }
}

extension SequenceConsistencyMathTests {
    @Test func denseMatcherVerifiesCameraWobbleAtNightWithoutASparsePreview() throws {
        let fs = [frame(0, ev: 6), frame(1, ev: 5), frame(2, ev: 4)]
        var roll = input(fs,[analysis(-1),analysis(),analysis(1)])
        for i in fs.indices {
            roll.descriptors[fs[i].url] = SequenceScenes.descriptor(stops: SequenceScenes.texture(44), brighter: Float(i)-2)
        }
        let result = S.resolve(roll, method: .sequenceConsistent, parameters: .frozenRender)
        #expect(result.links.count == 3)
        for edge in result.links {
            let camera = try #require(fs[edge.earlier].info.sceneEV100) - (try #require(fs[edge.later].info.sceneEV100))
            #expect(abs(Double(edge.shift) - camera) < 0.0001)
            #expect(abs(try #require(edge.lightChange)) < 0.0001)
        }
    }

    @Test func decisionRecordsPinConfirmedIntentAndEffectiveStock() throws {
        let fs = [frame(0),frame(1)]
        var roll = input(fs,[analysis(),analysis()])
        roll.frameStocks[fs[1].url] = stock
        roll.confirmedBracketMembers = [fs[0].url]
        let ids = Dictionary(uniqueKeysWithValues: fs.map { ($0.url,AutoDecisions.Identity($0,stamp: nil)) })
        let snapshot = AutoDecisions.Snapshot(input: roll, stockDigest: stock.digest, identities: ids)
        let result = AutoDecisions.decide(snapshot, method: .sequenceConsistent)
        func restored(_ confirmed: Set<URL>, _ digests: [URL:String]) -> AutoDecisions.Decision? {
            AutoDecisions.restored(result.record, frames: fs, identities: ids, stockDigest: stock.digest, controls: roll.controls,
                                   frameControls: [:], frameStockDigests: digests, confirmedBracketMembers: confirmed, method: .sequenceConsistent)
        }
        #expect(result.record.decisionVersion == AutoDecisions.sequenceVersion)
        #expect(restored(roll.confirmedBracketMembers, snapshot.frameStockDigests) == result)
        #expect(restored([],snapshot.frameStockDigests) == nil)
        #expect(restored(roll.confirmedBracketMembers,[:]) == nil)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["ARGENT_SEQUENCE_MATH_COST"] == "1"))
    func fullResolverCostOn340SyntheticFrames() throws {
        var frames: [Frame] = [], analyses: [ExposureAnalysis] = []
        var descriptors: [URL: SequenceDescriptor] = [:]
        let base = SequenceScenes.descriptor(stops: SequenceScenes.texture(55))
        for i in 0..<340 {
            let variation = Float(i%4)/4
            let f = frame(i, ev: 9-Double(variation))
            var info = f.info
            info.captureDate = Date(timeIntervalSince1970: Double(i/4)*900 + Double(i%4)*4)
            let frame = f.reading(info)
            frames.append(frame)
            analyses.append(analysis(-0.5+variation))
            var d = base
            d.rgb = base.rgb.map { $0 * exp2(variation) }
            descriptors[f.url] = d
        }
        var roll = input(frames,analyses)
        roll.descriptors = descriptors
        roll.stock = try Stock.load(from: try #require(RollControlsTests.bakedStock))
        let before = physicalFootprint()
        resetFootprintPeak()
        let start = ContinuousClock.now
        let result = S.resolve(roll, method: .sequenceConsistent, parameters: .frozenRender)
        let elapsed = FrameViewMeasureTests.ms(start.duration(to: .now))
        let increase = footprintPeakSinceReset() - before
        #expect(result.aims.count == 340 && result.links.count == 510 && result.residual.count == 340)
        print("Sequence synthetic complete resolver: \(result.links.count) links, \(elapsed/340) ms/frame, \(increase) incremental peak bytes above prepared input")
    }
}

extension SequenceConsistencyMathTests {
    @Test(.enabled(if: RollControlsTests.bakedStock != nil))
    func tonedSuperiaPairMatchesFullMovementLattice() throws {
        let root = try #require(RollControlsTests.bakedStock).deletingLastPathComponent()
        var roll = input([frame(0,ev: 10),frame(1,ev: 9.25)], [analysis(-0.4),analysis(0.3)])
        roll.stock = try Stock.load(from: root.appendingPathComponent("fujifilm-superia-400"))
        let fs = roll.frames, priors: [Float?] = [-0.25, 0.125], e = link(0,1,shift: 0.75)
        let aims = [fs[0].url: PrintAim(cast: SIMD3(0.7,0,-0.7),burn: 1.2,dodge: 0.45,indoorBalance: 0.8),
                    fs[1].url: PrintAim(cast: SIMD3(0.8,0,-0.8),burn: 0.7,dodge: 0.25,indoorBalance: 0.6)]
        let response = try #require(S.renderedLinks(roll, links: [e], aims: aims).first)
        let edge = try #require(S.BalancedEdge(response, exposure: fs.map(\.info.sceneEV100), prior: priors, move: 0.75))
        let solution = S.balancedLevels(prior: priors, original: priors, edges: [edge], keys: fs.map(\.url.path), move: 0.75)
        let p = try #require(priors[0]), q = try #require(priors[1])
        func slope(_ r: S.Response, _ x: Float) -> Double {
            Double(r.lightness(at: x-1.0/16) - r.lightness(at: x+1.0/16)) * 8
        }
        let s = (slope(response.earlier,p) + slope(response.later,q))/2
        let lambda = min(16.0,max(0.5,pow(40/max(s,10),2)))
        var best = Double.infinity, winner = SIMD2<Float>.zero
        for i in -192...192 {
            let x = p + Float(i)/256, l = response.earlier.lightness(at: x)
            for j in -192...192 {
                let y = q + Float(j)/256
                let a = Double(y-x) - 0.75, b = Double(response.later.lightness(at: y) - l)
                let loss = Double((x-p)*(x-p) + (y-q)*(y-q)) + log1p(16*a*a) + lambda*log1p(b*b/100)
                if loss < best { best = loss; winner = SIMD2(x,y) }
            }
        }
        let actual = try SIMD2(#require(solution[0]),#require(solution[1]))
        let error = simd_abs(actual-winner).max()
        print("Sequence toned Superia: 148225 lattice states, max displacement \(error) stops")
        #expect(error <= 1.0/256)
    }

    @Test func flatAndReversingResponsesAbstain() throws {
        let e = link(0,1)
        let p = S.FramePrint(stock: stock, controls: RollControls(), cast: .zero)
        var r = S.Response(samples: [SIMD3(repeating: 0.18)], weights: [1], print: p, stock: stock)
        for up: Float in [0,1] {
            r.lightness[24] = r.lightness[23] + up
            #expect(S.BalancedEdge(S.RenderedLink(link: e, earlier: r, later: r),
                                   exposure: [9,9], prior: [0,0], move: 0.75) == nil)
        }
    }
}

extension SequenceConsistencyMathTests {
    @Test func loneBacklitBystanderLastEdgeReportsTheTail() throws {
        let fs = [frame(0),frame(1)]
        let a = analysis(0,[face(0.0019,level: -2)])
        let roll = input(fs,[a,analysis()])
        let pair = S.resolve(roll, links: [link(0,1)], method: .sequenceConsistent, parameters: .frozenRender)
        let single = S.resolve(input([fs[0]],[a]), method: .sequenceConsistent)
        let linked = try #require(pair.aims[fs[0].url]), isolated = try #require(single.aims[fs[0].url])
        #expect(pair.links.count == 1 && S.faceContribution(a) == 0)
        #expect(isolated.level.bitPattern == AutoPrint.levelStops(a).bitPattern)
        #expect(abs(linked.level - isolated.level) <= 0.75)
        print("Sequence lone backlit bystander after final-edge removal: \(abs(linked.level-isolated.level)) stops")
    }
}

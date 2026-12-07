import ArgentCore
import Foundation
import simd
import Testing
@testable import ArgentRoll

@Suite struct SceneColorTests {
    private static let stock = Stock(id: "scene-test", displayName: "Scene Test", status: "synthetic",
                                     boxSpeed: 400, densityRange: 2.5, exposurePerUnit: SIMD3(repeating: 0.8),
                                     negative: LUT3D.identity(size: 2), print: LUT3D.identity(size: 2))

    private static func input(for tint: SIMD3<Float>, boundary: Bool = false,
                              secondTexture: UInt64 = 16) -> SequenceAims.Input {
        let frames = (0..<2).map { index in
            Frame(id: index, url: URL(fileURLWithPath: "/scene-color/\(index).ARW"),
                  info: ARWFrameInfo(captureDate: Date(timeIntervalSince1970: Double(index)),
                                     exposureTime: 1 / 250, fNumber: 2.8, iso: 400, flashFired: index == 1 && boundary))
        }
        let analyses = Dictionary(uniqueKeysWithValues: frames.map {
            ($0.url, ExposureAnalysis(meanStops: 0, validWeight: 1, grayEstimate: [0.13, 0.02, -0.15]))
        })
        let descriptors = [
            frames[0].url: SequenceScenes.descriptor(stops: SequenceScenes.texture(16)),
            frames[1].url: SequenceScenes.descriptor(stops: SequenceScenes.texture(secondTexture), tint: { _ in tint }),
        ]
        return SequenceAims.Input(frames: frames, analyses: analyses, descriptors: descriptors, stock: stock,
                                  controls: RollControls(labBalance: .auto))
    }

    @Test func explicitMatchRespectsLocksBracketsAndDirectCaptureBounds() {
        var input = Self.input(for: SIMD3(repeating: 1))
        let selected = Set(input.frames.map(\.url))
        func canMatch(excluding: Set<URL> = []) -> Bool {
            SceneColorSelection.canMatch(selected, in: input.frames, analyses: input.analyses, excluding: excluding)
        }
        #expect(canMatch())
        #expect(!canMatch(excluding: [input.frames[0].url]))
        func change(_ index: Int, _ update: (inout ARWFrameInfo) -> Void) {
            let frame = input.frames[index]
            var info = frame.info
            update(&info)
            input.frames[index] = Frame(id: frame.id, url: frame.url, info: info)
        }
        change(0) { $0.exposureBias = 0 }
        change(1) { $0.exposureBias = 0.5 }
        #expect(!canMatch())
        change(1) {
            $0.exposureBias = 0
            $0.captureDate = Date(timeIntervalSince1970: 150)
        }
        let middle = Frame(id: 2, url: URL(fileURLWithPath: "/scene-color/middle.ARW"),
            info: ARWFrameInfo(captureDate: Date(timeIntervalSince1970: 75), exposureTime: 1 / 250,
                               fNumber: 2.8, iso: 400, flashFired: false, exposureBias: 0))
        input.frames.insert(middle, at: 1)
        input.analyses[middle.url] = input.analyses[input.frames[0].url]
        #expect(!canMatch())
    }

    @Test func definiteRelightAndLocalColorDisagreementVetoAnExplicitMatch() {
        let input = Self.input(for: SIMD3(1.30, 0.95, 0.80))
        #expect(SceneColorSelection.hasLightingConflict(input.frames, analyses: input.analyses, descriptors: input.descriptors))
        var local = Self.input(for: SIMD3(repeating: 1))
        local.descriptors[local.frames[1].url] = SequenceScenes.descriptor(stops: SequenceScenes.texture(16), tint: {
            $0.x < 28 && $0.y < 23 ? SIMD3(1.25, 0.97, 0.80) : SIMD3(repeating: 1)
        })
        #expect(SceneColorSelection.hasLightingConflict(local.frames, analyses: local.analyses, descriptors: local.descriptors))
    }

    @Test func aSelectedCastIsBoundToItsRawStockRatingAndDecoder() throws {
        let input = Self.input(for: SIMD3(repeating: 1))
        let a = input.frames[0], b = input.frames[1], stock = input.stock
        let sha = String(repeating: "a", count: 64), other = String(repeating: "b", count: 64)
        let aim = PrintAim(level: 0.3, cast: SIMD3(0.7, 0, -0.7), burn: 0.5, dodge: 0.2)
        let matches = try #require(SceneColorSelection.matches(input.frames, aims: [a.url: aim, b.url: PrintAim()],
            stockDigest: stock.digest, ratedAt: .boxSpeed, rawSHA256: [a.url: sha, b.url: other],
            decoderVersions: [a.url: "9", b.url: "9"]))
        var own = FrameControls()
        own.sceneColorMatch = matches[a.url]
        func recipe(sha256: String = sha, digest: String = stock.digest, controls: RollControls = RollControls(),
                    decoder: String = "9") throws -> Recipe {
            try Recipe.make(frame: a, byteCount: 1, stock: stock, stockDigest: digest, roll: controls, own: own,
                            aim: aim, sourceSHA256: sha256, decoderVersion: decoder)
        }
        let selected = try recipe(), baseline = try recipe(sha256: other)
        #expect(selected.version == 16 && baseline.frame.sceneColorMatch == nil)
        #expect(selected.render.tone == baseline.render.tone && selected.printLevel == baseline.printLevel)
        #expect(selected.render.labBalance != baseline.render.labBalance)
        #expect(try recipe(digest: "another-stock").render.labBalance == baseline.render.labBalance)
        #expect(try recipe(decoder: "8").render.labBalance == baseline.render.labBalance)
        let rating = RollControls(ratedAt: .oneStopOver)
        #expect(try recipe(controls: rating).render.labBalance == recipe(sha256: other, controls: rating).render.labBalance)
        #expect(try Recipe.decodeStrict(selected.encoded()) == selected)
        #expect(throws: Recipe.ReadFailure.unsupportedVersion(16)) { try Recipe.decodeStrict(selected.encoded(), readerVersion: 15) }
    }

    @Test func legacyRecipesWithRetiredLabBalancesAndRenderFieldsDecodeCleanly() throws {
        let input = Self.input(for: SIMD3(repeating: 1))
        let frame = input.frames[0], stock = input.stock
        let edit = ManualEdit(
            adjustments: try ManualAdjustments(exposureEV: 0.25),
            baseline: AutomaticBaseline(sourceSHA256: String(repeating: "a", count: 64),
                                        stockID: stock.id, stockDigest: stock.digest,
                                        controls: RollControls(labBalance: .auto), aim: PrintAim(),
                                        analysisVersion: ExposureAnalysis.currentVersion,
                                        baseRender: Recipe.Render(settings: DevelopSettings(), grain: .off))
        )
        var recipe = try Recipe.make(frame: frame, byteCount: 1, stock: stock, stockDigest: stock.digest,
                                     roll: RollControls(labBalance: .auto), own: FrameControls(),
                                     aim: PrintAim(), grain: .off, manual: edit)
        recipe.version = 20
        let baseObject = try #require(JSONSerialization.jsonObject(with: recipe.encoded()) as? [String: Any])
        for legacy in ["autoSceneColor", "autoCommonPrint", "autoMaterialPrint"] {
            var json = baseObject
            var roll = try #require(json["roll"] as? [String: Any])
            roll["labBalance"] = legacy
            json["roll"] = roll
            var render = try #require(json["render"] as? [String: Any])
            render["sceneInputStops"] = -0.5
            render["localPrintCast"] = ["paperStops": [0.02, 0.0, -0.02]]
            json["render"] = render
            var manual = try #require(json["manual"] as? [String: Any])
            var baseline = try #require(manual["baseline"] as? [String: Any])
            var baseRender = try #require(baseline["baseRender"] as? [String: Any])
            baseRender["sceneInputStops"] = -0.5
            baseRender["localPrintCast"] = ["paperStops": [0.02, 0.0, -0.02]]
            baseline["baseRender"] = baseRender
            manual["baseline"] = baseline
            json["manual"] = manual

            let mutated = try JSONSerialization.data(withJSONObject: json)
            let decoded = try Recipe.decodeStrict(mutated)
            #expect(decoded.roll.labBalance == .auto)
            #expect(decoded.render.retiredPrintCorrections?.sceneInputStops == .number(-0.5))
            #expect(decoded.render.retiredPrintCorrections?.localPrintCast != nil)
            #expect(decoded.manual?.baseline.baseRender.retiredPrintCorrections?.sceneInputStops == .number(-0.5))
            #expect(decoded.manual?.baseline.baseRender.retiredPrintCorrections?.localPrintCast != nil)

            // Re-encoding preserves retired print corrections rather than stripping them.
            let roundTripped = try Recipe.decodeStrict(decoded.encoded())
            #expect(roundTripped.render.retiredPrintCorrections == decoded.render.retiredPrintCorrections)
            #expect(roundTripped.manual?.baseline.baseRender.retiredPrintCorrections
                    == decoded.manual?.baseline.baseRender.retiredPrintCorrections)

            // Pinned edits referencing retired corrections fail explicitly instead of silently changing render output.
            #expect(throws: DevelopmentResolver.Failure.retiredBaseline) {
                _ = try DevelopmentResolver.resolve(stock: stock, stockDigest: stock.digest,
                                                    controls: RollControls(labBalance: .auto), aim: PrintAim(),
                                                    manual: decoded.manual, grain: 0, grainSeed: frame.grainSeed)
            }
        }
    }

    @Test func hybridKeepsVerifiedOverlapWhenRollSmoothingShiftsLevel() throws {
        // Two verified overlapping frames sit in the same RollSmoothing cluster alongside a brighter
        // third frame, so RollSmoothing shifts frame 0's level by > 0.25 stops from its original level.
        let baseTime = Date(timeIntervalSince1970: 1_792_000_000)
        let frames = [
            Frame(id: 0, url: URL(fileURLWithPath: "/hybrid-shift/0.ARW"),
                  info: ARWFrameInfo(captureDate: baseTime, exposureTime: 1 / 250, fNumber: 4, iso: 100, flashFired: false)),
            Frame(id: 1, url: URL(fileURLWithPath: "/hybrid-shift/1.ARW"),
                  info: ARWFrameInfo(captureDate: baseTime.addingTimeInterval(2), exposureTime: 1 / 250, fNumber: 4, iso: 100, flashFired: false)),
            Frame(id: 2, url: URL(fileURLWithPath: "/hybrid-shift/2.ARW"),
                  info: ARWFrameInfo(captureDate: baseTime.addingTimeInterval(4), exposureTime: 1 / 250, fNumber: 4, iso: 100, flashFired: false)),
        ]
        let analyses: [URL: ExposureAnalysis] = [
            frames[0].url: ExposureAnalysis(meanStops: -1.4, validWeight: 1, grayEstimate: [0.1, 0, -0.1]),
            frames[1].url: ExposureAnalysis(meanStops: 1.4, validWeight: 1, grayEstimate: [0.1, 0, -0.1]),
            frames[2].url: ExposureAnalysis(meanStops: 1.4, validWeight: 1, grayEstimate: [0.1, 0, -0.1]),
        ]
        let smoothed = RollSmoothing.aims(frames, analyses: analyses)
        let original0 = AutoPrint.levelStops(analyses[frames[0].url])
        let smoothed0 = try #require(smoothed[frames[0].url]?.level)
        #expect(abs(smoothed0 - original0) >= 0.25)

        let descriptors: [URL: SequenceDescriptor] = [
            frames[0].url: SequenceScenes.descriptor(stops: SequenceScenes.texture(44)),
            frames[1].url: SequenceScenes.descriptor(stops: SequenceScenes.texture(44)),
            frames[2].url: SequenceScenes.descriptor(stops: SequenceScenes.texture(99)),
        ]
        let roll = SequenceAims.Input(frames: frames, analyses: analyses, descriptors: descriptors,
                                      stock: Self.stock, controls: RollControls(labBalance: .auto))
        let hybrid = SequenceAims.resolve(roll, method: .hybrid, parameters: .frozenRender)
        #expect(hybrid.links.contains(where: { $0.earlier == 0 && $0.later == 1 }))
    }

    @Test func hybridPreservesRollSmoothingForUnlinkedFramesAndSolvesVerifiedOverlaps() throws {
        // Frames 0 and 1 are unlinked (different scenes) in one RollSmoothing cluster;
        // frames 2 and 3 overlap geometrically across a histogram split and exposure shift.
        let baseTime = Date(timeIntervalSince1970: 1_792_000_000)
        let frames = [
            Frame(id: 0, url: URL(fileURLWithPath: "/hybrid/0.ARW"),
                  info: ARWFrameInfo(captureDate: baseTime, exposureTime: 1 / 250, fNumber: 4, iso: 100, flashFired: false)),
            Frame(id: 1, url: URL(fileURLWithPath: "/hybrid/1.ARW"),
                  info: ARWFrameInfo(captureDate: baseTime.addingTimeInterval(5), exposureTime: 1 / 250, fNumber: 4, iso: 100, flashFired: false)),
            Frame(id: 2, url: URL(fileURLWithPath: "/hybrid/2.ARW"),
                  info: ARWFrameInfo(captureDate: baseTime.addingTimeInterval(600), exposureTime: 1 / 250, fNumber: 4, iso: 100, flashFired: false)),
            Frame(id: 3, url: URL(fileURLWithPath: "/hybrid/3.ARW"),
                  info: ARWFrameInfo(captureDate: baseTime.addingTimeInterval(604), exposureTime: 1 / 125, fNumber: 4, iso: 100, flashFired: false)),
        ]
        var a2 = ExposureAnalysis(meanStops: -0.6, validWeight: 1, grayEstimate: [0.18, 0, -0.18])
        a2.histogram = (0..<ExposureAnalysis.histogramBins).map { $0 == 8 ? 1 : 0 }
        var a3 = ExposureAnalysis(meanStops: 0.6, validWeight: 1, grayEstimate: [0.36, 0, -0.36])
        a3.histogram = (0..<ExposureAnalysis.histogramBins).map { $0 == 12 ? 1 : 0 }
        let analyses: [URL: ExposureAnalysis] = [
            frames[0].url: ExposureAnalysis(meanStops: -0.4, validWeight: 1, grayEstimate: [0.10, 0, -0.10]),
            frames[1].url: ExposureAnalysis(meanStops: 0.4, validWeight: 1, grayEstimate: [0.30, 0, -0.30]),
            frames[2].url: a2,
            frames[3].url: a3,
        ]
        let warmTint = SIMD3<Float>(exp2(0.27), 1, exp2(-0.27))
        let descriptors: [URL: SequenceDescriptor] = [
            frames[0].url: SequenceScenes.descriptor(stops: SequenceScenes.texture(1)),
            frames[1].url: SequenceScenes.descriptor(stops: SequenceScenes.texture(99)),
            frames[2].url: SequenceScenes.descriptor(stops: SequenceScenes.texture(44), tint: { _ in warmTint }),
            frames[3].url: SequenceScenes.descriptor(stops: SequenceScenes.texture(44), brighter: 1, tint: { _ in warmTint }),
        ]
        let roll = SequenceAims.Input(frames: frames, analyses: analyses, descriptors: descriptors,
                                      stock: Self.stock, controls: RollControls(labBalance: .auto))
        let detail = SequenceAims.resolve(roll, method: .detail)
        let hybrid = SequenceAims.resolve(roll, method: .hybrid, parameters: .frozenRender)

        // Unlinked cluster frames 0 & 1 keep RollSmoothing's shared cast and pulled levels.
        #expect(hybrid.aims[frames[0].url] == detail.aims[frames[0].url])
        #expect(hybrid.aims[frames[1].url] == detail.aims[frames[1].url])
        #expect(hybrid.aims[frames[0].url]?.cast == hybrid.aims[frames[1].url]?.cast)

        // Overlapping frames 2 & 3 link across the histogram split, sharing uniform cast and converging in printed lightness.
        let link = try #require(hybrid.links.first(where: { $0.earlier == 2 && $0.later == 3 }))
        let aim2 = try #require(hybrid.aims[frames[2].url])
        let aim3 = try #require(hybrid.aims[frames[3].url])
        #expect(aim2.cast == aim3.cast)
        #expect(detail.aims[frames[2].url]?.cast != detail.aims[frames[3].url]?.cast)

        func printedLightnessGap(_ a: PrintAim, _ b: PrintAim) throws -> Float {
            let patchA = try PrintPatchResponse(stock: Self.stock, settings: roll.controls.settings(for: Self.stock, aim: a))
            let patchB = try PrintPatchResponse(stock: Self.stock, settings: roll.controls.settings(for: Self.stock, aim: b))
            var sumA: Float = 0, sumB: Float = 0, weight: Float = 0
            for k in link.weights.indices {
                let w = link.weights[k]
                let rgbA = link.earlierSamples[k], rgbB = link.laterSamples[k]
                let baseA = k < link.earlierBaseStops.count ? link.earlierBaseStops[k]
                    : log2(max(exp2(ExposureAnalyzer.floorStops), (rgbA * Rec2020.luma).sum() / 0.18))
                let baseB = k < link.laterBaseStops.count ? link.laterBaseStops[k]
                    : log2(max(exp2(ExposureAnalyzer.floorStops), (rgbB * Rec2020.luma).sum() / 0.18))
                sumA += w * SequenceAims.lightness((patchA.sample(rgbA, baseStops: baseA).rgb * Rec2020.luma).sum())
                sumB += w * SequenceAims.lightness((patchB.sample(rgbB, baseStops: baseB).rgb * Rec2020.luma).sum())
                weight += w
            }
            return abs(sumB - sumA) / weight
        }
        let detailGap = try printedLightnessGap(try #require(detail.aims[frames[2].url]), try #require(detail.aims[frames[3].url]))
        let hybridGap = try printedLightnessGap(aim2, aim3)
        #expect(hybridGap < detailGap)
    }
}

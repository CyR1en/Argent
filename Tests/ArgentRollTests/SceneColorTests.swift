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
                                  controls: RollControls(labBalance: .autoSceneColor))
    }

    @Test func onlyOptedInHistogramBoundariesRequestRegistration() {
        var input = Self.input(for: SIMD3(repeating: 1))
        let a = input.frames[0], b = input.frames[1]
        let aims = SequenceAims.resolve(input, method: .detail).aims
        #expect(SceneColor.windows(input, aims: aims).isEmpty)
        input.analyses[a.url]?.histogram = (0..<ExposureAnalysis.histogramBins).map { $0 == 9 ? 1 : 0 }
        input.analyses[b.url]?.histogram = (0..<ExposureAnalysis.histogramBins).map { $0 == 12 ? 1 : 0 }
        #expect(SceneColor.windows(input, aims: aims).count == 1)
        #expect(SequenceAims.resolve(input, method: .sceneColor).aims == SequenceAims.resolve(input, method: .detail).aims)
        var ordinary = input
        ordinary.controls.labBalance = .auto
        #expect(SceneColor.windows(ordinary, aims: aims).isEmpty)
        input.analyses[a.url]?.asShotTemperature = 4200
        input.analyses[b.url]?.asShotTemperature = 5200
        #expect(SceneColor.windows(input, aims: aims).isEmpty)
        input.analyses[a.url]?.asShotTemperature = 5200
        input.sceneColorLocks = [b.url]
        #expect(SceneColor.windows(input, aims: aims).isEmpty)
        input.sceneColorLocks = []
        input.frameControls[b.url] = FrameControls(labBalance: .auto)
        #expect(SceneColor.windows(input, aims: aims).isEmpty)
        input.frameControls[b.url] = FrameControls(stock: "unavailable-stock")
        #expect(SceneColor.windows(input, aims: aims).isEmpty)
    }

    @Test func registrationSeparatesLightFromExposureAndChecksBothLayers() {
        func observed(chroma: Float = 0, flicker: Float = 0, exposure: Float = 0.75,
                      signal: Float = 0.75) -> SceneColorRegistration.Evidence {
            let surfaces = (0..<18).map { i in
                let foreground = i < 6
                let withinPerson = i < 3
                let material = foreground ? SIMD2<Float>(17, 12) : SIMD2<Float>(-3, -2)
                let cell = withinPerson ? 0 : i
                return SceneColorRegistration.Surface(a: SIMD2(Float(i), 0), b: SIMD2(Float(i), 0), cellA: cell, cellB: cell,
                    layer: foreground ? .person : .background, correlation: 0.97,
                    rgbA: SIMD3(repeating: 0.18), rgbB: SIMD3(repeating: 0.25), chromaA: material,
                    chromaB: material + SIMD2(withinPerson ? chroma : 0, 0), exposure: signal + (withinPerson ? flicker : 0))
            }
            return SceneColorRegistration.assess(surfaces, mutual: 27, geometric: 19, exposure: exposure,
                                                  personPresent: true, maskKnown: true)
        }
        #expect(observed().verifiesScene)
        #expect(!observed().authorizesMaterialPrint)
        #expect(CommonRecipeEvidence.calibrate(cameraShift: 0.75, evidence: observed()).appliedInputStops == -0.75)
        #expect(CommonRecipeEvidence.calibrate(cameraShift: 0, evidence: observed(exposure: 0, signal: 0.2)).appliedInputStops == nil)
        #expect(CommonRecipeEvidence.calibrate(cameraShift: 0, evidence: observed(exposure: 0, signal: 0)).appliedInputStops == 0)
        #expect(CommonRecipeEvidence.calibrate(cameraShift: 0.75, evidence: observed(chroma: 12)).appliedInputStops == nil)
        #expect(observed(chroma: 12).status == "inconsistent-scene-color")
        #expect(observed(flicker: 1.5).status == "inconsistent-scene-exposure")
        #expect(observed(exposure: 0).status == "inconsistent-scene-exposure")
        let none = SceneColorRegistration.assess([], mutual: 4, geometric: 0, exposure: 0, personPresent: true, maskKnown: true)
        #expect(none.status == "insufficient-local-correspondence")
    }

    @Test func lowHistogramRepeatProposalsKeepCameraIntentSeparate() throws {
        var input = Self.input(for: SIMD3(repeating: 1), boundary: true)
        input.controls.labBalance = .autoMaterialPrint
        let aims = SequenceAims.resolve(input, method: .detail).aims
        #expect(SceneColor.windows(input, aims: aims).isEmpty)
        let repeatSearch = SceneRepeat.proposals(input, aims: aims, stopped: { false })
        let pair = try #require(repeatSearch.proposals.first)
        #expect(repeatSearch.eligible == 1 && pair.captureIntent)
        #expect(pair.coarseSupport >= 6 && !pair.portraitReframe)
        input.sceneColorLocks = [input.frames[1].url]
        #expect(SceneRepeat.proposals(input, aims: aims, stopped: { false }).eligible == 0)
    }

    @Test func distributedNonportraitTextureCanVerifyAcrossALightChange() {
        let mask = SceneColorRaster.PersonMask(width: 16, height: 16, values: Array(repeating: 0, count: 256))
        let image = SceneColorRaster(width: 160, height: 120, pixels: Array(repeating: 0.2, count: 160 * 120 * 4),
                                     person: mask)
        let surfaces = (0..<16).map { i in
            let point = SIMD2(Float(20 + 15 * (i % 4)), Float(20 + 14 * (i / 4)))
            let material = SIMD2<Float>(i < 8 ? -12 : 12, 2)
            return SceneColorRegistration.Surface(a: point, b: 1.3 * point, cellA: i, cellB: i, layer: .background,
                correlation: 0.94, rgbA: SIMD3(repeating: 0.2), rgbB: SIMD3(repeating: 0.2),
                chromaA: material, chromaB: material + SIMD2(i < 8 ? 0 : 12, 0), exposure: 0)
        }
        let evidence = SceneColorRegistration.assess(surfaces, mutual: 23, geometric: 18, exposure: 0,
                                                     personPresent: false, maskKnown: true)
        let check = SceneRepeat.verify(image, headsA: [], image, headsB: [], registration: evidence, cameraShift: 0)
        #expect(check.match == .registeredSurfaces && check.colorVeto == .changedLocalLight)
        let weak = SceneColorRegistration.assess(Array(surfaces.prefix(5)), mutual: 23, geometric: 18, exposure: 0,
                                                 personPresent: false, maskKnown: true)
        #expect(SceneRepeat.verify(image, headsA: [], image, headsB: [], registration: weak, cameraShift: 0).match == nil)
    }

    @Test func verifiedBackdropWithoutSurfaceSamplesKeepsMatchAndWithholdsColor() {
        let image = SceneColorRaster(width: 160, height: 120, pixels: Array(repeating: 0.2, count: 160 * 120 * 4))
        var evidence = SceneColorRegistration.assess([], mutual: 23, geometric: 18, exposure: 0,
                                                     personPresent: false, maskKnown: true)
        evidence.setting = .init(anchors: 8, inliers: 7, comparableTiles: 16, matchingTiles: 12, span: 0.44, cells: 8)

        let check = SceneRepeat.verify(image, headsA: [], image, headsB: [], registration: evidence, cameraShift: 0)
        #expect(check.match == .registeredSurfaces)
        #expect(!check.reframed)
        #expect(check.colorVeto == .insufficientLocalLight)
    }

    @Test func twoDetectedPeopleCanShareARegisteredSetting() {
        let image = SceneColorRaster(width: 160, height: 120, pixels: Array(repeating: 0.2, count: 160 * 120 * 4))
        let heads = [50 as Float, 110].map {
            SceneRepeat.Head(center: SIMD2($0, 70), size: SIMD2(36, 42), roll: 0, yaw: 0, pitch: 0)
        }
        let surfaces = (0..<16).map { index in
            let point = SIMD2(Float(20 + 32 * (index % 4)), Float(20 + 24 * (index / 4)))
            let chroma = SIMD2<Float>(index < 8 ? -12 : 12, 2)
            return SceneColorRegistration.Surface(a: point, b: point, cellA: index, cellB: index, layer: .background,
                correlation: 0.97, rgbA: SIMD3(repeating: 0.2), rgbB: SIMD3(repeating: 0.2),
                chromaA: chroma, chromaB: chroma, exposure: 0)
        }
        var evidence = SceneColorRegistration.assess(surfaces, mutual: 23, geometric: 18, exposure: 0,
                                                     personPresent: false, maskKnown: true)
        let unverified = SceneRepeat.verify(image, headsA: heads, image, headsB: heads, registration: evidence, cameraShift: 0)
        #expect(unverified.match == nil)
        evidence.setting = .init(anchors: 8, inliers: 7, comparableTiles: 16, matchingTiles: 12, span: 0.44, cells: 8)
        let stable = SceneRepeat.verify(image, headsA: heads, image, headsB: heads, registration: evidence, cameraShift: 0)
        #expect(stable.match == .registeredSurfaces && !stable.reframed)
    }

    @Test func portraitHistogramWindowVetoesTurnedHeadAndFaceLightShifts() {
        let width = 160, height = 120
        let center = SIMD2<Float>(80, 60), size = SIMD2<Float>(48, 56)
        let cameraShift: Float = 0.75
        let mask = SceneColorRaster.PersonMask(width: width, height: height, values: (0..<(width * height)).map { i in
            let x = Float(i % width), y = Float(i / width)
            return abs(x - center.x) <= 32 && abs(y - center.y) <= 38 ? 255 : 0
        })
        func texture(_ x: Float, _ y: Float) -> Float {
            -2.5 + 0.22 * sin(0.45 * x + 0.27 * y) + 0.18 * cos(0.39 * y - 0.31 * x)
        }
        func portraitRaster(stops: (Float, Float) -> Float = { _, _ in 0 },
                            tint: (Float, Float) -> SIMD3<Float> = { _, _ in SIMD3(repeating: 1) },
                            invertTexture: Bool = false) -> SceneColorRaster {
            var pixels: [Float16] = []
            pixels.reserveCapacity(width * height * 4)
            for y in 0..<height {
                for x in 0..<width {
                    let fx = Float(x), fy = Float(y)
                    let pattern = invertTexture ? -5 - texture(fy, fx) : texture(fx, fy)
                    let base = exp2(pattern + stops(fx, fy))
                    let rgb = SIMD3<Float>(repeating: base) * tint(fx, fy)
                    pixels += [Float16(rgb.x), Float16(rgb.y), Float16(rgb.z), 1]
                }
            }
            return SceneColorRaster(width: width, height: height, pixels: pixels, person: mask)
        }
        func head(yaw: Float? = 0, pitch: Float? = 0) -> SceneRepeat.Head {
            SceneRepeat.Head(center: center, size: size, roll: 0, yaw: yaw, pitch: pitch)
        }
        let personOffsets: [SIMD2<Float>] = [
            SIMD2(-14, -18), SIMD2(14, -18), SIMD2(-14, 0), SIMD2(14, 0), SIMD2(-14, 18), SIMD2(14, 18),
        ]
        let personSurfaces = personOffsets.enumerated().map { index, offset in
            let p = center + offset
            let cell = 10 + index
            return SceneColorRegistration.Surface(a: p, b: p, cellA: cell, cellB: cell, layer: .person,
                correlation: 0.96, rgbA: SIMD3(repeating: 0.18), rgbB: SIMD3(repeating: 0.30),
                chromaA: SIMD2(14, 10), chromaB: SIMD2(14, 10), exposure: cameraShift)
        }
        let bgSurfaces = (0..<12).map { index in
            let p = SIMD2(Float(12 + 12 * (index % 4)), Float(10 + 36 * (index / 4)))
            return SceneColorRegistration.Surface(a: p, b: p, cellA: index, cellB: index, layer: .background,
                correlation: 0.96, rgbA: SIMD3(repeating: 0.18), rgbB: SIMD3(repeating: 0.30),
                chromaA: SIMD2(-10, -6), chromaB: SIMD2(-10, -6), exposure: cameraShift)
        }
        var evidence = SceneColorRegistration.assess(personSurfaces + bgSurfaces, mutual: 28, geometric: 20,
                                                     exposure: cameraShift, personPresent: true, maskKnown: true)
        evidence.setting = .init(anchors: 8, inliers: 7, comparableTiles: 16, matchingTiles: 12, span: 0.44, cells: 8)
        #expect(evidence.authorizesMaterialPrint)

        let a = portraitRaster()
        let bSame = portraitRaster(stops: { _, _ in cameraShift })
        let steady = SceneRepeat.verifyWindow(a, headsA: [head()], bSame, headsB: [head()],
                                              registration: evidence, cameraShift: cameraShift)
        #expect(steady.match == .portraitOverlap && !steady.reframed && steady.colorVeto == nil)
        let allowed = SceneRepeat.windowDecision(evidence: evidence, check: steady)
        #expect(allowed.authorized && allowed.match == .portraitOverlap && allowed.veto == nil)

        for turned in [head(yaw: 0.35), head(pitch: 0.30), head(yaw: nil)] {
            let check = SceneRepeat.verifyWindow(a, headsA: [head()], bSame, headsB: [turned],
                                                 registration: evidence, cameraShift: cameraShift)
            #expect(check.match == .portraitOverlap && check.colorVeto == .changedPose)
            let decision = SceneRepeat.windowDecision(evidence: evidence, check: check)
            #expect(!decision.authorized && decision.match == .portraitOverlap && decision.veto == .changedPose)
            #expect(decision.status == SceneRepeatReceipt.Color.changedPose.rawValue)
        }

        let bUncorrelatedFace = portraitRaster(stops: { _, _ in cameraShift }, invertTexture: true)
        let turnedUncorrelated = SceneRepeat.verifyWindow(a, headsA: [head()], bUncorrelatedFace, headsB: [head(yaw: 0.85)],
                                                          registration: evidence, cameraShift: cameraShift)
        #expect(turnedUncorrelated.match == .portraitOverlap && turnedUncorrelated.colorVeto == .changedPose)
        let unconfirmed = SceneRepeat.verifyWindow(a, headsA: [head()], bUncorrelatedFace, headsB: [head()],
                                                   registration: evidence, cameraShift: cameraShift)
        #expect(unconfirmed.match == nil && unconfirmed.reason == "unconfirmed-portrait-overlap")
        let unconfirmedDecision = SceneRepeat.windowDecision(evidence: evidence, check: unconfirmed)
        #expect(!unconfirmedDecision.authorized && unconfirmedDecision.match == nil && unconfirmedDecision.veto == nil)
        #expect(unconfirmedDecision.status == "unconfirmed-portrait-overlap")

        let bBrightFace = portraitRaster(stops: { _, _ in cameraShift + 0.45 })
        let brightFaceCheck = SceneRepeat.verifyWindow(a, headsA: [head()], bBrightFace, headsB: [head()],
                                                       registration: evidence, cameraShift: cameraShift)
        #expect(brightFaceCheck.match == .portraitOverlap && brightFaceCheck.colorVeto == .changedLocalLight)
        let brightFaceDecision = SceneRepeat.windowDecision(evidence: evidence, check: brightFaceCheck)
        #expect(!brightFaceDecision.authorized && brightFaceDecision.match == .portraitOverlap
                && brightFaceDecision.veto == .changedLocalLight)

        let bSplitFace = portraitRaster(stops: { x, _ in cameraShift + (x < center.x ? 0.22 : -0.22) })
        let splitFaceCheck = SceneRepeat.verifyWindow(a, headsA: [head()], bSplitFace, headsB: [head()],
                                                      registration: evidence, cameraShift: cameraShift)
        #expect(splitFaceCheck.match == .portraitOverlap && splitFaceCheck.colorVeto == .changedLocalLight)
        #expect(!SceneRepeat.windowDecision(evidence: evidence, check: splitFaceCheck).authorized)

        let rawTint = SIMD3<Float>(1.25, 0.96, 0.72)
        let isoLumaTint = rawTint / simd_dot(rawTint, Rec2020.luma)
        let bWarmFace = portraitRaster(stops: { _, _ in cameraShift }, tint: { _, _ in isoLumaTint })
        let warmFaceCheck = SceneRepeat.verifyWindow(a, headsA: [head()], bWarmFace, headsB: [head()],
                                                     registration: evidence, cameraShift: cameraShift)
        #expect(warmFaceCheck.match == .portraitOverlap && warmFaceCheck.colorVeto == .changedLocalLight)
        #expect(warmFaceCheck.faceLightResiduals.allSatisfy { abs($0) <= 0.05 })
        #expect(warmFaceCheck.faceChromaShifts.contains { $0 > 5 })
        #expect(!SceneRepeat.windowDecision(evidence: evidence, check: warmFaceCheck).authorized)

        let bTwoShadowTiles = portraitRaster(stops: { _, y in y > center.y + 6 ? -4.5 : cameraShift })
        let shadowTilesCheck = SceneRepeat.verifyWindow(a, headsA: [head()], bTwoShadowTiles, headsB: [head()],
                                                        registration: evidence, cameraShift: cameraShift)
        #expect(shadowTilesCheck.match == .portraitOverlap && shadowTilesCheck.faceLightResiduals.count == 4
                && shadowTilesCheck.colorVeto == nil)
        #expect(SceneRepeat.windowDecision(evidence: evidence, check: shadowTilesCheck).authorized)

        let bClippedFace = portraitRaster(stops: { _, _ in 3.8 })
        let clippedCheck = SceneRepeat.verifyWindow(a, headsA: [head()], bClippedFace, headsB: [head()],
                                                    registration: evidence, cameraShift: cameraShift)
        #expect(clippedCheck.match == .portraitOverlap && clippedCheck.colorVeto == .insufficientLocalLight)
        let clippedDecision = SceneRepeat.windowDecision(evidence: evidence, check: clippedCheck)
        #expect(!clippedDecision.authorized && clippedDecision.veto == .insufficientLocalLight)

        let noHeads = SceneRepeat.verifyWindow(a, headsA: nil, bSame, headsB: [head()],
                                               registration: evidence, cameraShift: cameraShift)
        #expect(noHeads.match == nil && noHeads.reason == "face-detection-unavailable")
        let noHeadsDecision = SceneRepeat.windowDecision(evidence: evidence, check: noHeads)
        #expect(!noHeadsDecision.authorized && noHeadsDecision.match == nil && noHeadsDecision.veto == nil)
    }

    @Test func histogramWindowKeepsAssessThresholdsWhileEnforcingCaptureIntent() {
        let image = SceneColorRaster(width: 160, height: 120, pixels: Array(repeating: 0.2, count: 160 * 120 * 4))
        let verifiedSetting = SceneColorRegistration.Setting(anchors: 8, inliers: 7, comparableTiles: 16,
                                                             matchingTiles: 12, span: 0.44, cells: 8)
        func evidence(regionalShift: Float = 0, chromaShift: Float = 0, setting: SceneColorRegistration.Setting? = verifiedSetting)
            -> SceneColorRegistration.Evidence {
            let surfaces = (0..<16).map { index in
                let point = SIMD2(Float(20 + 32 * (index % 4)), Float(20 + 24 * (index / 4)))
                let chroma = SIMD2<Float>(index < 8 ? -12 : 12, 2)
                let exposure: Float = index < 4 ? regionalShift : 0
                return SceneColorRegistration.Surface(a: point, b: point, cellA: index, cellB: index, layer: .background,
                    correlation: 0.97, rgbA: SIMD3(repeating: 0.2), rgbB: SIMD3(repeating: 0.2),
                    chromaA: chroma, chromaB: chroma + SIMD2(chromaShift, 0), exposure: exposure)
            }
            var result = SceneColorRegistration.assess(surfaces, mutual: 23, geometric: 18, exposure: 0,
                                                       personPresent: false, maskKnown: true)
            result.setting = setting
            return result
        }

        let steadyEvidence = evidence()
        #expect(steadyEvidence.authorizesMaterialPrint)
        let steadyCheck = SceneRepeat.verifyWindow(image, headsA: [], image, headsB: [], registration: steadyEvidence, cameraShift: 0)
        #expect(steadyCheck.match == .registeredSurfaces && !steadyCheck.reframed && steadyCheck.colorVeto == nil)
        let steadyDecision = SceneRepeat.windowDecision(evidence: steadyEvidence, check: steadyCheck)
        #expect(steadyDecision.authorized && steadyDecision.match == .registeredSurfaces && steadyDecision.veto == nil)

        let regionalEvidence = evidence(regionalShift: 0.45)
        #expect(regionalEvidence.authorizesMaterialPrint)
        let repeatRegional = SceneRepeat.verify(image, headsA: [], image, headsB: [], registration: regionalEvidence, cameraShift: 0)
        #expect(repeatRegional.colorVeto == .changedLocalLight)
        let windowRegional = SceneRepeat.verifyWindow(image, headsA: [], image, headsB: [], registration: regionalEvidence, cameraShift: 0)
        #expect(windowRegional.colorVeto == nil)
        #expect(SceneRepeat.windowDecision(evidence: regionalEvidence, check: windowRegional).authorized)

        let noSetting = evidence(setting: nil)
        let noSettingDecision = SceneRepeat.windowDecision(evidence: noSetting, check: nil)
        #expect(!noSettingDecision.authorized && noSettingDecision.match == nil && noSettingDecision.veto == nil
                && noSettingDecision.status == "insufficient-setting")

        let flashA = Frame(id: 0, url: URL(fileURLWithPath: "/scene-color/f0.ARW"),
                           info: ARWFrameInfo(flashFired: true, exposureBias: 0))
        let flashB = Frame(id: 1, url: URL(fileURLWithPath: "/scene-color/f1.ARW"),
                           info: ARWFrameInfo(flashFired: true, exposureBias: 0))
        let biasA = Frame(id: 2, url: URL(fileURLWithPath: "/scene-color/b0.ARW"),
                          info: ARWFrameInfo(flashFired: false, exposureBias: 0))
        let biasB = Frame(id: 3, url: URL(fileURLWithPath: "/scene-color/b1.ARW"),
                          info: ARWFrameInfo(flashFired: false, exposureBias: nil))
        let cleanB = Frame(id: 4, url: URL(fileURLWithPath: "/scene-color/c1.ARW"),
                           info: ARWFrameInfo(flashFired: false, exposureBias: 0))
        #expect(SceneRepeat.hasCaptureIntent(flashA, flashB))
        #expect(SceneRepeat.hasCaptureIntent(biasA, biasB))
        #expect(!SceneRepeat.hasCaptureIntent(biasA, cleanB))
        let intentDecision = SceneRepeat.windowDecision(evidence: steadyEvidence, check: steadyCheck, captureIntent: true)
        #expect(!intentDecision.authorized && intentDecision.match == .registeredSurfaces
                && intentDecision.veto == .captureIntent)
    }

    @Test func unattendedMaterialPrintAlignsHistogramWindowVetoesAndEarlierContext() async throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("argent-scene-color-window-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let urls = (0..<3).map { folder.appendingPathComponent("\($0).ARW") }
        for (i, url) in urls.enumerated() { try Data([UInt8(i)]).write(to: url) }
        let sources = Dictionary(uniqueKeysWithValues: try urls.map { ($0, try #require(SourceStamp.of($0))) })

        let frames = [
            Frame(id: 0, url: urls[0], info: ARWFrameInfo(captureDate: Date(timeIntervalSince1970: 0),
                exposureTime: 1 / 250, fNumber: 2.8, iso: 400, flashFired: false, exposureBias: 0)),
            Frame(id: 1, url: urls[1], info: ARWFrameInfo(captureDate: Date(timeIntervalSince1970: 2),
                exposureTime: 1 / 250, fNumber: 2.8, iso: 400, flashFired: false, exposureBias: 0)),
            Frame(id: 2, url: urls[2], info: ARWFrameInfo(captureDate: Date(timeIntervalSince1970: 4),
                exposureTime: 1 / 125, fNumber: 2.8, iso: 400, flashFired: false, exposureBias: 0)),
        ]
        var analyses: [URL: ExposureAnalysis] = [:]
        for (i, frame) in frames.enumerated() {
            var analysis = ExposureAnalysis(meanStops: i == 2 ? 0.5 : 0, validWeight: 1,
                                            grayEstimate: i == 2 ? [0.02, 0.0, -0.02] : [0.18, 0.02, -0.20])
            analysis.histogram = (0..<ExposureAnalysis.histogramBins).map { $0 == (i == 2 ? 12 : 9) ? 1 : 0 }
            analyses[frame.url] = analysis
        }
        let descriptors = Dictionary(uniqueKeysWithValues: frames.map {
            ($0.url, SequenceScenes.descriptor(stops: SequenceScenes.texture(16)))
        })
        let stock = Self.stock
        var input = SequenceAims.Input(frames: frames, analyses: analyses, descriptors: descriptors, stock: stock,
                                       controls: RollControls(labBalance: .autoMaterialPrint))
        let aims = SequenceAims.resolve(input, method: .detail).aims
        #expect(SceneColor.windows(input, aims: aims).count == 1)
        #expect(SceneColor.windows(input, aims: aims).first?.earlierContext == 0)

        func verifiedEvidence(exposure: Float) -> SceneColorRegistration.Evidence {
            let surfaces = (0..<16).map { index in
                let point = SIMD2(Float(20 + 32 * (index % 4)), Float(20 + 24 * (index / 4)))
                let chroma = SIMD2<Float>(index < 8 ? -12 : 12, 2)
                return SceneColorRegistration.Surface(a: point, b: point, cellA: index, cellB: index, layer: .background,
                    correlation: 0.97, rgbA: SIMD3(repeating: 0.2), rgbB: SIMD3(repeating: 0.3),
                    chromaA: chroma, chromaB: chroma, exposure: exposure)
            }
            var result = SceneColorRegistration.assess(surfaces, mutual: 24, geometric: 18, exposure: exposure,
                                                       personPresent: false, maskKnown: true)
            result.setting = .init(anchors: 8, inliers: 7, comparableTiles: 16, matchingTiles: 12, span: 0.44, cells: 8)
            return result
        }
        let sameEv = verifiedEvidence(exposure: 0)
        let steppedEv = verifiedEvidence(exposure: 1)

        let filmsVeto = try FilmPreviews(stocks: [stock])
        let turnedCheck = SceneRepeat.Check(match: .portraitOverlap, colorVeto: .changedPose, reason: "verified-same-scene")
        filmsVeto.cacheSceneEvidence(first: frames[1], sourceA: sources[urls[1]]!, second: frames[2], sourceB: sources[urls[2]]!,
                                     materialMode: true, evidence: steppedEv, windowCheck: turnedCheck)
        let vetoed = await filmsVeto.unattendedSceneColor(input, aims: aims, stockDigest: stock.digest, sources: sources)
        #expect(vetoed.aims == aims)
        #expect(vetoed.audit.groups.first?.status == SceneRepeatReceipt.Color.changedPose.rawValue)
        #expect(vetoed.audit.groups.first?.repeatChecks?.first?.index == 2)
        #expect(vetoed.audit.groups.first?.repeatChecks?.first?.target == frames[2].name)
        #expect(vetoed.audit.groups.first?.repeatChecks?.first?.check.colorVeto == .changedPose)
        let boundaryReceipts = vetoed.audit.sceneRepeats.filter { $0.reference == "1.ARW" && $0.target == "2.ARW" }
        #expect(boundaryReceipts == [SceneRepeatReceipt(reference: "1.ARW", target: "2.ARW",
                                                        match: .portraitOverlap, color: .changedPose)])
        #expect(vetoed.audit.repeatProbes.filter { $0.a == frames[1].name && $0.b == frames[2].name }
            .allSatisfy { $0.outcome == "resolved-by-legacy-window" })

        let filmsLight = try FilmPreviews(stocks: [stock])
        let lightCheck = SceneRepeat.Check(match: .portraitOverlap, colorVeto: .changedLocalLight, reason: "verified-same-scene")
        filmsLight.cacheSceneEvidence(first: frames[1], sourceA: sources[urls[1]]!, second: frames[2], sourceB: sources[urls[2]]!,
                                      materialMode: true, evidence: steppedEv, windowCheck: lightCheck)
        let lightVetoed = await filmsLight.unattendedSceneColor(input, aims: aims, stockDigest: stock.digest, sources: sources)
        #expect(lightVetoed.aims == aims)
        #expect(lightVetoed.audit.groups.first?.status == SceneRepeatReceipt.Color.changedLocalLight.rawValue)
        #expect(lightVetoed.audit.sceneRepeats.contains(
            SceneRepeatReceipt(reference: "1.ARW", target: "2.ARW", match: .portraitOverlap, color: .changedLocalLight)))

        let filmsFallback = try FilmPreviews(stocks: [stock])
        let cleanPortrait = SceneRepeat.Check(match: .portraitOverlap, colorVeto: nil, reason: "verified-same-scene", reframed: false)
        filmsFallback.cacheSceneEvidence(first: frames[1], sourceA: sources[urls[1]]!, second: frames[2], sourceB: sources[urls[2]]!,
                                         materialMode: true, evidence: steppedEv, windowCheck: cleanPortrait)
        filmsFallback.cacheSceneEvidence(first: frames[0], sourceA: sources[urls[0]]!, second: frames[1], sourceB: sources[urls[1]]!,
                                         materialMode: true, evidence: sameEv, windowCheck: cleanPortrait)
        filmsFallback.cacheSceneEvidence(first: frames[0], sourceA: sources[urls[0]]!, second: frames[2], sourceB: sources[urls[2]]!,
                                         materialMode: true, evidence: steppedEv, windowCheck: turnedCheck)
        let fallback = await filmsFallback.unattendedSceneColor(input, aims: aims, stockDigest: stock.digest, sources: sources)
        #expect(fallback.aims[urls[1]]?.commonPrint == nil)
        #expect(fallback.aims[urls[2]]?.commonPrint?.anchor == "1.ARW")
        #expect(fallback.aims[urls[2]]?.commonPrint?.inputStops == -1)
        #expect(fallback.audit.groups.first?.reference == frames[1].name)
        #expect(fallback.audit.groups.first?.members == [frames[1].name, frames[2].name])
        #expect(fallback.audit.sceneRepeats.contains(
            SceneRepeatReceipt(reference: "1.ARW", target: "2.ARW", match: .portraitOverlap, color: .commonPrint)))

        input.controls.labBalance = .autoCommonPrint
        let filmsCommon = try FilmPreviews(stocks: [stock])
        filmsCommon.cacheSceneEvidence(first: frames[1], sourceA: sources[urls[1]]!, second: frames[2], sourceB: sources[urls[2]]!,
                                       materialMode: false, evidence: steppedEv, windowCheck: turnedCheck)
        let common = await filmsCommon.unattendedSceneColor(input, aims: aims, stockDigest: stock.digest, sources: sources)
        #expect(common.aims[urls[2]]?.commonPrint?.anchor == "1.ARW")
        #expect(common.audit.groups.first?.repeatChecks == nil)

        let dirA = folder.appendingPathComponent("100MSDCF", isDirectory: true)
        let dirB = folder.appendingPathComponent("101MSDCF", isDirectory: true)
        try FileManager.default.createDirectory(at: dirA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dirB, withIntermediateDirectories: true)
        let dupURLs = [
            dirA.appendingPathComponent("DSC00000.ARW"),
            dirA.appendingPathComponent("DSC00001.ARW"),
            dirB.appendingPathComponent("DSC00001.ARW"),
        ]
        for (i, url) in dupURLs.enumerated() { try Data([UInt8(10 + i)]).write(to: url) }
        let dupSources = Dictionary(uniqueKeysWithValues: try dupURLs.map { ($0, try #require(SourceStamp.of($0))) })
        let dupFrames = zip(dupURLs, frames).map { url, base in Frame(id: base.id, url: url, info: base.info) }
        let dupAnalyses = Dictionary(uniqueKeysWithValues: zip(dupURLs, frames).map { ($0, analyses[$1.url]!) })
        let dupDescriptors = Dictionary(uniqueKeysWithValues: zip(dupURLs, frames).map { ($0, descriptors[$1.url]!) })
        let dupInput = SequenceAims.Input(frames: dupFrames, analyses: dupAnalyses, descriptors: dupDescriptors,
                                          stock: stock, controls: RollControls(labBalance: .autoMaterialPrint))
        let dupAims = SequenceAims.resolve(dupInput, method: .detail).aims
        let filmsDup = try FilmPreviews(stocks: [stock])
        filmsDup.cacheSceneEvidence(first: dupFrames[1], sourceA: dupSources[dupURLs[1]]!, second: dupFrames[2],
                                    sourceB: dupSources[dupURLs[2]]!, materialMode: true, evidence: steppedEv,
                                    windowCheck: cleanPortrait)
        filmsDup.cacheSceneEvidence(first: dupFrames[0], sourceA: dupSources[dupURLs[0]]!, second: dupFrames[1],
                                    sourceB: dupSources[dupURLs[1]]!, materialMode: true, evidence: sameEv,
                                    windowCheck: cleanPortrait)
        filmsDup.cacheSceneEvidence(first: dupFrames[0], sourceA: dupSources[dupURLs[0]]!, second: dupFrames[2],
                                    sourceB: dupSources[dupURLs[2]]!, materialMode: true, evidence: steppedEv,
                                    windowCheck: cleanPortrait)
        let promoted = await filmsDup.unattendedSceneColor(dupInput, aims: dupAims, stockDigest: stock.digest, sources: dupSources)
        let checks = try #require(promoted.audit.groups.first?.repeatChecks)
        #expect(checks.map(\.index) == [1, 2])
        #expect(checks.map(\.target) == ["DSC00001", "DSC00001"])
        #expect(promoted.aims[dupURLs[2]]?.commonPrint?.anchor == "DSC00000.ARW")
    }

    @Test func outputProbeDetectsNewClippingEvenWhenOtherClippedPixelsRecover() throws {
        let count = 8192
        var a = [SIMD3<Float>](repeating: SIMD3(repeating: 0.3), count: count)
        a[0].z = 0
        var b = a
        b[0].z = 0.03
        for i in 1...30 { b[i].z = 0 }
        let comparison = try #require(SceneColorPrint.Pixels(rgb: a, width: 128).compare(to: SceneColorPrint.Pixels(rgb: b, width: 128), anchors: .zero))
        #expect(comparison.newLow.z == 30 / Float(count))
        #expect(comparison.status == "output-clipping")
    }

    @Test func sparseClippingCanFailAWholeFrameThatLooksSafeOnAverage() throws {
        let width = 128, count = width * 128
        let before = [SIMD3<Float>](repeating: SIMD3(repeating: 0.3), count: count)
        var after = before
        for i in 0..<6 { after[i].z = 0 }
        let comparison = try #require(SceneColorPrint.Pixels(rgb: before, width: width)
            .compare(to: SceneColorPrint.Pixels(rgb: after, width: width), anchors: .zero))
        #expect(comparison.newLow.z < 0.0005)
        #expect(comparison.peakTileClipping > 0.01)
        #expect(comparison.status == "output-clipping")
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
        #expect(SequenceAims.resolve(local, method: .sceneColor).aims == SequenceAims.resolve(local, method: .detail).aims)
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

    @Test func stockAndModeGuardsProtectSettingsAndAPinnedManualPrint() throws {
        let input = Self.input(for: SIMD3(1.10, 1, 0.96))
        let frame = input.frames[0], stock = input.stock, digest = stock.digest
        let snapshot = AutoDecisions.Snapshot(input: input, stockDigest: digest, identities: Dictionary(
            uniqueKeysWithValues: input.frames.map { ($0.url, AutoDecisions.Identity($0, stamp: nil)) }))
        let old = AutoDecisions.decide(snapshot, method: .detail)
        var aims = old.aims
        aims[frame.url]?.sceneColor = SceneColorFiltration(paperStops: SIMD3(0.03, 0, -0.02),
                                                           stockDigest: digest, ratedAt: input.controls.ratedAt)
        let decision = AutoDecisions.decide(snapshot, aims: aims, method: .sceneColor, parameters: .init())
        let aim = try #require(decision.aims[frame.url])
        #expect(decision.record.method == .sceneColor && old.revision != decision.revision)
        let record = try JSONDecoder().decode(AutoDecisions.Record.self, from: JSONEncoder().encode(decision.record))
        func reopen(_ controls: RollControls, digest: String) -> AutoDecisions.Decision? {
            AutoDecisions.restored(record, frames: input.frames, identities: snapshot.identities,
                                   stockDigest: digest, controls: controls, frameControls: [:])
        }
        #expect(reopen(input.controls, digest: digest) == decision)
        #expect(reopen(RollControls(), digest: digest) == nil)
        #expect(reopen(input.controls, digest: "another-stock") == nil)

        func settings(_ controls: RollControls, _ digest: String, _ manual: ManualEdit? = nil) throws -> DevelopSettings {
            try DevelopmentResolver.resolve(stock: stock, stockDigest: digest, controls: controls, aim: aim,
                                            manual: manual, grain: 0, grainSeed: frame.grainSeed)
        }
        let corrected = try settings(input.controls, digest)
        let legacy = try settings(RollControls(), digest)
        #expect(corrected.labBalance != legacy.labBalance)
        #expect(corrected.tone == legacy.tone && corrected.printExposure == legacy.printExposure)
        #expect(try settings(input.controls, "another-stock") == legacy)

        let baseline = AutomaticBaseline(sourceSHA256: String(repeating: "0", count: 64), stockID: stock.id, stockDigest: digest,
                                         controls: input.controls, aim: aim, analysisVersion: ExposureAnalysis.currentVersion,
                                         baseRender: Recipe.Render(settings: corrected, grain: .off))
        let edit = ManualEdit(adjustments: .identity, baseline: baseline)
        #expect(try settings(RollControls(), digest, edit).labBalance == corrected.labBalance)
    }

    @Test func commonPrintRecordsAnchorControlsAndExpiresWithTheAnchor() throws {
        var input = Self.input(for: SIMD3(repeating: 1))
        input.controls.labBalance = .autoCommonPrint
        let a = input.frames[0], b = input.frames[1], stock = input.stock
        let identities = Dictionary(uniqueKeysWithValues: input.frames.map { ($0.url, AutoDecisions.Identity($0, stamp: nil)) })
        let snapshot = AutoDecisions.Snapshot(input: input, stockDigest: stock.digest, identities: identities)
        let prior = AutoDecisions.decide(snapshot, method: .detail)
        let aAim = PrintAim(level: 0.5, cast: SIMD3(0.13, 0.02, -0.15), burn: 0.15)
        let aSettings = input.controls.base.settings(for: stock, aim: aAim)
        var aims = prior.aims
        aims[b.url]?.commonPrint = CommonPrint(anchor: a.url.lastPathComponent, stockDigest: stock.digest,
            rating: .boxSpeed, labBalance: aSettings.labBalance, tone: aSettings.tone, inputStops: -0.75)
        let decision = AutoDecisions.decide(snapshot, aims: aims, method: .commonPrint, parameters: .init())
        let record = try JSONDecoder().decode(AutoDecisions.Record.self, from: JSONEncoder().encode(decision.record))
        func restore(_ frames: [Frame]) -> AutoDecisions.Decision? {
            AutoDecisions.restored(record, frames: frames, identities: identities, stockDigest: stock.digest,
                                   controls: input.controls, frameControls: [:])
        }
        #expect(restore(input.frames) == decision)
        #expect(restore([b]) == nil)
        let recipe = try Recipe.make(frame: b, byteCount: 1, stock: stock, stockDigest: stock.digest,
                                    roll: input.controls, own: FrameControls(), aim: decision.aims[b.url], grain: .natural)
        let restored = try Recipe.decodeStrict(recipe.encoded())
        #expect(restored.version == 19)
        #expect(restored.render.settings.sceneInputStops == -0.75)
        #expect(restored.render.settings.labBalance == aSettings.labBalance)
        #expect(restored.render.settings.tone == aSettings.tone)
        #expect(restored.render.settings.grainSeed == b.grainSeed)
        let ordinary = input.controls.base.settings(for: stock, aim: try #require(prior.aims[b.url]))
        #expect(restored.render.settings.commonPrintDetail == CommonPrintDetail(labBalance: ordinary.labBalance, tone: ordinary.tone))

        var legacy = recipe
        legacy.version = 18
        legacy.render.commonPrintDetail = nil
        let legacySettings = try Recipe.decodeStrict(legacy.encoded()).render.settings
        #expect(legacySettings.sceneInputStops == -0.75 && legacySettings.commonPrintDetail == nil)
    }

    @Test func sceneColorLabBalanceRequiresVersion16AndProbeDropsSpatialFields() throws {
        let input = Self.input(for: SIMD3(repeating: 1))
        let frame = input.frames[0], stock = input.stock
        var recipe = try Recipe.make(frame: frame, byteCount: 1, stock: stock, stockDigest: stock.digest,
                                     roll: RollControls(labBalance: .autoSceneColor), own: FrameControls(),
                                     aim: PrintAim(), grain: .off)
        #expect(recipe.version == 16 && recipe.requiredVersion == 16)
        _ = try Recipe.decodeStrict(recipe.encoded())
        recipe.version = 15
        #expect(throws: Recipe.ReadFailure.self) { try recipe.validate() }

        #expect(SceneColorRegistration.percentile([], at: 0.75) == nil)

        var settings = DevelopSettings()
        settings.localPrintCast = LocalPrintCast(paperStops: SIMD3(0.04, 0, -0.04))
        let material = try #require(MaterialPrint(width: 2, height: 2, lensDigest: String(repeating: "a", count: 64),
                                                  values: Array(repeating: .zero, count: 4)))
        settings.materialPrint = material
        let probe = try #require(FilmPreviews.printLimitsProbe(settings))
        #expect(probe.localPrintCast == nil && probe.materialPrint == nil)
    }
}

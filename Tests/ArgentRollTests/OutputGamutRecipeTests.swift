import ArgentCore
import Foundation
import Testing
@testable import ArgentRoll

@Suite struct OutputGamutRecipeTests {
    private struct Scene {
        let root: URL
        let frame: Frame
        let file: URL
        let output = OutputSettings()
        let stock = Stock(id: "toy", displayName: "Toy", status: "synthetic", boxSpeed: 400, densityRange: 2.5,
                          exposurePerUnit: SIMD3(0.8, 0.85, 0.8), negative: LUT3D.identity(size: 5), print: LUT3D.identity(size: 5))

        init() throws {
            root = FileManager.default.temporaryDirectory.appendingPathComponent("ArgentOutputGamutRecipe-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let url = root.appendingPathComponent("frame.ARW")
            try Data(repeating: 71, count: 4096).write(to: url)
            frame = Frame(id: 0, url: url, info: ARWFrameInfo(captureDate: Date(timeIntervalSince1970: 1000)))
            file = root.appendingPathComponent("frame.jpg")
        }

        func recipe(_ gamut: OutputGamut = .clip) throws -> Recipe {
            var recipe = try Recipe.make(frame: frame, byteCount: 4096, stock: stock, stockDigest: stock.digest, roll: RollControls(),
                                         own: FrameControls(), analysis: ExposureAnalysis(meanStops: -0.3, validWeight: 1),
                                         aim: PrintAim(level: -0.3, cast: SIMD3(0.1, -0.05, -0.05)), grain: .off,
                                         editRevision: 12, editLineage: "golden-lineage", outputGamut: gamut)
            recipe.raw.sha256 = String(repeating: "ab", count: 32)
            return recipe
        }

        func develop(of recipe: Recipe) -> Recipe.Develop {
            let pins = DecodePins(version: DecodePins.currentVersion, decoderVersion: AppleRawDecoder.pinnedDecoderVersion,
                                  baselineExposure: 0, shadowBias: 0, sharpness: 0, boost: 0, boostShadow: 0,
                                  gamutMapping: false, highlightRecovery: true, extendedDynamicRange: 1,
                                  neutralChromaticity: .init(x: 0.33, y: 0.35), moireReduction: nil, contrast: 0, detail: 0,
                                  anchorDecodedMidTone: 0.08, anchorVersion: "1", exposureGainStops: 1,
                                  luminanceNoiseReduction: 0.4, colorNoiseReduction: 0.5,
                                  lensCorrection: true, scale: 1, draftMode: false)
            return .init(date: Date(timeIntervalSince1970: 1000), software: "Argent test", output: output, file: file.path,
                         width: 10, height: 10, render: recipe.render, decode: pins, readback: nil, stockDigest: stock.digest,
                         renderVersion: RenderGraph.version(for: recipe.render.settings))
        }
    }

    @Test func aRecipeMadeWithTheMappingRecordsItAtVersion27() throws {
        let scene = try Scene()
        defer { try? FileManager.default.removeItem(at: scene.root) }
        let clipped = try scene.recipe(), mapped = try scene.recipe(.current)
        #expect(clipped.render.outputGamut == nil && clipped.render.settings.outputGamut == .clip)
        #expect(clipped.version == 2 && clipped.requiredVersion == 2)
        #expect(mapped.render.outputGamut == OutputGamut.currentVersion && mapped.render.settings.outputGamut == .current)
        #expect(mapped.version == 27 && mapped.requiredVersion == 27)

        let bytes = try mapped.encoded()
        #expect(String(decoding: bytes, as: UTF8.self).contains("\"outputGamut\" : \"\(OutputGamut.currentVersion)\""))
        #expect(!String(decoding: try clipped.encoded(), as: UTF8.self).contains("outputGamut"))
        #expect(try Recipe.decodeStrict(bytes) == mapped)
        #expect(try Recipe.decodeStrict(bytes).encoded() == bytes)
        #expect(throws: Recipe.ReadFailure.unsupportedVersion(27)) { try Recipe.decodeStrict(bytes, readerVersion: 26) }
        var stripped = mapped
        stripped.render.outputGamut = nil
        stripped.version = stripped.requiredVersion
        #expect(try stripped.encoded() == clipped.encoded())
    }

    @Test func aRecipeWithoutTheMappingKeepsTheClipAndARecordMustNameOneItKnows() throws {
        let scene = try Scene()
        defer { try? FileManager.default.removeItem(at: scene.root) }
        let bytes = try scene.recipe().encoded()
        let read = try Recipe.decodeStrict(bytes)
        #expect(read.render.outputGamut == nil && read.render.settings.outputGamut == .clip)
        #expect(try read.encoded() == bytes)

        var claimed = try scene.recipe(.current)
        claimed.version = 26
        #expect(throws: Recipe.ReadFailure.invalid("an output gamut mapping requires recipe version 27")) { try claimed.validate() }
        let mapped = String(decoding: try scene.recipe(.current).encoded(), as: UTF8.self)
        let unknown = Data(mapped.replacingOccurrences(of: "\"outputGamut\" : \"\(OutputGamut.currentVersion)\"",
                                                       with: "\"outputGamut\" : \"2099-01-01-1\"").utf8)
        #expect(throws: Recipe.ReadFailure.invalid("an output gamut mapping this build does not know")) {
            try Recipe.decodeStrict(unknown)
        }
    }

    @Test func aFrameKeepsItsRecipesMappingAndOneWithoutARecipeTakesTheCurrent() throws {
        let scene = try Scene()
        defer { try? FileManager.default.removeItem(at: scene.root) }
        let before = try scene.recipe(), mapped = try scene.recipe(.current)
        #expect(Recipe.outputGamut(of: nil) == .current)
        #expect(Recipe.outputGamut(of: before) == .clip && Recipe.outputGamut(of: mapped) == .current)
        #expect(try scene.recipe(Recipe.outputGamut(of: before)).encoded() == before.encoded())
        #expect(try scene.recipe(Recipe.outputGamut(of: mapped)) == mapped)
        let first = try scene.recipe(.v2026_12_08_1)
        let restored = try Recipe.decodeStrict(first.encoded())
        #expect(Recipe.outputGamut(of: restored) == .v2026_12_08_1)
        #expect(try scene.recipe(Recipe.outputGamut(of: restored)).encoded() == first.encoded())
    }

    @Test func aDevelopIsMadeAgainOnlyForAnotherMapping() throws {
        let scene = try Scene()
        defer { try? FileManager.default.removeItem(at: scene.root) }
        var clipped = try scene.recipe(), mapped = try scene.recipe(.current)
        let underClip = scene.develop(of: clipped), underMapping = scene.develop(of: mapped)
        #expect(underClip.renderVersion == underMapping.renderVersion)
        #expect(underClip.render.outputGamut == nil && underMapping.render.outputGamut == OutputGamut.currentVersion)

        clipped.develops = [underClip]
        #expect(clipped.lastDevelopMatches(file: scene.file, output: scene.output))
        #expect(clipped.requiredVersion == 2)
        mapped.develops = [underClip]
        #expect(!mapped.lastDevelopMatches(file: scene.file, output: scene.output))
        mapped.develops = [underMapping]
        #expect(mapped.lastDevelopMatches(file: scene.file, output: scene.output))
        clipped.develops = [underMapping]
        #expect(!clipped.lastDevelopMatches(file: scene.file, output: scene.output))
        #expect(clipped.requiredVersion == 27)
    }

    @Test func anAutomaticBaselineKeepsNoMapping() throws {
        let scene = try Scene()
        defer { try? FileManager.default.removeItem(at: scene.root) }
        let mapped = try scene.recipe(.current)
        let baseline = AutomaticBaseline(sourceSHA256: String(repeating: "ab", count: 32), stockID: scene.stock.id,
                                         stockDigest: scene.stock.digest, controls: RollControls(), aim: PrintAim(),
                                         analysisVersion: "1", baseRender: mapped.render)
        #expect(baseline.baseRender.outputGamut == nil)
        var render = mapped.render
        render.outputGamut = nil
        #expect(baseline.baseRender == render)
    }
}

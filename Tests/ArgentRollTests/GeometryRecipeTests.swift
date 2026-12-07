import Foundation
import Testing
@testable import ArgentCore
@testable import ArgentRoll

@Suite struct GeometryRecipeTests {
    private func recipe(for frame: Frame, manual: Bool = false) throws -> Recipe {
        let stock = Stock(id: "toy", displayName: "Toy", status: "synthetic", boxSpeed: 400, densityRange: 2.5,
                          exposurePerUnit: SIMD3(0.8, 0.85, 0.8), negative: LUT3D.identity(size: 5), print: LUT3D.identity(size: 5))
        let baseline = AutomaticBaseline(sourceSHA256: String(repeating: "a", count: 64), stockID: stock.id,
            stockDigest: stock.digest, controls: RollControls(), aim: PrintAim(), analysisVersion: ExposureAnalysis.currentVersion,
            baseRender: Recipe.Render(settings: DevelopSettings(), grain: .off))
        return try Recipe.make(frame: frame, byteCount: 3, stock: stock, stockDigest: stock.digest, roll: RollControls(),
                               own: FrameControls(), manual: manual ? ManualEdit(adjustments: .identity, baseline: baseline) : nil)
    }

    private func frame(in folder: URL) -> Frame {
        Frame(id: 0, url: folder.appendingPathComponent("frame.ARW"), info: ARWFrameInfo())
    }

    private func receipt(_ render: Recipe.Render, stockDigest: String, file: URL, version: String? = nil) -> Recipe.Develop {
        let pins = DecodePins(version: DecodePins.currentVersion, decoderVersion: AppleRawDecoder.pinnedDecoderVersion,
            baselineExposure: 0, shadowBias: 0, sharpness: 0, boost: 0, boostShadow: 0, gamutMapping: false,
            highlightRecovery: true, extendedDynamicRange: 1, neutralChromaticity: .init(x: 0.33, y: 0.35),
            moireReduction: 1, contrast: 0, detail: 0, anchorDecodedMidTone: 0.08, anchorVersion: "1",
            exposureGainStops: 1, luminanceNoiseReduction: 0.4, colorNoiseReduction: 0.5, lensCorrection: true,
            scale: 1, draftMode: false)
        return .init(date: Date(timeIntervalSince1970: 1000), software: "Argent test", output: OutputSettings(),
                     file: file.path, width: 160, height: 112, render: render, decode: pins, readback: nil,
                     stockDigest: stockDigest, renderVersion: version)
    }

    private func expectVersion23(_ record: Recipe, _ location: Comment) throws {
        #expect(record.requiredVersion == 23, location)
        var versioned = record
        versioned.version = 23
        let bytes = try versioned.encoded()
        #expect(try Recipe.decodeStrict(bytes) == versioned, location)
        #expect(throws: Recipe.ReadFailure.unsupportedVersion(23), location) {
            try Recipe.decodeStrict(bytes, readerVersion: 22)
        }
        versioned.version = 22
        #expect(throws: Recipe.ReadFailure.invalid("Crop and Transform requires recipe version 23"), location) {
            try versioned.validate()
        }
    }

    @Test func identityGeometryKeepsVersionTwoAndTheSameEncodedBytes() throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        #expect(Recipe.currentVersion == 26)
        let unedited = try recipe(for: frame(in: folder))
        let uneditedBytes = try unedited.encoded()
        #expect(unedited.version == 2 && unedited.requiredVersion == 2)
        #expect(!String(decoding: uneditedBytes, as: UTF8.self).contains(#""geometry""#))
        #expect(try Recipe.decodeStrict(uneditedBytes, readerVersion: 22) == unedited)

        let baseline = try recipe(for: frame(in: folder), manual: true)
        let baselineBytes = try baseline.encoded()
        #expect(!String(decoding: baselineBytes, as: UTF8.self).contains(#""geometry""#))
        var document = try #require(JSONSerialization.jsonObject(with: baselineBytes) as? [String: Any])
        var manual = try #require(document["manual"] as? [String: Any])
        var adjustments = try #require(manual["adjustments"] as? [String: Any])
        adjustments["geometry"] = [String: Any]()
        manual["adjustments"] = adjustments
        document["manual"] = manual
        let explicitIdentity = try JSONSerialization.data(withJSONObject: document)
        let decoded = try Recipe.decodeStrict(explicitIdentity, readerVersion: 22)
        #expect(decoded.manual?.adjustments.geometry == .identity)
        #expect(decoded.version == 2 && decoded.requiredVersion == 2)
        #expect(decoded == baseline)
        #expect(try decoded.encoded() == baselineBytes)
    }

    @Test func everyGeometryLocationRequiresVersionTwentyThree() throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let original = try recipe(for: frame(in: folder), manual: true)
        let manual = try #require(original.manual)
        let geometry = try GeometrySettings(crop: .init(x: 0.25, y: 0.25, width: 0.5, height: 0.5))
        let adjustments = manual.adjustments.settingGeometry(geometry)
        let resolved = try ManualRenderSettings(adjustments: adjustments, referenceStops: 0)

        var current = original
        current.manual?.adjustments = adjustments
        #expect(current.requiredVersion == 23, "manual.adjustments")
        // Validation requires the current manual adjustments to match the resolved render.
        current.render.manual = resolved
        try expectVersion23(current, "manual.adjustments")

        var held = original
        held.heldManual = ManualEdit(adjustments: adjustments, baseline: manual.baseline)
        try expectVersion23(held, "heldManual.adjustments")

        var rendered = original
        rendered.render.manual = resolved
        try expectVersion23(rendered, "render.manual.adjustments")

        var pinned = original
        pinned.manual?.baseline.baseRender.manual = resolved
        try expectVersion23(pinned, "manual.baseline.baseRender.manual.adjustments")

        var heldPin = original
        heldPin.heldManual = manual
        heldPin.heldManual?.baseline.baseRender.manual = resolved
        try expectVersion23(heldPin, "heldManual.baseline.baseRender.manual.adjustments")

        let file = folder.appendingPathComponent("frame.jpg")
        var historical = original
        historical.develops = [receipt(rendered.render, stockDigest: original.stock.digest, file: file)]
        try expectVersion23(historical, "develops[0].render.manual.adjustments")

        var versionNamed = original
        versionNamed.develops = [receipt(original.render, stockDigest: original.stock.digest, file: file,
            version: RenderGraph.version + "+geometry-\(GeometryStage.version)")]
        try expectVersion23(versionNamed, "develops[0].renderVersion")
    }

    @Test func geometryEditingIntentAlsoRequiresVersionTwentyThree() throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let original = try recipe(for: frame(in: folder), manual: true)
        let baseline = try #require(original.manual?.baseline)
        for geometry in [try GeometrySettings(aspectLock: .square), try GeometrySettings(constrainToImage: false)] {
            var record = original
            record.heldManual = ManualEdit(adjustments: .identity.settingGeometry(geometry), baseline: baseline)
            try expectVersion23(record, "\(geometry)")
            #expect(String(decoding: try record.encoded(), as: UTF8.self).contains(#""geometry""#))
        }
    }

    @Test func resumeRequiresTheSameGeometryAndStageVersion() throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("frame.jpg")
        let output = OutputSettings()
        let crop = try GeometrySettings.CropRect(x: 0.25, y: 0.25, width: 0.5, height: 0.5)
        let geometry = try GeometrySettings(crop: crop)
        var record = try recipe(for: frame(in: folder))
        record.render.manual = try ManualRenderSettings(adjustments: .identity.settingGeometry(geometry), referenceStops: 0)
        let version = RenderGraph.version(for: record.render.settings)
        let suffix = "+geometry-\(GeometryStage.version)"
        #expect(version.hasSuffix(suffix))
        record.develops = [receipt(record.render, stockDigest: record.stock.digest, file: file, version: version)]
        record.version = record.requiredVersion
        #expect(record.lastDevelopMatches(file: file, output: output))

        let changes: [(String, GeometrySettings)] = [
            ("crop", try GeometrySettings(crop: .init(x: 0.125, y: 0.25, width: 0.5, height: 0.5))),
            ("orientation", try GeometrySettings(crop: crop, orientation: .init(quarterTurns: 1))),
            ("straighten", try GeometrySettings(crop: crop, straighten: 7.5)),
            ("perspective", try GeometrySettings(crop: crop, perspective: .init(vertical: -20)))
        ]
        for (control, changed) in changes {
            var edited = record
            edited.render.manual = try ManualRenderSettings(adjustments: .identity.settingGeometry(changed), referenceStops: 0)
            #expect(!edited.lastDevelopMatches(file: file, output: output), "\(control)")
        }

        let withoutGeometry = version.replacingOccurrences(of: suffix, with: "")
        for recordedVersion in [withoutGeometry, withoutGeometry + "+geometry-0"] {
            var outdated = record
            outdated.develops[0].renderVersion = recordedVersion
            #expect(!outdated.lastDevelopMatches(file: file, output: output), "\(recordedVersion)")
        }
    }

    @Test func mergingAGeometryReceiptUpgradesTheSavedRecipe() async throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let frame = frame(in: folder)
        try Data([1, 2, 3]).write(to: frame.url)
        let library = folder.appendingPathComponent("library")
        let writer = RecipeWriter(digests: SourceDigests(settle: 0))
        let saved = try await writer.commit(recipe: recipe(for: frame), for: frame, library: library)
        #expect(saved.version == 2)

        var developedRender = saved.render
        let geometry = try GeometrySettings(orientation: .init(quarterTurns: 1))
        developedRender.manual = try ManualRenderSettings(adjustments: .identity.settingGeometry(geometry), referenceStops: 0)
        let file = folder.appendingPathComponent("frame.jpg")
        let developed = receipt(developedRender, stockDigest: saved.stock.digest, file: file,
                                version: RenderGraph.version(for: developedRender.settings))
        var snapshot = saved
        snapshot.develops = [developed]
        snapshot.version = 23
        let merged = try await writer.mergeExport(recipe: snapshot, for: frame, library: library)
        #expect(merged.version == 23 && merged.requiredVersion == 23)
        #expect(merged.render == saved.render && merged.develops == [developed])
        let persisted = try Recipe.decodeStrict(Data(contentsOf: RecipeStore.besideRaw(frame.url)))
        #expect(persisted.version == 23 && persisted.develops == [developed])
    }
}

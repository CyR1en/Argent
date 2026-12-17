import ArgentCore
import CryptoKit
import Foundation
import Testing
@testable import ArgentRoll

@Suite struct LightCompilerGoldenRecipeTests {
    private struct Scene {
        static let recordedRenderGraph = "2026-10-09-1"
        static let recordedTone = "2026-11-05-2"
        static let recordedAnalysis = "2026-11-05-1"
        static let recordedResolver = "2026-10-09-1"

        let root: URL
        let frame: Frame
        let stock: Stock
        let sha: String
        let aim = PrintAim(level: -0.3, cast: SIMD3(0.1, -0.05, -0.05))
        let controls = RollControls()

        init() throws {
            root = FileManager.default.temporaryDirectory.appendingPathComponent("ArgentGolden-\(UUID().uuidString)")
            let roll = root.appendingPathComponent("roll", isDirectory: true)
            try FileManager.default.createDirectory(at: roll, withIntermediateDirectories: true)
            let raw = roll.appendingPathComponent("frame.ARW")
            try Data(repeating: 71, count: 4096).write(to: raw)
            frame = Frame(id: 0, url: raw, info: ARWFrameInfo(captureDate: Date(timeIntervalSince1970: 1000)))
            stock = Stock(id: "toy", displayName: "Toy", status: "synthetic", boxSpeed: 400, densityRange: 2.5,
                          exposurePerUnit: SIMD3(0.8, 0.85, 0.8), negative: LUT3D.identity(size: 5), print: LUT3D.identity(size: 5))
            sha = try SourceDigests(settle: 0).digest(of: raw).sha256
        }

        func recordedRender(_ aim: PrintAim) -> Recipe.Render {
            Recipe.Render(settings: controls.legacySettings(for: stock, aim: aim, neutralCorrection: NeutralAuto.legacyWhiteBalanceCorrection),
                          grain: .off)
        }

        func baseline(origin: AutomaticBaseline.Origin = .auto) -> AutomaticBaseline {
            let aim = origin == .original ? PrintAim() : self.aim
            return AutomaticBaseline(sourceSHA256: sha, stockID: stock.id, stockDigest: stock.digest, controls: controls, aim: aim,
                                     analysisVersion: Self.recordedAnalysis, resolverVersion: Self.recordedResolver,
                                     baseRender: recordedRender(aim), origin: origin)
        }

        func recipe(_ manual: ManualEdit?, held: ManualEdit? = nil, aim override: PrintAim? = nil, receipts: Int = 0,
                    tone: String? = nil) throws -> Recipe {
            var recipe = try Recipe.make(frame: frame, byteCount: 4096, stock: stock, stockDigest: stock.digest, roll: controls, own: FrameControls(),
                                         analysis: ExposureAnalysis(version: Self.recordedAnalysis, meanStops: -0.3, validWeight: 1),
                                         aim: override ?? aim, grain: .off,
                                         manual: manual, editRevision: 12, editLineage: "golden-lineage", heldManual: held)
            recipe.raw.sha256 = sha
            if manual == nil { recipe.render.labBalance = recordedRender(override ?? aim).labBalance }
            if let tone { recipe.render.tone?.version = tone }
            let fullVersion = RenderGraph.version(for: recipe.render.settings)
            try #require(fullVersion.hasPrefix(RenderGraph.version))
            let renderVersion = Self.recordedRenderGraph + fullVersion.dropFirst(RenderGraph.version.count)
            for i in 0..<receipts {
                recipe.develops.append(Recipe.Develop(date: Date(timeIntervalSince1970: 3000 + Double(i)), software: "Argent test", output: OutputSettings(),
                    file: "/tmp/out/frame\(i).jpg", width: 40, height: 20, render: recipe.render, decode: nil, readback: nil,
                    stockDigest: stock.digest, renderVersion: renderVersion))
            }
            return recipe
        }

        func shapes(compiler: String?, tone: String? = nil) throws -> [(name: String, recipe: Recipe)] {
            let light = try ManualAdjustments(exposureEV: 0.7, contrast: 10, highlights: -20)
            let curves = try ManualAdjustments(exposureEV: 0.2, curves: ToneCurves(tone: ToneCurves.Preset.softContrast.curve))
            let toneAim = PrintAim(level: -0.3, cast: SIMD3(0.1, -0.05, -0.05), burn: 0.6, dodge: 0.4)
            func edit(_ values: ManualAdjustments, origin: AutomaticBaseline.Origin = .auto) -> ManualEdit {
                compiler.map { ManualEdit(adjustments: values, baseline: baseline(origin: origin), curveVersion: $0) }
                    ?? ManualEdit(adjustments: values, baseline: baseline(origin: origin))
            }
            return [
                ("automatic, no edit", try recipe(nil)),
                ("Light only", try recipe(edit(light))),
                ("curves", try recipe(edit(curves))),
                ("identity Original", try recipe(edit(.identity, origin: .original))),
                ("tone step", try recipe(nil, aim: toneAim, tone: tone)),
                ("Light, held edit, 20 receipts", try recipe(edit(light), held: edit(curves), receipts: 20)),
            ]
        }
    }

    private static let digests: [String: String] = [
        "automatic, no edit": "da15261c498d4c59de99d1d709d59c9936f6590dca90038d89356ae7762da247",
        "Light only": "4270e061aafc1576421de5a717bc28629491f519cfd67d3c2daeff51b2dba9ac",
        "curves": "d8c9eeb07a5245e1c3b98b47c5e932334c3aa784739797c8dba40f89caf9833b",
        "identity Original": "a948c984ea4660f2524a062d3d1babfdc257a58fc77c9491b29b08753cde68cb",
        "tone step": "2b09c6407d9977574204d590359d08252894972946e3bfa22bd2ad9ad2871e0d",
        "Light, held edit, 20 receipts": "d002fac6f9f804358958d03c114e2ccc98f9a87c02f645a4c655a0210ae8919d",
    ]

    private static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    @Test func recipesOnTheRecordedCompilerKeepTheirBytes() throws {
        let scene = try Scene()
        defer { try? FileManager.default.removeItem(at: scene.root) }
        for (name, recipe) in try scene.shapes(compiler: "2026-10-29-1", tone: Scene.recordedTone) {
            let bytes = try recipe.encoded()
            #expect(Self.sha256(bytes) == Self.digests[name], "\(name)")
            #expect(Self.sha256(try Recipe.decodeStrict(bytes).encoded()) == Self.digests[name], "\(name), read and written again")
        }
    }

    @Test func aNewEditDiffersOnlyInItsCompilerAndNoEditNotAtAll() throws {
        let scene = try Scene()
        defer { try? FileManager.default.removeItem(at: scene.root) }
        let current = ManualRenderSettings.currentVersion
        for (name, recipe) in try scene.shapes(compiler: nil) {
            let bytes = try recipe.encoded(), text = String(decoding: bytes, as: UTF8.self)
            var asRecorded = recipe
            #expect(asRecorded.render.tone.map { $0.version == PrintTone.currentVersion } ?? true, "\(name) takes the current tone step")
            asRecorded.render.tone?.version = Scene.recordedTone
            let recorded = String(decoding: try asRecorded.encoded(), as: UTF8.self).replacingOccurrences(of: current, with: "2026-10-29-1")
            #expect(Self.sha256(Data(recorded.utf8)) == Self.digests[name], "\(name)")
            #expect(try Recipe.decodeStrict(bytes).encoded() == bytes, "\(name), read and written again")
            if recipe.manual == nil && recipe.render.tone == nil {
                #expect(Self.sha256(bytes) == Self.digests[name], "\(name)")
                #expect(!text.contains(current), "\(name)")
            } else if recipe.manual == nil {
                #expect(Self.sha256(bytes) != Self.digests[name] && text.contains(PrintTone.currentVersion), "\(name) names the current tone step")
            } else {
                #expect(recipe.manual?.curveVersion == current && text.contains(current), "\(name)")
            }
        }
    }
}

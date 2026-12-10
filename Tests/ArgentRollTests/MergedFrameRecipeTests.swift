import ArgentCore
import CryptoKit
import Foundation
import Testing
@testable import ArgentRoll

/// A merged frame's recipe (docs/bracket-merge-plan.md, section 3.5): bound to its merge document as any recipe is bound to
/// its raw, beside it under its name, and written at recipe version 22 so a build from before merged frames leaves it alone.
/// An ordinary frame's recipe keeps the version and the bytes it had before version 22 existed.
@Suite struct MergedFrameRecipeTests {
    private struct Scene {
        let root: URL
        let roll: URL
        let stock = Stock(id: "toy", displayName: "Toy", status: "synthetic", boxSpeed: 400, densityRange: 2.5,
                          exposurePerUnit: SIMD3(0.8, 0.85, 0.8), negative: LUT3D.identity(size: 5), print: LUT3D.identity(size: 5))

        init() throws {
            root = FileManager.default.temporaryDirectory.appendingPathComponent("ArgentMergedRecipe-\(UUID().uuidString)")
            roll = root.appendingPathComponent("roll", isDirectory: true)
            try FileManager.default.createDirectory(at: roll, withIntermediateDirectories: true)
        }

        /// A frame whose file is `name`, 4096 bytes of one value, taken at a fixed time.
        func frame(_ name: String) throws -> Frame {
            let url = roll.appendingPathComponent(name)
            try Data(repeating: 71, count: 4096).write(to: url)
            return Frame(id: 0, url: url, info: ARWFrameInfo(captureDate: Date(timeIntervalSince1970: 1000)))
        }

        /// The exposure analysis `ordinaryDigest` was taken under, named so a newer analysis leaves the recipe's bytes alone.
        static let recordedAnalysis = "2026-12-05-1"

        /// The recipe of an automatic frame with no edit, everything in it fixed so its bytes are the same on every run.
        func recipe(for frame: Frame) throws -> Recipe {
            var recipe = try Recipe.make(frame: frame, byteCount: 4096, stock: stock, stockDigest: stock.digest, roll: RollControls(),
                                         own: FrameControls(),
                                         analysis: ExposureAnalysis(version: Self.recordedAnalysis, meanStops: -0.3, validWeight: 1),
                                         aim: PrintAim(level: -0.3, cast: SIMD3(0.1, -0.05, -0.05)), grain: .off,
                                         editRevision: 12, editLineage: "golden-lineage")
            recipe.raw.sha256 = String(repeating: "ab", count: 32)
            return recipe
        }
    }

    private static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// `Recipe.encoded()` of `Scene.recipe` for `frame.ARW`, at version 2, taken on `main` before `Recipe` gained
    /// version 22 (`Recipe.swift` as at 129ad4b9).
    private static let ordinaryDigest = "5ae5095934ddaafb02a84f81afb07d155237a26408591f65fc85c6dbc0b8f427"

    @Test func anOrdinaryFramesRecipeKeepsItsVersionAndItsBytes() throws {
        let scene = try Scene()
        defer { try? FileManager.default.removeItem(at: scene.root) }
        let recipe = try scene.recipe(for: try scene.frame("frame.ARW"))
        #expect(recipe.version == 2 && recipe.requiredVersion == 2)
        let bytes = try recipe.encoded()
        #expect(Self.sha256(bytes) == Self.ordinaryDigest)
        #expect(try Recipe.decodeStrict(bytes).encoded() == bytes)
    }

    @Test func aMergedFramesRecipeIsWrittenAtVersion22AndAnOlderBuildLeavesIt() throws {
        let scene = try Scene()
        defer { try? FileManager.default.removeItem(at: scene.root) }
        let frame = try scene.frame("DSC04101-merged.argentmerge")
        let recipe = try scene.recipe(for: frame)
        #expect(recipe.raw.fileName == "DSC04101-merged.argentmerge")
        #expect(recipe.version == 22 && recipe.requiredVersion == 22)
        let bytes = try recipe.encoded()
        #expect(try Recipe.decodeStrict(bytes) == recipe)
        // The build before merged frames reads version 21 at most: it refuses the recipe, and keeps the file.
        #expect(throws: Recipe.ReadFailure.unsupportedVersion(22)) { try Recipe.decodeStrict(bytes, readerVersion: 21) }
        // Only the source decides it: the same recipe of a raw is the version it needs.
        let ordinary = try scene.recipe(for: try scene.frame("DSC04101.ARW"))
        #expect(ordinary.requiredVersion == 2)
    }

    @Test func aMergedFramesRecipeCannotClaimAnEarlierVersion() throws {
        let scene = try Scene()
        defer { try? FileManager.default.removeItem(at: scene.root) }
        var recipe = try scene.recipe(for: try scene.frame("DSC04101-merged.ARGENTMERGE"))
        #expect(recipe.requiredVersion == 22)
        recipe.version = 21
        #expect(throws: Recipe.ReadFailure.invalid("a merged frame requires recipe version 22")) { try recipe.validate() }
    }

    /// The recipe is beside the document under its name, and found there again by the frame.
    @Test func aMergedFramesRecipeLivesBesideItsDocument() throws {
        let scene = try Scene()
        defer { try? FileManager.default.removeItem(at: scene.root) }
        let frame = try scene.frame("DSC04101-merged.argentmerge")
        let recipe = try scene.recipe(for: frame)
        let written = try RecipeStore.write(recipe, for: frame, library: scene.root.appendingPathComponent("Library"))
        #expect(written == [scene.roll.appendingPathComponent("DSC04101-merged.argent")])
        #expect(FrameFiles.companions(of: frame.url).map(\.lastPathComponent)
                == ["DSC04101-merged.argent", "DSC04101-merged.argentmasks", "DSC04101-merged.argentpatches"])
        let stored = RecipeStore.stored(for: frame, byteCount: 4096, library: scene.root.appendingPathComponent("Library"))
        #expect(stored == recipe)
    }
}

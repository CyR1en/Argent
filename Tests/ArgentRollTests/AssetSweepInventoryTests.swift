import ArgentCore
import Foundation
import Testing
@testable import ArgentRoll

@Suite struct AssetSweepInventoryTests {
    enum Directory: CaseIterable {
        case shard, journal, library
    }

    @Test(arguments: Directory.allCases)
    func neitherSweepDeletesAssetsWhenARecipeDirectoryCannotBeListed(directory: Directory) throws {
        let manager = FileManager.default
        let library = manager.temporaryDirectory.appendingPathComponent("ArgentSweep-\(UUID().uuidString)", isDirectory: true)
        defer { try? manager.removeItem(at: library) }
        let masks = MaskRasterStore(library: library), patches = PatchStore(library: library)
        let raster = try masks.store(MaskRaster(width: 16, height: 16, plane: Array(repeating: 128, count: 256)))
        let alpha = Array(repeating: UInt8.max, count: 32 * 16)
        let patch = try patches.store(RemovalPatch(box: .init(x: 100, y: 200, width: 640, height: 320), width: 32, height: 16,
                                                  rgb: Array(repeating: 0.5, count: 32 * 16 * 3), objectAlpha: alpha, effectsAlpha: alpha))
        let sha = String(repeating: "a", count: 64)
        let journal = RecipeWriter.journalURL(sha256: sha, lineage: "frame-lineage", library: library)
        let shard = journal.deletingLastPathComponent()
        let record: URL
        let unreadable: URL
        switch directory {
        case .shard:
            record = journal
            unreadable = shard
        case .journal:
            record = journal
            unreadable = shard.deletingLastPathComponent()
        case .library:
            record = library.appendingPathComponent("locked-card.argent")
            unreadable = library
        }
        try manager.createDirectory(at: record.deletingLastPathComponent(), withIntermediateDirectories: true)
        try recipe(raster: raster, patch: patch, sha: sha, library: library).encoded().write(to: record)

        let permissions = try #require(manager.attributesOfItem(atPath: unreadable.path)[.posixPermissions] as? NSNumber)
        defer { try? manager.setAttributes([.posixPermissions: permissions], ofItemAtPath: unreadable.path) }
        // Keep the library traversable so the sweep could still reach the asset stores by their known paths.
        try manager.setAttributes([.posixPermissions: directory == .library ? 0o100 : 0], ofItemAtPath: unreadable.path)
        let listingError = try #require(throws: CocoaError.self) {
            try manager.contentsOfDirectory(at: unreadable, includingPropertiesForKeys: nil)
        }
        try #require(listingError.code == .fileReadNoPermission)

        let now = Date().addingTimeInterval(8 * 86_400)
        let rasterSweep = MaskRasterStore.sweep(library: library, now: now)
        let patchSweep = PatchStore.sweep(library: library, now: now)
        #expect(rasterSweep.skipped != nil)
        #expect(patchSweep.skipped != nil)
        #expect(rasterSweep.removed.isEmpty && masks.contains(raster.id))
        #expect(patchSweep.removed.isEmpty && patches.contains(patch.id))

        try manager.setAttributes([.posixPermissions: permissions], ofItemAtPath: unreadable.path)
        #expect(try MaskRasterStore.namedRasters(in: library) == [raster.id])
        #expect(try PatchStore.namedPatches(in: library) == [patch.id])
    }

    private func recipe(raster: RasterRef, patch: PatchRef, sha: String, library: URL) throws -> Recipe {
        let frame = Frame(id: 0, url: library.appendingPathComponent("frame.ARW"), info: ARWFrameInfo())
        let stock = Stock(id: "toy", displayName: "Toy", status: "synthetic", boxSpeed: 400, densityRange: 2.5,
                          exposurePerUnit: SIMD3(0.8, 0.85, 0.8), negative: LUT3D.identity(size: 5), print: LUT3D.identity(size: 5))
        let controls = RollControls(), aim = PrintAim()
        let baseline = AutomaticBaseline(sourceSHA256: sha, stockID: stock.id, stockDigest: stock.digest, controls: controls, aim: aim,
                                         analysisVersion: ExposureAnalysis.currentVersion,
                                         baseRender: Recipe.Render(settings: controls.settings(for: stock, aim: aim), grain: .off))
        let maskFrame = try MaskFrame(orientation: 1, width: 7008, height: 4672, decoder: .raw9, lensCorrection: true)
        let selection = SmartSelection(kind: .sky, raster: raster, frame: maskFrame)
        let masks = try MaskSet(masks: [Mask(components: [MaskComponent(shape: .smart(selection))],
                                            adjustments: try ManualAdjustments(exposureEV: -0.7))])
        let edit = try ManualEdit(adjustments: ManualAdjustments(masks: masks).settingRemovals([Removal(patch: patch)]), baseline: baseline)
        var recipe = try Recipe.make(frame: frame, byteCount: 4096, stock: stock, stockDigest: stock.digest, roll: controls, own: FrameControls(),
                                     aim: aim, manual: edit, editRevision: 1, editLineage: "frame-lineage")
        recipe.raw.sha256 = sha
        return recipe
    }
}

import ArgentCore
import Foundation
import Observation
import Synchronization
import Testing
@testable import ArgentApp
@testable import ArgentRoll

@MainActor @Suite struct MovedFrameRestoreTests {
    @Test func restoringRecipesWithoutFrameChoicesDoesNotChangeOverrides() async throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let frames = try ["DSC00001.ARW", "DSC00002.ARW"].enumerated().map { index, name in
            try frame(index, at: root.appendingPathComponent(name))
        }
        let writer = RecipeWriter()
        for frame in frames {
            let recipe = recipe(for: frame, revision: 10)
            _ = try await writer.commit(recipe: recipe, for: frame, library: root)
        }
        let model = model(in: root)
        let changed = Mutex(false)
        withObservationTracking { _ = model.overrides } onChange: { changed.withLock { $0 = true } }

        try await restore(Roll(folder: root, frames: frames), in: model)

        #expect(model.overrides.isEmpty)
        #expect(!changed.withLock { $0 })
    }

    @Test func aLocalJournalSaveClearsChoicesInferredFromAnOlderIncomingSidecar() async throws {
        let files = FileManager.default
        let root = try temporaryFolder()
        defer { try? files.removeItem(at: root) }
        let destination = root.appendingPathComponent("Destination")
        try files.createDirectory(at: destination, withIntermediateDirectories: false)
        let incoming = try frame(0, at: root.appendingPathComponent("DSC00001.ARW"))
        let moved = Frame(id: 0, url: destination.appendingPathComponent(incoming.url.lastPathComponent), info: incoming.info)
        let writer = RecipeWriter()
        _ = try await writer.commit(recipe: recipe(for: incoming, revision: 10), for: incoming, library: root)
        try #require(FrameFiles.move([incoming.url], into: destination) == [.moved(moved.url)])
        let sidecar = RecipeStore.besideRaw(moved.url)
        let oldSidecar = try Data(contentsOf: sidecar)
        let previous = try #require(Recipe.decoded(oldSidecar))
        _ = try await writer.commit(recipe: recipe(for: moved, revision: 11, previous: previous), for: moved, library: root)
        try oldSidecar.write(to: sidecar, options: .atomic)
        let provisional = RestoredRoll(frames: [moved], checked: [RecipeStore.checked(for: moved, library: root)])
        try #require(provisional.overrides[moved.url]?.stock == previous.stock.id)
        let model = model(in: root)
        model.overrides = provisional.overrides

        try await restore(Roll(folder: destination, frames: [moved]), in: model)

        #expect(model.manualRecipes[moved.url]?.editRevision == 11)
        #expect(model.overrides.isEmpty)
    }

    private func restore(_ roll: Roll, in model: RollModel) async throws {
        // New files are too recent for the digest cache that journal restore reads.
        try await Task.sleep(for: .nanoseconds(SourceDigests.shared.settleNanoseconds))
        model.restoreManualSession(roll)
        let task = try #require(model.manualRestoreTask)
        await task.value
        for frame in roll.frames { try #require(model.manualReadySources[frame.url] != nil) }
    }

    private func temporaryFolder() throws -> URL {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent("argent-moved-restore-\(UUID().uuidString)")
        try files.createDirectory(at: root, withIntermediateDirectories: false)
        return root
    }

    private func frame(_ id: Int, at url: URL) throws -> Frame {
        try Data(url.lastPathComponent.utf8).write(to: url)
        return Frame(id: id, url: url, info: ARWFrameInfo())
    }

    private func recipe(for frame: Frame, revision: UInt64, previous: Recipe? = nil) -> Recipe {
        let stock = Stock(id: "test", displayName: "Test", status: "synthetic", boxSpeed: 400, densityRange: 2.5,
                          exposurePerUnit: SIMD3(0.8, 0.85, 0.8), negative: LUT3D.identity(size: 5), print: LUT3D.identity(size: 5))
        return Recipe(frame: frame, byteCount: RecipeStore.byteCount(of: frame.url), stock: stock, stockDigest: stock.digest,
                      roll: RollControls(), own: FrameControls(), previous: previous, editRevision: revision, editLineage: "test")
    }

    private func model(in root: URL) -> RollModel {
        RollModel(bookmarks: BookmarkStore(file: root.appendingPathComponent("bookmarks.json"), securityScoped: false),
                  stocksDirectory: root, decisions: AutoDecisionStore(library: root), flagStore: FlagStore(library: root),
                  recipeLibrary: root, previewCache: root.appendingPathComponent("Linear Previews"), digestsFile: nil,
                  presetStore: PresetStore(folder: root.appendingPathComponent("Presets", isDirectory: true)))
    }
}

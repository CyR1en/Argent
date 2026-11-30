import ArgentCore
import ArgentRoll
import Foundation
import Testing
@testable import ArgentApp

@MainActor @Suite struct MaskModelsStopPlacementTests {
    @Test func stoppingDuringPlacementRefreshesInstalledModels() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("argent-mask-models-stop-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let library = folder.appendingPathComponent("Recipes", isDirectory: true)
        let model = RollModel(bookmarks: BookmarkStore(file: folder.appendingPathComponent("bookmarks.json"), securityScoped: false),
                              stocksDirectory: folder, decisions: AutoDecisionStore(library: library), flagStore: FlagStore(library: library),
                              recipeLibrary: library, previewCache: folder.appendingPathComponent("Linear Previews"), digestsFile: nil,
                              presetStore: PresetStore(folder: folder.appendingPathComponent("Presets", isDirectory: true)))
        let missing = SmartAvailability.needsModels(BundledSmartMasks.needsModels(.subject))
        let engine = SessionSmartEngine()
        engine.availabilities = [.subject: missing]
        let inference = MaskInference(engine: engine, turns: DecodeTurns())
        model.smartMasks.inference = inference
        #expect(model.smartAvailability(.subject) == missing)
        #expect(model.maskModelsInstallState == .notInstalled(hasDownloadedFiles: false))

        let (placement, started) = AsyncStream<Void>.makeStream()
        let finishPlacement = DispatchSemaphore(value: 0)
        let download = model.maskModels
        download.installer = { _, _, step in
            defer { started.finish() }
            try await inference.serialized {
                started.yield(())
                guard finishPlacement.wait(timeout: .now() + 15) == .success else {
                    throw MaskModelPack.Failure.install("The test did not release placement.")
                }
                engine.lock.withLock { engine.availabilities[.subject] = .available }
            }
            step(.done)
        }

        download.start()
        var placementEvents = placement.makeAsyncIterator()
        _ = try #require(await placementEvents.next())
        download.cancel()
        #expect(download.phase == .idle)
        finishPlacement.signal()
        await download.cancelForQuit(limit: .seconds(10))

        #expect(engine.availability(of: .subject) == .available)
        #expect(model.smartAvailability(.subject) == .available)
        #expect(model.maskModelsInstallState == .downloaded)
        #expect(download.phase == .idle && download.noticeKind == .none)
    }
}

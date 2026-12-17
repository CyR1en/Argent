import ArgentRoll
import Foundation
import Testing
@testable import ArgentApp

@Suite struct ModelCachesTests {
    @Test(.enabled(if: ProcessInfo.isRunningTests))
    func aModelLeftToACachesDefaultStops() async throws {
        let stops = [
            await #expect(processExitsWith: .failure, observing: [\.standardErrorContent]) {
                let folder = FileManager.default.temporaryDirectory.appendingPathComponent("argent-model-caches-\(UUID().uuidString)")
                await MainActor.run {
                    _ = RollModel(bookmarks: BookmarkStore(file: folder.appendingPathComponent("bookmarks.json"), securityScoped: false),
                                  stocksDirectory: folder, decisions: AutoDecisionStore(library: folder),
                                  flagStore: FlagStore(library: folder), recipeLibrary: folder, digestsFile: nil,
                                  presetStore: PresetStore(folder: folder.appendingPathComponent("Presets", isDirectory: true)))
                }
            },
            await #expect(processExitsWith: .failure, observing: [\.standardErrorContent]) {
                let folder = FileManager.default.temporaryDirectory.appendingPathComponent("argent-model-caches-\(UUID().uuidString)")
                await MainActor.run {
                    _ = RollModel(bookmarks: BookmarkStore(file: folder.appendingPathComponent("bookmarks.json"), securityScoped: false),
                                  stocksDirectory: folder, decisions: AutoDecisionStore(library: folder),
                                  flagStore: FlagStore(library: folder), recipeLibrary: folder,
                                  previewCache: folder.appendingPathComponent("Linear Previews"),
                                  presetStore: PresetStore(folder: folder.appendingPathComponent("Presets", isDirectory: true)))
                }
            },
        ]
        for stop in stops {
            let said = String(decoding: try #require(stop).standardErrorContent, as: UTF8.self)
            #expect(said.contains("A test asked for Caches' Argent folder"), "\(said)")
        }
    }
}

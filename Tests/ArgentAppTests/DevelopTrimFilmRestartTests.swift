import AppKit
import ArgentCore
@testable import ArgentRoll
import Metal
import SwiftUI
import Testing
@testable import ArgentApp

#if DEBUG
@MainActor @Suite struct DevelopTrimFilmRestartTests {
    @Test func aVisibleCellGetsItsFilmAfterDevelopCancelsTheRequest() async throws {
        try await DevelopFrameStateTests.withModel { model, frames, fixture in
            _ = try #require(await model.settledDecision())
            let frame = frames[0], stock = model.stockIndex
            let settings = model.settings(for: frame, stock: stock), space = model.output.space
            let films = try #require(model.films)
            let queue = films.decodeQueue
            try keepSheetDecode(for: frame, in: fixture.folder, using: films)
            queue.isSuspended = true
            defer { queue.isSuspended = false }

            let (window, _) = ContextMenuTests.window(FrameCell(frame: frame, width: 120, stock: stock).environment(model))
            defer {
                window.close()
                SheetProbe.films.removeValue(forKey: frame.url)
            }
            try #require(try await waitUntil { !queue.operations.isEmpty }, "The visible cell did not request a decode")
            let original = try #require(queue.operations.first)
            #expect(SheetProbe.films[frame.url] == nil)

            let jobs = FlagStateTests.capture(model)
            await FlagStateTests.develop(model) { model.startDevelop(to: fixture.folder.appendingPathComponent("Export")) }
            try #require(jobs.runs.count == 1 && model.lastDevelop?.wasStopped == true)
            try #require(original.isCancelled, "Develop did not invalidate the pending decode")
            #expect(model.settings(for: frame, stock: stock) == settings && model.output.space == space)

            queue.isSuspended = false
            try #require(try await waitUntil { SheetProbe.films[frame.url] != nil },
                         "The same visible cell never showed a film after develop")
            #expect(SheetProbe.films[frame.url]?.settings == settings)
        }
    }

    /// The fixture has RAW headers for Auto. Keep a small decode on disk so the film can be made
    /// after the trim without a full RAW fixture.
    private func keepSheetDecode(for frame: Frame, in folder: URL, using films: FilmPreviews) throws {
        let gpu = try GPU()
        let texture = try gpu.texturePool.acquire(width: 12, height: 8)
        let pixels = [Float16](repeating: 0.18, count: 12 * 8 * 4)
        pixels.withUnsafeBytes {
            texture.texture.replace(region: MTLRegionMake2D(0, 0, 12, 8), mipmapLevel: 0,
                                    withBytes: $0.baseAddress!, bytesPerRow: 12 * 8)
        }
        let version = films.decoderChoices.choice(for: frame.url).decoderVersion
        let key = try #require(LinearDiskCache.key(for: frame.url, longSide: FilmPreviews.previewLongSide,
                                                   decoderVersion: version, lensCorrection: false))
        let disk = LinearDiskCache(folder: folder.appendingPathComponent("Linear Previews"))
        disk.store(LinearFrame(image: texture, decoderVersion: version, scale: 0.125), key: key)
        disk.flush()
    }

    private func waitUntil(_ condition: () -> Bool) async throws -> Bool {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        return condition()
    }
}
#endif

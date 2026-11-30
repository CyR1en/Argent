import ArgentCore
import ArgentRoll
import Foundation
import Testing
@testable import ArgentApp

@MainActor @Suite(.serialized) struct InFlightFileWorkTests {
    @Test func quitCancelsTheCopyAndWaitsForItsCompletedFramesToBeCounted() async throws {
        try await withModel { model, source, destination in
            let first = try writeRaw("DSC01.ARW", in: source)
            let second = try writeRaw("DSC02.ARW", in: source)
            let card = Card(volume: source, name: "Card", rawCount: 2)
            let inputs = [first, second].map { CullInput(path: $0.lastPathComponent, captureDate: nil, scores: nil) }
            var review = ImportReview(card: card, frames: inputs, headers: [], settings: CullSettings(), culling: false)
            review.name = "Imported Roll"
            let saved = UserDefaults.standard.data(forKey: ImportSettings.key)
            model.importSettings.destination = .folder(destination)
            UserDefaults.standard.set(saved, forKey: ImportSettings.key)
            model.importSession = .reviewing(review)

            let (firstLanded, landed) = AsyncStream.makeStream(of: Void.self)
            let (copyIsRunning, releaseCopy) = AsyncStream.makeStream(of: Void.self)
            defer { releaseCopy.finish() }
            model.keeperCopy = { raws, folder, progress in
                defer { landed.finish() }
                // The first frame is copied and verified on disk. Hold the import there until it is cancelled.
                return try await KeeperCopy.run(Array(raws.prefix(1)), to: folder, allowsRawsVolume: true) { raw, outcome in
                    await progress(raw, outcome)
                    landed.finish()
                    for await _ in copyIsRunning {}
                }
            }
            model.startCopy()
            let copying = try #require(model.importTask)
            for await _ in firstLanded {}

            model.isQuitting = true
            // Release the test copy if quit waits without cancelling it.
            let deadline = Task {
                try await Task.sleep(for: .seconds(5))
                releaseCopy.finish()
            }
            await model.finishWritesForQuit()
            deadline.cancel()
            let folder = destination.appendingPathComponent(review.folderName, isDirectory: true)
            #expect(copying.isCancelled)
            if case .reviewing(let stopped) = model.importSession {
                #expect(stopped.stop?.imported == ImportedFrames(count: 1, folder: folder))
            } else {
                Issue.record("Quit returned before the copy restored the import review")
            }

            // Drain the copy before the test's folder goes away, even if quit returned too early.
            model.cancelCopy()
            await copying.value
            let files = try FileManager.default.contentsOfDirectory(atPath: folder.path)
            #expect(files == [first.lastPathComponent])
            #expect(try Data(contentsOf: folder.appendingPathComponent(first.lastPathComponent)) == Data(contentsOf: first))
        }
    }

    @Test func theFirstOpenOfAMoveDestinationIncludesTheFrameStillOnItsWay() async throws {
        try await withModel { model, source, destination in
            let arrival = try writeRaw("DSC01.ARW", in: source)
            let existing = try writeRaw("DSC02.ARW", in: destination)
            await model.open(source)

            let (canArrive, releaseMove) = AsyncStream.makeStream(of: Void.self)
            let moving = Task {
                for await _ in canArrive {}
                #expect(FrameFiles.move([arrival], into: destination).map(\.isMoved) == [true])
                model.frameMoveTask = nil
            }
            model.frameMoveTask = moving
            // An early open lets the frame arrive only after it has installed its snapshot.
            // When open waits for the move, the deadline lets the frame arrive first.
            let deadline = Task {
                try await Task.sleep(for: .seconds(2))
                releaseMove.finish()
            }
            await model.open(destination)
            releaseMove.finish()
            deadline.cancel()
            await moving.value

            #expect(model.roll?.folder.canonicalPath == destination.canonicalPath)
            #expect(model.roll?.frames.map(\.url.lastPathComponent) == [arrival.lastPathComponent, existing.lastPathComponent])
        }
    }

    @Test func openingTheMoveDestinationLetsAMoveFinishSavingFirst() async throws {
        try await withModel { model, source, destination in
            let raw = try writeRaw("DSC01.ARW", in: source)
            let target = try #require(model.bookmarks.addRoll(destination, origin: .inPlace))
            await model.open(source)
            await model.manualRestoreTask?.value
            let frame = try #require(model.roll?.frames.first)

            let (savePending, finishSave) = AsyncStream.makeStream(of: Void.self)
            defer { finishSave.finish() }
            let saving = Task { for await _ in savePending {} }
            model.manualSaveTasks[frame.url] = saving
            model.moveFrames([frame], toRoll: target.id)
            let moving = try #require(model.frameMoveTask)

            // Keep the save pending until the destination open first suspends on the main actor.
            let release = Task { finishSave.finish() }
            await model.open(destination)

            let arrival = destination.appendingPathComponent(raw.lastPathComponent)
            #expect(model.roll?.folder.canonicalPath == destination.canonicalPath)
            #expect(model.roll?.frames.map(\.url.canonicalPath) == [arrival.canonicalPath])
            await release.value
            await moving.value
            #expect(!FileManager.default.fileExists(atPath: raw.path))
        }
    }

    private func withModel(_ body: (RollModel, URL, URL) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("argent-in-flight-\(UUID().uuidString)")
        let source = root.appendingPathComponent("Source", isDirectory: true)
        let destination = root.appendingPathComponent("Destination", isDirectory: true)
        let library = root.appendingPathComponent("Library", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        for folder in [source, destination, library] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        let model = RollModel(bookmarks: BookmarkStore(file: root.appendingPathComponent("bookmarks.json"), securityScoped: false),
                              stocksDirectory: library, decisions: AutoDecisionStore(library: library), flagStore: FlagStore(library: library),
                              recipeLibrary: library, previewCache: root.appendingPathComponent("Linear Previews"), digestsFile: nil,
                              presetStore: PresetStore(folder: root.appendingPathComponent("Presets", isDirectory: true)))
        try await body(model, source, destination)
        await model.manualRestoreTask?.value
        await model.flagSave?.value
    }

    private func writeRaw(_ name: String, in folder: URL) throws -> URL {
        let raw = folder.appendingPathComponent(name)
        try writeSequenceHeader(raw, captured: "2026:11:29 08:00:00", tail: Data(UUID().uuidString.utf8))
        return raw
    }
}

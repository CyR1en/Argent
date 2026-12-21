import ArgentCore
import ArgentRoll
import CoreGraphics
import Foundation
import ImageIO
import Observation
import SwiftUI
import Testing
@testable import ArgentApp

@MainActor @Suite(.serialized) struct LibraryCoverTests {
    private final class ScanActivity: @unchecked Sendable {
        private let lock = NSLock()
        private var active = 0
        private var maximum = 0
        private var folders: [URL] = []

        func begin(_ folder: URL) {
            lock.withLock {
                active += 1
                maximum = max(maximum, active)
                folders.append(folder)
            }
        }

        func end() { lock.withLock { active -= 1 } }
        var peak: Int { lock.withLock { maximum } }
        var scanned: [URL] { lock.withLock { folders } }
    }

    private final class ReaderCalls: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0

        func record() { lock.withLock { count += 1 } }
        var value: Int { lock.withLock { count } }
    }

    private func model(in folder: URL) -> RollModel {
        RollModel(bookmarks: BookmarkStore(file: folder.appendingPathComponent("bookmarks.json"), securityScoped: false),
                  stocksDirectory: folder, decisions: AutoDecisionStore(library: folder),
                  flagStore: FlagStore(library: folder), recipeLibrary: folder,
                  previewCache: folder.appendingPathComponent("Previews"), digestsFile: nil,
                  presetStore: PresetStore(folder: folder.appendingPathComponent("Presets", isDirectory: true)))
    }

    private nonisolated static func image(width: Int = 8) -> CGImage {
        CGContext(data: nil, width: width, height: 8, bitsPerComponent: 8, bytesPerRow: 0,
                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!.makeImage()!
    }

    private nonisolated static func writeJPEG(_ image: CGImage, to url: URL) throws {
        let destination = try #require(CGImageDestinationCreateWithURL(url as CFURL, "public.jpeg" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        #expect(CGImageDestinationFinalize(destination))
    }

    private func writeLegacyCover(for id: UUID, in model: RollModel) throws {
        let directory = model.coverStore.folder.appendingPathComponent(id.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Self.writeJPEG(Self.image(width: 8), to: directory.appendingPathComponent("00.jpg"))
    }

    private nonisolated static func previewARW(frame: Int) -> Data {
        let jpeg = NSMutableData()
        let destination = CGImageDestinationCreateWithData(jpeg, "public.jpeg" as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, image(width: 8 + frame), nil)
        CGImageDestinationFinalize(destination)
        func u16(_ value: Int) -> [UInt8] { [UInt8(value & 255), UInt8((value >> 8) & 255)] }
        func u32(_ value: Int) -> [UInt8] { (0..<4).map { UInt8((value >> (8 * $0)) & 255) } }
        func entry(_ tag: Int, _ type: Int, _ count: Int, _ value: Int) -> [UInt8] {
            u16(tag) + u16(type) + u32(count) + u32(value)
        }
        let exif = 50, dateOffset = 68
        let date = Array(String(format: "2026:11:11 10:00:%02d", frame).utf8) + [0]
        let jpegOffset = dateOffset + date.count
        let header = [0x49, 0x49] + u16(42) + u32(8)
            + u16(3) + entry(0x0201, 4, 1, jpegOffset) + entry(0x0202, 4, 1, jpeg.length)
            + entry(0x8769, 4, 1, exif) + u32(0)
            + u16(1) + entry(0x9003, 2, date.count, dateOffset) + u32(0) + date
        return Data(header) + (jpeg as Data)
    }

    @Test(arguments: [false, true])
    func removedRollDoesNotRegainCovers(readd: Bool) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("argent-covers-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let model = model(in: folder)
        let bookmarks = model.bookmarks
        let id = try #require(bookmarks.addRoll(folder, origin: .inPlace)?.id)
        let release = DispatchSemaphore(value: 0)
        let (started, signal) = AsyncStream<Void>.makeStream()
        let work = try #require(model.readCovers(for: id) {
            signal.yield(())
            release.wait()
            return [Self.image()]
        })
        for await _ in started { break }
        model.removeLibraryRoll(id: id)
        if readd {
            let replacement = try #require(bookmarks.addRoll(folder, origin: .inPlace)?.id)
            #expect(replacement != id)
            await model.readCovers(for: replacement) { [Self.image(width: 16)] }?.value
            #expect(model.rollCovers[replacement]?.first?.thumbnail.width == 16)
            #expect(model.coverStore.covers(for: replacement).first?.thumbnail.width == 16)
        }
        release.signal()
        await work.value
        #expect(model.rollCovers[id] == nil)
        #expect(model.coverStore.covers(for: id).isEmpty)
        #expect(!FileManager.default.fileExists(atPath: model.coverStore.folder.appendingPathComponent(id.uuidString).path))
    }

    @Test(arguments: [false, true])
    func undoPreservesEveryCachedJPEGAfterRelaunchEvenWhenTheDriveIsOffline(loaded: Bool) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("argent-undo-covers-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let drive = folder.appendingPathComponent("Drive")
        try FileManager.default.createDirectory(at: drive, withIntermediateDirectories: true)
        let first = model(in: folder)
        let id = try #require(first.bookmarks.addRoll(drive, origin: .inPlace)?.id)
        first.library = first.bookmarks.rolls
        let images = (1...RollCoverStore.count).map { Self.image(width: 8 + $0) }
        first.coverStore.keep(images, for: id)
        let directory = first.coverStore.folder.appendingPathComponent(id.uuidString)
        func files() throws -> [Data] {
            try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
                .sorted { $0.lastPathComponent < $1.lastPathComponent }.map { try Data(contentsOf: $0) }
        }
        let before = try files()
        try #require(before.count == images.count)
        try FileManager.default.removeItem(at: drive)
        first.unavailableRolls.insert(id)
        if loaded { await first.loadLibraryCovers().value }
        let previous = first.coverStore.beginRead(for: id)
        let removal = try #require(first.removeLibraryRollWithUndo(id: id))
        #expect(first.coverStore.covers(for: id).isEmpty)
        first.coverStore.keep([Self.image()], for: id, generation: previous)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        await first.restoreLibraryRoll(removal)?.value
        first.coverStore.keep([Self.image()], for: id, generation: previous)
        if loaded { #expect(first.rollCovers[id]?.map(\.thumbnail.width) == images.map(\.width)) }
        let next = model(in: folder)
        await next.bookmarks.sweepExpiredCovers(in: next.coverStore)
        next.unavailableRolls.insert(id)
        await next.loadLibraryCovers().value
        #expect(next.rollCovers[id]?.map(\.thumbnail.width) == images.map(\.width))
        #expect(try files() == before)
    }

    @Test func relaunchDuringUndoClearsOnlyPreviewsOfPersistedRemovals() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("argent-pending-covers-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let first = model(in: folder)
        let removed = try #require(first.bookmarks.addRoll(folder, origin: .inPlace))
        let keptFolder = folder.appendingPathComponent("Kept")
        try FileManager.default.createDirectory(at: keptFolder, withIntermediateDirectories: true)
        let kept = try #require(first.bookmarks.addRoll(keptFolder, origin: .inPlace))
        let unrelated = UUID()
        for id in [removed.id, kept.id, unrelated] { first.coverStore.keep([Self.image()], for: id) }
        let receipt = try #require(first.removeLibraryRollWithUndo(id: removed.id))
        defer { withExtendedLifetime(receipt) {} }
        let next = model(in: folder)
        #expect(next.coverStore.covers(for: removed.id).count == 1)
        await next.bookmarks.sweepExpiredCovers(in: next.coverStore)
        #expect(next.coverStore.covers(for: removed.id).isEmpty)
        #expect(next.coverStore.covers(for: kept.id).count == 1)
        #expect(next.coverStore.covers(for: unrelated).count == 1)
        #expect(next.library == [kept])

        next.coverStore.keep([Self.image(width: 19)], for: removed.id)
        let later = model(in: folder)
        await later.bookmarks.sweepExpiredCovers(in: later.coverStore)
        #expect(later.coverStore.covers(for: removed.id).first?.thumbnail.width == 19)
    }

    @Test func launchCleanupRespectsSavedRollsAndNewUndoWindows() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("argent-kept-covers-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let first = model(in: folder)
        let id = try #require(first.bookmarks.addRoll(folder, origin: .inPlace)?.id)
        first.coverStore.keep([Self.image()], for: id)
        let file = first.bookmarks.file
        var saved = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        saved["pendingCoverRemovals"] = [id.uuidString]
        try JSONSerialization.data(withJSONObject: saved).write(to: file, options: .atomic)
        let next = model(in: folder)
        await next.bookmarks.sweepExpiredCovers(in: next.coverStore)
        #expect(next.coverStore.covers(for: id).count == 1)
        let removal = try #require(next.removeLibraryRollWithUndo(id: id))
        await next.bookmarks.sweepExpiredCovers(in: next.coverStore)
        await next.restoreLibraryRoll(removal)?.value
        #expect(next.coverStore.covers(for: id).count == 1)
    }

    @Test func expiringUndoDeletesOnlyTheForgottenRollsPreviews() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("argent-expire-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let model = model(in: folder)
        let id = try #require(model.bookmarks.addRoll(folder, origin: .inPlace)?.id)
        let other = UUID()
        model.coverStore.keep([Self.image()], for: id)
        model.coverStore.keep([Self.image(width: 16)], for: other)
        let directory = model.coverStore.folder.appendingPathComponent(id.uuidString)
        withExtendedLifetime(try #require(model.removeLibraryRollWithUndo(id: id))) {
            #expect(model.coverStore.covers(for: id).isEmpty)
            #expect(FileManager.default.fileExists(atPath: directory.appendingPathComponent("00.jpg").path))
        }
        #expect(!FileManager.default.fileExists(atPath: directory.path))
        #expect(model.coverStore.covers(for: other).first?.thumbnail.width == 16)
    }

    @Test(arguments: [false, true])
    func refreshedCoversWinOverStaleProduction(staleFinishesFirst: Bool) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("argent-covers-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let model = model(in: folder)
        let id = try #require(model.bookmarks.addRoll(folder, origin: .inPlace)?.id)
        let oldRelease = DispatchSemaphore(value: 0), newRelease = DispatchSemaphore(value: 0)
        let (oldStarted, oldSignal) = AsyncStream<Void>.makeStream()
        let old = try #require(model.readCovers(for: id) {
            oldSignal.yield(())
            oldRelease.wait()
            return [Self.image()]
        })
        for await _ in oldStarted { break }
        model.invalidateLibraryCovers(id)
        let (newStarted, newSignal) = AsyncStream<Void>.makeStream()
        let new = try #require(model.readCovers(for: id) {
            newSignal.yield(())
            newRelease.wait()
            return [Self.image(width: 16)]
        })
        for await _ in newStarted { break }
        if staleFinishesFirst {
            oldRelease.signal()
            await old.value
            #expect(model.coverReads.contains(id))
            #expect(model.rollCovers[id] == nil)
            #expect(model.coverStore.covers(for: id).isEmpty)
            newRelease.signal()
            await new.value
        } else {
            newRelease.signal()
            await new.value
            oldRelease.signal()
            await old.value
        }
        #expect(model.rollCovers[id]?.first?.thumbnail.width == 16)
        #expect(model.coverStore.covers(for: id).first?.thumbnail.width == 16)
        #expect(!model.coverReads.contains(id))
    }

    @Test func cancellingAfterTheJPEGCommitDoesNotPublishTheRead() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("argent-cancel-cover-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let model = model(in: folder)
        let id = try #require(model.bookmarks.addRoll(folder, origin: .inPlace)?.id)
        model.coverUpgradesNeeded.insert(id)
        let release = DispatchSemaphore(value: 0)
        let (started, signal) = AsyncStream<Void>.makeStream()
        let read = try #require(model.readCovers(for: id) {
            signal.yield(())
            release.wait()
            return [Self.image(width: 720)]
        })
        for await _ in started { break }

        // Hold the main actor until the background write has committed, before the read can publish.
        let jpeg = model.coverStore.folder.appendingPathComponent("\(id)/00.jpg")
        let deadline = ContinuousClock.now + .seconds(3)
        release.signal()
        while !FileManager.default.fileExists(atPath: jpeg.path), .now < deadline { usleep(1_000) }
        read.cancel()
        await read.value
        try #require(model.coverStore.covers(for: id).count == 1)
        #expect(!model.coverReads.contains(id))
        #expect(model.rollCovers[id] == nil)
        #expect(model.coverUpgradesNeeded.contains(id))
    }

    @Test func emptyProductionFinishesWithoutPersisting() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("argent-covers-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let model = model(in: folder)
        let id = try #require(model.bookmarks.addRoll(folder, origin: .inPlace)?.id)
        await model.readCovers(for: id) { [] }?.value
        #expect(model.rollCovers[id]?.isEmpty == true)
        #expect(!model.coverReads.contains(id))
        #expect(!FileManager.default.fileExists(atPath: model.coverStore.folder.appendingPathComponent(id.uuidString).path))
    }

    private struct PreviewProbe: View {
        let id: UUID
        let displayed: AsyncStream<LibraryCoverDisplay>.Continuation
        @Environment(RollModel.self) private var model

        var body: some View {
            if let cover = model.rollCovers[id]?.first {
                LibraryCoverPreview(cover: cover) { display in
                    Color.clear.onChange(of: display, initial: true) { displayed.yield(display) }
                }
            }
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func switchingPreviewsShowsOnlyTheRequestedThumbnailUntilValidation() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("argent-view-preview-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let model = model(in: folder)
        let store = model.coverStore, id = UUID()
        let pair = try #require(store.keep([Self.image(width: 640), Self.image(width: 720)], for: id))
        let first = try #require(pair.first), last = try #require(pair.last)
        let (updates, signal) = AsyncStream<LibraryCoverDisplay>.makeStream()
        defer { signal.finish() }
        model.rollCovers[id] = [first]
        let probe = PreviewProbe(id: id, displayed: signal).environment(model)
        let (window, _) = ContextMenuTests.window(probe)
        defer { window.close() }
        func imagesThroughValidation(of cover: RollCoverStore.Cover) async throws -> [CGImage] {
            let source = try #require(cover.source)
            var images: [CGImage] = []
            for await display in updates {
                images.append(display.image)
                if display.completedSource == source { return images }
            }
            throw CancellationError()
        }
        let initial = try await imagesThroughValidation(of: first)
        #expect(initial.first === first.thumbnail)
        #expect(initial.last?.width == 640)

        model.rollCovers[id] = [last]
        let switched = try await imagesThroughValidation(of: last)
        #expect(switched.first === last.thumbnail)
        #expect(switched.last?.width == 720)
        #expect(!switched.contains { $0.width == 640 })

        try FileManager.default.removeItem(at: store.folder.appendingPathComponent("\(id)/00.jpg"))
        model.rollCovers[id] = [first]
        let deleted = try await imagesThroughValidation(of: first)
        #expect(deleted.allSatisfy { $0 === first.thumbnail })

        store.setAsideForUndo(id).restore()
        model.rollCovers[id] = [last]
        let invalidated = try await imagesThroughValidation(of: last)
        #expect(invalidated.allSatisfy { $0 === last.thumbnail })
    }

    @Test(arguments: [false, true])
    func failedFirstWriteStillShowsThumbnailsAndAllowsARetry(fromFolder: Bool) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("argent-first-cover-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let model = model(in: folder)
        let id = try #require(model.bookmarks.addRoll(folder, origin: .inPlace)?.id)
        model.library = model.bookmarks.rolls
        let cache = model.coverStore.folder
        try Data().write(to: URL(fileURLWithPath: cache.path, isDirectory: false))
        if fromFolder {
            model.libraryCoverReader = { _ in .init(frameCount: 1, firstCapture: nil, covers: [Self.image(width: 720)]) }
            await model.loadLibraryCovers().value
        } else {
            await model.readCovers(for: id) { [Self.image(width: 720)] }?.value
        }
        let fallback = try #require(model.rollCovers[id]?.first)
        #expect(fallback.thumbnail.width == 320)
        #expect(fallback.source == nil)
        #expect(model.coverUpgradesNeeded.contains(id))
        await model.readCovers(for: id) { [Self.image(width: 24)] }?.value
        #expect(model.rollCovers[id]?.first?.thumbnail.width == 24)
        #expect(model.rollCovers[id]?.first?.source == nil)
        try FileManager.default.removeItem(atPath: cache.path)
        await model.readCovers(for: id) { [Self.image(width: 720)] }?.value
        let source = try #require(model.rollCovers[id]?.first?.source)
        #expect(await model.coverStore.preview(for: source)?.width == 720)
        #expect(!model.coverUpgradesNeeded.contains(id))
    }

    @Test(arguments: [false, true])
    func failedCoverWriteKeepsThePublishedThumbnailsAndAllowsARetry(afterUndo: Bool) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("argent-failed-cover-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let model = model(in: folder)
        let id = try #require(model.bookmarks.addRoll(folder, origin: .inPlace)?.id)
        await model.readCovers(for: id) { [Self.image(width: 16)] }?.value
        let cache = model.coverStore.folder, saved = folder.appendingPathComponent("saved")
        try FileManager.default.moveItem(at: cache, to: saved)
        try Data().write(to: URL(fileURLWithPath: cache.path, isDirectory: false))
        await model.readCovers(for: id) { [Self.image(width: 24)] }?.value
        #expect(model.rollCovers[id]?.first?.thumbnail.width == 16)
        #expect(model.coverUpgradesNeeded.contains(id))
        try FileManager.default.removeItem(atPath: cache.path)
        try FileManager.default.moveItem(at: saved, to: cache)
        if afterUndo {
            model.unavailableRolls.insert(id)
            let removed = try #require(model.removeLibraryRollWithUndo(id: id))
            await model.restoreLibraryRoll(removed)?.value
            let source = try #require(model.rollCovers[id]?.first?.source)
            #expect(await model.coverStore.preview(for: source)?.width == 16)
            #expect(model.coverUpgradesNeeded.contains(id))
            model.unavailableRolls.remove(id)
        }
        await model.readCovers(for: id) { [Self.image(width: 24)] }?.value
        #expect(model.rollCovers[id]?.first?.thumbnail.width == 24)
        #expect(!model.coverUpgradesNeeded.contains(id))
    }

    @Test func openRollCoversPublishWhileColdScanSlotsAreFull() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("argent-cover-bound-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let model = model(in: folder)
        let release = DispatchSemaphore(value: 0)
        let limit = RollModel.coverScanLimit
        defer { for _ in 0..<limit { release.signal() } }
        for index in 0..<limit {
            let directory = folder.appendingPathComponent("Roll-\(index)")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try Self.previewARW(frame: 0).write(to: directory.appendingPathComponent("frame.ARW"))
            _ = try #require(model.bookmarks.addRoll(directory, origin: .inPlace))
        }
        model.library = model.bookmarks.rolls
        let (started, signal) = AsyncStream<Void>.makeStream()
        model.libraryCoverReader = { directory in
            signal.yield(())
            release.wait()
            return RollCoverStore.read(directory)
        }
        let scans = model.loadLibraryCovers()
        var starts = started.makeAsyncIterator()
        for _ in 0..<limit { _ = await starts.next() }
        _ = await model.libraryCoverPreparation?.value
        #expect(model.activeCoverScans == limit)
        #expect(model.pendingCoverScans.isEmpty)

        let id = UUID()
        let work = try #require(model.readCovers(for: id) { [Self.image(width: 16)] })
        await work.value
        #expect(model.rollCovers[id]?.map(\.thumbnail.width) == [16])
        #expect(model.coverStore.covers(for: id).map(\.thumbnail.width) == [16])
        #expect(!model.coverReads.contains(id))
        #expect(model.activeCoverScans == limit)
        #expect(model.pendingCoverScans.isEmpty)

        for _ in 0..<limit { release.signal() }
        await scans.value
        #expect(model.activeCoverScans == 0)
        #expect(model.coverReads.isEmpty)
    }

    @Test(arguments: [false, true])
    func coldScansAreBoundedAndCompleteInPageOrder(oldestFirst: Bool) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("argent-library-queue-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let model = model(in: folder)
        var ids: [UUID] = []
        for index in 0..<12 {
            let directory = folder.appendingPathComponent("Roll-\(index)")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            for frame in 0..<14 {
                try Self.previewARW(frame: frame).write(to: directory.appendingPathComponent("frame-\(14 - frame).ARW"))
            }
            try Data("unreadable raw".utf8).write(to: directory.appendingPathComponent("broken.ARW"))
            ids.append(try #require(model.bookmarks.addRoll(directory, origin: .inPlace, at: Date(timeIntervalSince1970: Double(index)))?.id))
        }
        var bypass: [UUID] = []
        for (index, name) in ["Empty", "Offline", "Warm"].enumerated() {
            let directory = folder.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            if name == "Offline" { try Self.previewARW(frame: 0).write(to: directory.appendingPathComponent("frame.ARW")) }
            let date = oldestFirst ? 100 + index : -100 - index
            bypass.append(try #require(model.bookmarks.addRoll(directory, origin: .inPlace, at: Date(timeIntervalSince1970: Double(date)))?.id))
        }
        let warm = bypass[2]
        model.coverStore.keep([Self.image(width: 32)], for: warm)
        model.unavailableRolls.insert(bypass[1])
        model.library = model.bookmarks.rolls
        let expected = model.libraryRolls(oldestFirst: oldestFirst).filter { ids.contains($0.id) }
        let release = DispatchSemaphore(value: 0)
        let (started, signal) = AsyncStream<String>.makeStream()
        let activity = ScanActivity()
        let limit = RollModel.coverScanLimit
        model.libraryCoverReader = { directory in
            if directory.lastPathComponent == "Empty" { return RollCoverStore.read(directory) }
            activity.begin(directory)
            defer { activity.end() }
            signal.yield(directory.lastPathComponent)
            if activity.peak > limit { release.signal() }
            release.wait()
            return RollCoverStore.read(directory)
        }
        let work = model.loadLibraryCovers(oldestFirst: oldestFirst)
        _ = await model.libraryCoverPreparation?.value
        #expect(model.activeCoverScans == limit)
        #expect(model.pendingCoverScans.count == ids.count + 1 - limit)
        #expect(model.rollCovers[warm]?.first?.thumbnail.width == 32)
        #expect(model.rollCovers[bypass[0]]?.isEmpty == true)
        #expect(model.rollCovers[bypass[1]]?.isEmpty == true)
        var starts = started.makeAsyncIterator()
        var first: [String] = []
        for _ in 0..<limit { if let name = await starts.next() { first.append(name) } }
        #expect(Set(first) == Set(expected.prefix(limit).map(\.name)))
        let removed = try #require(expected.last?.id)
        model.removeLibraryRoll(id: removed)
        for _ in 0..<(ids.count + bypass.count) { release.signal() }
        await work.value
        #expect(model.coverReads.isEmpty)
        #expect(model.activeCoverScans == 0)
        #expect(model.rollCovers[removed] == nil)
        #expect(model.coverStore.covers(for: removed).isEmpty)
        #expect(activity.peak == limit)
        #expect(activity.scanned.count == ids.count - 1)
        #expect(!activity.scanned.contains { $0.path == expected.last?.path })
        for entry in expected where entry.id != removed {
            let unbounded = try #require(RollCoverStore.read(URL(fileURLWithPath: entry.path)))
            #expect(unbounded.covers.map(\.width) == RollCoverStore.spread(15, RollCoverStore.count).filter { $0 < 14 }.map { 8 + $0 })
            #expect(model.rollCovers[entry.id]?.map(\.thumbnail.width) == unbounded.covers.map(\.width))
            #expect(model.bookmarks.roll(id: entry.id)?.frameCount == unbounded.frameCount)
            #expect(model.bookmarks.roll(id: entry.id)?.firstCapture == unbounded.firstCapture)
        }
    }

    @Test func onlineLegacyCoverIsUpgradedInTheBackground() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("argent-legacy-online-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let roll = folder.appendingPathComponent("Roll")
        try FileManager.default.createDirectory(at: roll, withIntermediateDirectories: true)
        try Self.previewARW(frame: 10).write(to: roll.appendingPathComponent("frame.ARW"))
        let model = model(in: folder)
        let id = try #require(model.bookmarks.addRoll(roll, origin: .inPlace)?.id)
        model.library = model.bookmarks.rolls
        try writeLegacyCover(for: id, in: model)
        #expect(!FileManager.default.fileExists(atPath: model.coverStore.folder.appendingPathComponent("versions.json").path))
        #expect(model.coverStore.covers(for: id).first?.thumbnail.width == 8)
        #expect(model.coverStore.needsUpgrade(for: id))

        await model.loadLibraryCovers().value
        #expect(model.rollCovers[id]?.first?.thumbnail.width == 18)
        #expect(!model.coverStore.needsUpgrade(for: id))
    }

    @Test func offlineLegacyCoverStaysDisplayedAndIsNotRescanned() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("argent-legacy-offline-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let roll = folder.appendingPathComponent("Roll")
        try FileManager.default.createDirectory(at: roll, withIntermediateDirectories: true)
        try Self.previewARW(frame: 10).write(to: roll.appendingPathComponent("frame.ARW"))
        let model = model(in: folder)
        let id = try #require(model.bookmarks.addRoll(roll, origin: .inPlace)?.id)
        model.library = model.bookmarks.rolls
        try writeLegacyCover(for: id, in: model)
        model.unavailableRolls.insert(id)
        let calls = ReaderCalls()
        model.libraryCoverReader = { _ in
            calls.record()
            return nil
        }

        await model.loadLibraryCovers().value
        #expect(model.rollCovers[id]?.first?.thumbnail.width == 8)
        #expect(calls.value == 0)
        #expect(model.coverStore.needsUpgrade(for: id))
    }

    @Test func reconnectingAnOfflineLegacyRollUpgradesItsCoversInSession() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("argent-legacy-reconnect-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let roll = folder.appendingPathComponent("Roll")
        try FileManager.default.createDirectory(at: roll, withIntermediateDirectories: true)
        try Self.previewARW(frame: 10).write(to: roll.appendingPathComponent("frame.ARW"))
        let model = model(in: folder)
        let id = try #require(model.bookmarks.addRoll(roll, origin: .inPlace)?.id)
        model.library = model.bookmarks.rolls
        try writeLegacyCover(for: id, in: model)
        model.unavailableRolls.insert(id)

        await model.loadLibraryCovers().value
        #expect(model.rollCovers[id]?.first?.thumbnail.width == 8)
        #expect(model.coverStore.needsUpgrade(for: id))

        model.refreshLibraryAvailability()
        for _ in 0..<200 where model.rollCovers[id]?.first?.thumbnail.width != 18 || model.coverStore.needsUpgrade(for: id) {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(model.rollCovers[id]?.first?.thumbnail.width == 18)
        #expect(!model.coverStore.needsUpgrade(for: id))
    }

    @Test func repeatedUndoRestoresTheSameRollWhileItsPreviewsAreLoading() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("argent-undo-repeat-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let model = model(in: folder)
        let id = try #require(model.bookmarks.addRoll(folder, origin: .inPlace)?.id)
        await model.readCovers(for: id) { [Self.image(width: 720)] }?.value
        let first = try #require(model.removeLibraryRollWithUndo(id: id))
        let (restored, signal) = AsyncStream<Void>.makeStream()
        withObservationTracking { _ = model.library } onChange: { signal.finish() }
        let restoring = try #require(model.restoreLibraryRoll(first))
        Task { await restoring.value; signal.finish() }
        for await _ in restored {}
        let second = try #require(model.removeLibraryRollWithUndo(id: id))
        await model.restoreLibraryRoll(second)?.value
        await restoring.value
        #expect(model.library.map(\.id) == [id])
        let source = try #require(model.rollCovers[id]?.first?.source)
        #expect(await model.coverStore.preview(for: source)?.width == 720)
    }

    @Test(arguments: [false, true])
    func undoWithOneMissingJPEGKeepsTheWholeStripAndRescansWhenAvailable(offline: Bool) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("argent-undo-partial-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let model = model(in: folder)
        let id = try #require(model.bookmarks.addRoll(folder, origin: .inPlace)?.id)
        await model.readCovers(for: id) { [Self.image(width: 16), Self.image(width: 24)] }?.value
        if offline { model.unavailableRolls.insert(id) }
        let removed = try #require(model.removeLibraryRollWithUndo(id: id))
        try FileManager.default.removeItem(at: model.coverStore.folder.appendingPathComponent("\(id)/00.jpg"))
        model.libraryCoverReader = { _ in
            .init(frameCount: 2, firstCapture: nil, covers: [Self.image(width: 640), Self.image(width: 720)])
        }
        await model.restoreLibraryRoll(removed)?.value
        if offline {
            #expect(model.rollCovers[id]?.map(\.thumbnail.width) == [16, 24])
            #expect(model.rollCovers[id]?.allSatisfy { $0.source == nil } == true)
            #expect(model.coverUpgradesNeeded.contains(id))
            model.refreshLibraryAvailability()
            await model.libraryAvailabilityTask?.value
        }
        for _ in 0..<200 where model.coverReads.contains(id) {
            try await Task.sleep(for: .milliseconds(10))
        }
        let sources = try #require(model.rollCovers[id]).compactMap(\.source)
        try #require(sources.count == 2)
        #expect(await model.coverStore.preview(for: sources[0])?.width == 640)
        #expect(await model.coverStore.preview(for: sources[1])?.width == 720)
        #expect(!model.coverUpgradesNeeded.contains(id))
    }

    @Test func undoWithoutSavedJPEGsKeepsThumbnailsUntilTheRollReconnects() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("argent-undo-fallback-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let model = model(in: folder)
        let id = try #require(model.bookmarks.addRoll(folder, origin: .inPlace)?.id)
        model.rollCovers[id] = [.init(thumbnail: Self.image(width: 320))]
        model.unavailableRolls.insert(id)
        let removed = try #require(model.removeLibraryRollWithUndo(id: id))
        await model.restoreLibraryRoll(removed)?.value
        #expect(model.rollCovers[id]?.first?.thumbnail.width == 320)
        #expect(model.coverStore.needsUpgrade(for: id))

        model.libraryCoverReader = { _ in .init(frameCount: 1, firstCapture: nil, covers: [Self.image(width: 800)]) }
        model.refreshLibraryAvailability()
        await model.libraryAvailabilityTask?.value
        for _ in 0..<200 where model.coverReads.contains(id) {
            try await Task.sleep(for: .milliseconds(10))
        }
        let source = try #require(model.rollCovers[id]?.first?.source)
        #expect(await model.coverStore.preview(for: source)?.width == 800)
        #expect(!model.coverStore.needsUpgrade(for: id))
    }

    @Test func undoRestoreUpgradesLegacyCoversWhenRollReconnects() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("argent-undo-reconnect-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let roll = folder.appendingPathComponent("Roll")
        try FileManager.default.createDirectory(at: roll, withIntermediateDirectories: true)
        try Self.previewARW(frame: 10).write(to: roll.appendingPathComponent("frame.ARW"))
        let model = model(in: folder)
        let id = try #require(model.bookmarks.addRoll(roll, origin: .inPlace)?.id)
        model.library = model.bookmarks.rolls
        try writeLegacyCover(for: id, in: model)
        model.unavailableRolls.insert(id)
        await model.loadLibraryCovers().value
        #expect(model.rollCovers[id]?.first?.thumbnail.width == 8)

        let removed = try #require(model.removeLibraryRollWithUndo(id: id))
        let restore = try #require(model.restoreLibraryRoll(removed))
        await restore.value
        model.refreshLibraryAvailability()
        for _ in 0..<200 where model.rollCovers[id]?.first?.thumbnail.width != 18 || model.coverStore.needsUpgrade(for: id) {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(model.rollCovers[id]?.first?.thumbnail.width == 18)
        #expect(!model.coverStore.needsUpgrade(for: id))
    }

    @Test func invalidatingCoversDuringUndoRestoreDoesNotRestartUpgrade() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("argent-undo-invalidate-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let roll = folder.appendingPathComponent("Roll")
        try FileManager.default.createDirectory(at: roll, withIntermediateDirectories: true)
        try Self.previewARW(frame: 10).write(to: roll.appendingPathComponent("frame.ARW"))
        let model = model(in: folder)
        let id = try #require(model.bookmarks.addRoll(roll, origin: .inPlace)?.id)
        model.library = model.bookmarks.rolls
        try writeLegacyCover(for: id, in: model)
        model.unavailableRolls.insert(id)
        await model.loadLibraryCovers().value
        #expect(model.rollCovers[id]?.first?.thumbnail.width == 8)

        let calls = ReaderCalls()
        model.libraryCoverReader = { _ in
            calls.record()
            return nil
        }
        let removed = try #require(model.removeLibraryRollWithUndo(id: id))
        let restore = try #require(model.restoreLibraryRoll(removed))
        await restore.value
        model.unavailableRolls.remove(id)
        model.invalidateLibraryCovers(id)
        try await Task.sleep(for: .milliseconds(100))
        #expect(model.rollCovers[id] == nil)
        #expect(calls.value == 0)
        #expect(model.coverStore.covers(for: id).isEmpty)
    }
}

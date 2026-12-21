@testable import ArgentCore
@testable import ArgentRoll
import CoreGraphics
import Foundation
import ImageIO
import Testing

@Suite struct RollLibraryTests {
    private func temporaryFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("argent-library-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    private func store(in folder: URL) -> BookmarkStore {
        BookmarkStore(file: folder.appendingPathComponent("Bookmarks.json"), securityScoped: false)
    }

    @MainActor @Test func undoRechecksAFolderAddedWhileResolvingTheOtherBookmarks() async throws {
        let base = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: base) }
        let library = store(in: base)
        let original = base.appendingPathComponent("Original")
        let moved = base.appendingPathComponent("Moved")
        try FileManager.default.createDirectory(at: original, withIntermediateDirectories: true)
        let other = try #require(library.addRoll(base, origin: .inPlace))
        let removed = try #require(library.addRoll(original, origin: .inPlace))
        try #require(library.removeRoll(id: removed.id))
        try FileManager.default.moveItem(at: original, to: moved)
        let path = moved.canonicalPath
        let resolve = library.folderPath
        let readd = { @MainActor in
            library.folderPath = resolve
            _ = library.addRoll(moved, origin: .inPlace)
        }
        library.folderPath = { roll in
            #expect(!Thread.isMainThread)
            if roll.id == other.id {
                let added = DispatchSemaphore(value: 0)
                Task { @MainActor in
                    readd()
                    added.signal()
                }
                #expect(added.wait(timeout: .now() + 5) == .success)
            }
            return resolve(roll)
        }
        let restored = await library.restoreRoll(removed, recent: nil)
        let replacement = try #require(library.roll(atPath: path))
        #expect(!restored)
        #expect(library.rolls == [other, replacement])
        #expect(store(in: base).rolls == library.rolls)
    }

    @Test func aRollAddedAgainKeepsItsIdAndNameAndBecomesImported() throws {
        let base = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: base) }
        let folder = base.appendingPathComponent("Titos")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let library = store(in: base)
        #expect(library.rolls.isEmpty)
        let added = try #require(library.addRoll(folder, origin: .inPlace, at: Date(timeIntervalSince1970: 10)))
        #expect(added.name == "Titos" && added.origin == .inPlace && added.source == nil && added.volume == nil)
        #expect(added.date == Date(timeIntervalSince1970: 10))
        library.updateRoll(id: added.id) { $0.name = "Saturday" }
        let again = try #require(library.addRoll(folder, origin: .imported, source: "Untitled"))
        #expect(again.id == added.id && again.name == "Saturday" && again.origin == .imported && again.source == "Untitled")
        #expect(library.addRoll(folder, origin: .inPlace)?.origin == .imported)
        #expect(library.rolls.count == 1)
        #expect(library.roll(atPath: folder.path)?.id == added.id)
        #expect(library.resolve(again)?.canonicalPath == folder.canonicalPath)

        let reopened = store(in: base)
        #expect(reopened.rolls.map(\.name) == ["Saturday"])
        #expect(reopened.removeRoll(id: added.id))
        #expect(!reopened.removeRoll(id: added.id))
        #expect(store(in: base).rolls.isEmpty)
        #expect(FileManager.default.fileExists(atPath: folder.path))
    }

    @Test func theRecentsOfAStoreWrittenBeforeTheLibraryBecomeItsFirstRolls() throws {
        let base = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: base) }
        let older = base.appendingPathComponent("Misc"), newer = base.appendingPathComponent("Titos")
        for folder in [older, newer] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        let first = store(in: base)
        first.noteOpened(older, at: Date(timeIntervalSince1970: 1))
        first.noteOpened(newer, at: Date(timeIntervalSince1970: 2))
        var json = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: first.file)) as? [String: Any])
        json["rolls"] = nil
        var recents = try #require(json["recents"] as? [[String: Any]])
        var card = recents[0]
        card["path"] = "/Volumes/Untitled"
        card["name"] = "Untitled"
        recents.insert(card, at: 0)
        json["recents"] = recents
        try JSONSerialization.data(withJSONObject: json).write(to: first.file)

        let migrated = store(in: base)
        #expect(migrated.rolls.map(\.name) == ["Misc", "Titos"])
        #expect(migrated.rolls.allSatisfy { $0.origin == .inPlace && $0.opened != nil })
        #expect(migrated.rolls.map(\.added) == [Date(timeIntervalSince1970: 1), Date(timeIntervalSince1970: 2)])
        #expect(store(in: base).rolls.map(\.id) == migrated.rolls.map(\.id))
    }

    @Test func aVolumesRootAndNameAreReadFromThePath() {
        #expect(BookmarkStore.isVolumeRoot("/Volumes/Untitled"))
        #expect(!BookmarkStore.isVolumeRoot("/Volumes/T7 Shield/Rolls"))
        #expect(!BookmarkStore.isVolumeRoot("/Users/me/Pictures"))
        #expect(BookmarkStore.volumeName(ofPath: "/Volumes/T7 Shield/Rolls/Titos") == "T7 Shield")
        #expect(BookmarkStore.volumeName(ofPath: "/Users/me/Pictures/Argent/Titos") == nil)
    }

    @Test func coversSpreadFromTheFirstFrameToTheLast() {
        #expect(RollCoverStore.spread(0, 10).isEmpty)
        #expect(RollCoverStore.spread(4, 10) == [0, 1, 2, 3])
        #expect(RollCoverStore.spread(100, 10) == [0, 11, 22, 33, 44, 55, 66, 77, 88, 99])
        #expect(RollCoverStore.spread(11, 10).first == 0 && RollCoverStore.spread(11, 10).last == 10)
        #expect(RollCoverStore.spread(5, 1) == [0])
    }

    @Test func coversAreKeptInOrderReplacedAndRemoved() throws {
        let base = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: base) }
        let store = RollCoverStore(folder: base.appendingPathComponent("Roll Covers"))
        let id = UUID()
        #expect(store.covers(for: id).isEmpty)
        store.keep((1...12).map { image(width: 10 + $0) }, for: id)
        #expect(store.covers(for: id).map(\.thumbnail.width) == (1...12).map { 10 + $0 })
        store.keep([image(width: 40)], for: id)
        #expect(store.covers(for: id).map(\.thumbnail.width) == [40])
        store.remove(id)
        #expect(store.covers(for: id).isEmpty)
    }

    private func image(width: Int, height: Int = 20) -> CGImage {
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        context.setFillColor(red: 0.5, green: 0.4, blue: 0.3, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()!
    }

    @Test func previewFollowsTheDecodedThumbnailPastACorruptJPEG() async throws {
        let base = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: base) }
        let store = RollCoverStore(folder: base), id = UUID()
        store.keep([image(width: 400), image(width: 500), image(width: 600)], for: id)
        try Data("damaged".utf8).write(to: base.appendingPathComponent("\(id)/00.jpg"))
        let covers = store.covers(for: id)
        try #require(covers.count == 2)
        let first = try #require(covers[0].source)
        let second = try #require(covers[1].source)
        #expect(await store.preview(for: first)?.width == 500)
        #expect(await store.preview(for: second)?.width == 600)
    }

    @Test func cachedPreviewsRequireTheOriginalJPEG() async throws {
        let base = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: base) }
        let store = RollCoverStore(folder: base), id = UUID()
        store.keep([image(width: 800), image(width: 600)], for: id)
        let first = base.appendingPathComponent("\(id)/00.jpg")
        let second = base.appendingPathComponent("\(id)/01.jpg")
        let covers = store.covers(for: id)
        let replaced = try #require(covers.first?.source)
        let deleted = try #require(covers.last?.source)
        try #require(await store.preview(for: replaced)?.width == 800)
        try #require(await store.preview(for: deleted)?.width == 600)
        try Data(contentsOf: second).write(to: first, options: .atomic)
        try FileManager.default.removeItem(at: second)
        #expect(!store.isCurrent(replaced))
        #expect(!store.isCurrent(deleted))
        #expect(await store.preview(for: replaced) == nil)
        #expect(await store.preview(for: deleted) == nil)
        let replacement = try #require(store.covers(for: id).first?.source)
        #expect(await store.preview(for: replacement)?.width == 600)
        #expect(await store.removeExpired([id]) == [id])
        #expect(!store.isCurrent(replacement))
        #expect(await store.preview(for: replacement) == nil)
    }

    @Test func undoThumbnailFallbackStaysUpgradeableAcrossLaunches() throws {
        let base = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: base) }
        let store = RollCoverStore(folder: base), id = UUID()
        store.keep([image(width: 320)], for: id, replacing: false)
        let reopened = RollCoverStore(folder: base)
        #expect(reopened.covers(for: id).count == 1)
        #expect(reopened.needsUpgrade(for: id))
        reopened.keep([image(width: 800)], for: id)
        #expect(!reopened.needsUpgrade(for: id))
    }

    @Test func cancelledRequestsAndPreUndoSourcesCannotPopulateThePreviewCache() async throws {
        let base = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: base) }
        let store = RollCoverStore(folder: base), id = UUID()
        let source = try #require(store.keep([image(width: 720)], for: id)?.first?.source)
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await store.preview(for: source)
        }
        #expect(await cancelled.value == nil)
        #expect(store.cachedPreview(for: source) == nil)

        let removed = store.setAsideForUndo(id)
        #expect(await store.preview(for: source) == nil)
        removed.restore()
        let restored = try #require(store.covers(for: id).first?.source)
        #expect(await store.preview(for: source) == nil)
        #expect(store.cachedPreview(for: restored) == nil)
        #expect(await store.preview(for: restored)?.width == 720)
    }

    @Test func transparentThumbnailIsBlackWithZeroedRowPadding() throws {
        let context = try #require(CGContext(data: nil, width: 38, height: 18, bitsPerComponent: 8, bytesPerRow: 0,
                                             space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.clear(CGRect(x: 0, y: 0, width: 38, height: 18))
        let input = try #require(context.makeImage())
        let thumb = RollCoverStore.thumbnail(input, maxPixelSize: 19)
        let bytes = try #require(thumb.dataProvider?.data) as Data
        try #require(thumb.width == 19 && thumb.height == 9)
        try #require(bytes.count >= thumb.bytesPerRow * thumb.height)
        for y in 0..<thumb.height {
            let start = y * thumb.bytesPerRow
            let row = bytes[start..<(start + thumb.bytesPerRow)]
            #expect(row.dropFirst(thumb.width * 4).allSatisfy { $0 == 0 })
            #expect(row.prefix(thumb.width * 4).enumerated().allSatisfy { $0.offset % 4 == 3 || $0.element == 0 })
        }
    }

    @Test func coversStoreHighResolutionWithEmbeddedVersionAndBoundedPreviews() async throws {
        let base = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: base) }
        #expect(RollCoverStore.pixelSize == 800)
        #expect(RollCoverStore.thumbnailPixelSize == 320)
        #expect(RollCoverStore.formatVersion == 2)

        let store = RollCoverStore(folder: base.appendingPathComponent("Roll Covers"))
        let id = UUID()

        let directory = store.folder.appendingPathComponent(id.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let legacyJPEG = directory.appendingPathComponent("00.jpg")
        let destination = try #require(CGImageDestinationCreateWithURL(legacyJPEG as CFURL, "public.jpeg" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image(width: 8), nil)
        #expect(CGImageDestinationFinalize(destination))

        #expect(store.covers(for: id).count == 1)
        #expect(store.needsUpgrade(for: id))

        store.keep([image(width: 800, height: 533)], for: id)
        // Browsing thumbnails decode at <= thumbnailPixelSize, while on-demand preview returns full 800px.
        let thumb = try #require(store.covers(for: id).first)
        #expect(thumb.thumbnail.width == RollCoverStore.thumbnailPixelSize)
        let source = try #require(thumb.source)
        #expect(store.cachedPreview(for: source) == nil)
        let full = try #require(await store.preview(for: source))
        #expect(full.width == 800)
        #expect(store.cachedPreview(for: source)?.width == 800)

        #expect(!store.needsUpgrade(for: id))
        let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        #expect(names == ["00.jpg"])
        #expect(!FileManager.default.fileExists(atPath: store.folder.appendingPathComponent("versions.json").path))
        let reopened = RollCoverStore(folder: store.folder)
        #expect(!reopened.needsUpgrade(for: id))

        // Replacing covers bumps revision and invalidates prior cached high-res previews.
        let replaced = try #require(store.keep([image(width: 600, height: 400)], for: id)?.first?.source)
        #expect(await store.preview(for: source) == nil)
        #expect(store.cachedPreview(for: replaced) == nil)
        #expect(await store.preview(for: replaced)?.width == 600)

        store.remove(id)
        #expect(store.covers(for: id).isEmpty)
        #expect(store.cachedPreview(for: replaced) == nil)
        #expect(!store.needsUpgrade(for: id))
    }

    @Test func aFolderWithoutRawsHasNoCovers() throws {
        let base = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: base) }
        #expect(RollCoverStore.read(base) == nil)
    }

    @Test func coversAndTheDateFollowCaptureOrder() throws {
        let base = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: base) }
        let total = 14
        for number in 0..<total {
            let captured = String(format: "2026:11:11 10:00:%02d", number)
            let name = String(format: "DSC%05d.ARW", total - number)
            try Data(Self.previewARW(captured: captured, shade: Double(number) / Double(total - 1)))
                .write(to: base.appendingPathComponent(name))
        }
        let read = try #require(RollCoverStore.read(base))
        #expect(read.frameCount == total)
        let earliest = try #require(ARWFrameInfo.read(from: base.appendingPathComponent("DSC00014.ARW")).captureDate)
        #expect(read.firstCapture == earliest)
        #expect(read.covers.count == RollCoverStore.count)
        let reds = try read.covers.map { try Self.red(of: $0) }
        #expect(reds == reds.sorted() && Set(reds).count == reds.count)
        let (lowest, highest) = (try #require(reds.first), try #require(reds.last))
        #expect(lowest < 20 && highest > 235)
    }

    @Test func coversFollowTheOrderOfTheRollsFrames() async throws {
        let base = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: base) }
        let expected: [(name: String, captured: String)] = [
            ("DSC00010", "2026:11:11 10:00:00"), ("DSC00001", "2026:11:11 10:00:05"),
            ("DSC2", "2026:11:11 10:00:09"), ("DSC10", "2026:11:11 10:00:09"),
            ("DSC3", "undated"), ("DSC20", "undated"),
        ]
        for (index, frame) in expected.enumerated() {
            try Data(Self.previewARW(captured: frame.captured, shade: Double(index) / Double(expected.count - 1)))
                .write(to: base.appendingPathComponent(frame.name + ".ARW"))
        }
        try Data("not a raw".utf8).write(to: base.appendingPathComponent("DSC4.ARW"))

        let roll = await RollScanner.scan(base)
        #expect(roll.frames.map(\.name) == expected.map(\.name))
        #expect(roll.unreadable.map(\.lastPathComponent) == ["DSC4.ARW"])
        let read = try #require(RollCoverStore.read(base))
        #expect(read.frameCount == expected.count + 1)
        let reds = try read.covers.map { try Self.red(of: $0) }
        #expect(reds.count == expected.count)
        #expect(reds == reds.sorted() && Set(reds).count == reds.count)
    }

    private static func red(of image: CGImage) throws -> Int {
        var pixel = [UInt8](repeating: 0, count: 4)
        let context = try #require(CGContext(data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                             space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                             bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.draw(image, in: CGRect(x: -image.width / 2, y: -image.height / 2, width: image.width, height: image.height))
        return Int(pixel[0])
    }

    private static func previewARW(captured: String, shade: Double) -> [UInt8] {
        let width = 160, height = 120
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        context.setFillColor(red: shade, green: 0.5, blue: 1 - shade, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let jpegData = NSMutableData()
        let destination = CGImageDestinationCreateWithData(jpegData, "public.jpeg" as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, context.makeImage()!, nil)
        CGImageDestinationFinalize(destination)
        let jpeg = [UInt8](jpegData as Data)

        func u16(_ v: Int) -> [UInt8] { [UInt8(v & 0xFF), UInt8(v >> 8 & 0xFF)] }
        func u32(_ v: Int) -> [UInt8] { (0..<4).map { UInt8(v >> (8 * $0) & 0xFF) } }
        func entry(_ tag: Int, _ type: Int, _ count: Int, _ value: [UInt8]) -> [UInt8] {
            u16(tag) + u16(type) + u32(count) + value + [UInt8](repeating: 0, count: 4 - value.count)
        }
        let ifd0 = 8, exif = ifd0 + 2 + 3 * 12 + 4
        let date = Array(captured.utf8) + [0]
        let dateOffset = exif + 2 + 12 + 4
        let jpegOffset = dateOffset + date.count + date.count % 2
        return [0x49, 0x49] + u16(42) + u32(ifd0)
            + u16(3) + entry(0x0201, 4, 1, u32(jpegOffset)) + entry(0x0202, 4, 1, u32(jpeg.count)) + entry(0x8769, 4, 1, u32(exif)) + u32(0)
            + u16(1) + entry(0x9003, 2, date.count, u32(dateOffset)) + u32(0)
            + date + (date.count % 2 == 1 ? [0] : []) + jpeg
    }
}

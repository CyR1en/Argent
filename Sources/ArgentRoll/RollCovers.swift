import ArgentCore
import CoreGraphics
import Darwin
import Foundation
import ImageIO
import UniformTypeIdentifiers

public final class RollCoverStore: @unchecked Sendable {
    public struct Read: @unchecked Sendable {
        public var frameCount: Int
        public var firstCapture: Date?
        public var covers: [CGImage]
        public var shownFrameCount: Int

        public init(frameCount: Int, firstCapture: Date?, covers: [CGImage], shownFrameCount: Int? = nil) {
            self.frameCount = frameCount
            self.firstCapture = firstCapture
            self.covers = covers
            self.shownFrameCount = shownFrameCount ?? frameCount
        }
    }

    public struct PreviewSource: Hashable, Sendable {
        fileprivate let roll: UUID
        fileprivate let revision: UInt64
        fileprivate let url: URL
        fileprivate let stamp: SourceStamp
    }

    public struct Cover: Sendable {
        public let thumbnail: CGImage
        public let source: PreviewSource?

        public init(thumbnail: CGImage) {
            self.thumbnail = thumbnail
            source = nil
        }

        fileprivate init(thumbnail: CGImage, source: PreviewSource) {
            self.thumbnail = thumbnail
            self.source = source
        }
    }

    private final class CachedPreview {
        let source: PreviewSource
        let image: CGImage

        init(source: PreviewSource, image: CGImage) {
            self.source = source
            self.image = image
        }
    }

    public static let count = 10
    public static let pixelSize = 800
    public static let thumbnailPixelSize = 320
    public static let formatVersion = 2
    private static let jpegQuality: Double = 0.85
    private static let formatTagPrefix = "ArgentCover/"
    private static let formatTag = "\(formatTagPrefix)\(formatVersion)"
    private static let previewCacheCostLimit = 64 << 20

    public let folder: URL
    private let lock = NSLock()
    private enum State: Equatable {
        case reading(UUID)
        case pendingRemoval(UUID)
    }
    private var states: [UUID: State] = [:]
    private var revisions: [UUID: UInt64] = [:]
    private let previewCache = NSCache<NSURL, CachedPreview>()

    public init(folder: URL) {
        self.folder = folder
        previewCache.totalCostLimit = Self.previewCacheCostLimit
    }

    @discardableResult
    private func bumpRevisionLocked(for id: UUID) -> UInt64 {
        let next = (revisions[id] ?? 0) &+ 1
        revisions[id] = next
        return next
    }

    private func revisionLocked(for id: UUID) -> UInt64? {
        if case .pendingRemoval = states[id] { return nil }
        return revisions[id] ?? 0
    }

    public func isCurrent(_ source: PreviewSource) -> Bool {
        lock.withLock { revisionLocked(for: source.roll) == source.revision }
    }

    private static func decodeJPEG(at url: URL, maxPixelSize: Int) -> CGImage? {
        guard url.isFileURL,
              let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    private static func coverVersion(at url: URL) -> Int {
        guard url.isFileURL,
              let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any],
              let exif = properties[kCGImagePropertyExifDictionary as String] as? [String: Any],
              let comment = exif[kCGImagePropertyExifUserComment as String] as? String,
              comment.hasPrefix(Self.formatTagPrefix),
              let version = Int(comment.dropFirst(Self.formatTagPrefix.count))
        else { return 1 }
        return version
    }

    private static func makePrivateStagingDirectory(in parent: URL, id: UUID) throws -> URL {
        guard parent.isFileURL else { throw CocoaError(.fileWriteInvalidFileName) }
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let template = parent.appendingPathComponent(".staging-\(id.uuidString)-XXXXXX", isDirectory: true).path
        var bytes = Array(template.utf8CString)
        guard let created = bytes.withUnsafeMutableBufferPointer({ buffer -> String? in
            guard let base = buffer.baseAddress, mkdtemp(base) != nil else { return nil }
            return String(cString: base)
        }) else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        return URL(fileURLWithPath: created, isDirectory: true)
    }

    public static func thumbnail(_ image: CGImage, maxPixelSize: Int = RollCoverStore.thumbnailPixelSize) -> CGImage {
        let longest = max(image.width, image.height)
        guard longest > maxPixelSize, maxPixelSize > 0 else { return image }
        let scale = Double(maxPixelSize) / Double(longest)
        let width = max(1, Int((Double(image.width) * scale).rounded()))
        let height = max(1, Int((Double(image.height) * scale).rounded()))
        let space = CGColorSpace(name: CGColorSpace.sRGB) ?? image.colorSpace ?? CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { return image }
        let (byteCount, overflow) = context.bytesPerRow.multipliedReportingOverflow(by: context.height)
        guard !overflow, let pixels = context.data else { return image }
        memset(pixels, 0, byteCount)
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage() ?? image
    }

    public func beginRead(for id: UUID) -> UUID {
        lock.withLock {
            let generation = UUID()
            if case .pendingRemoval = states[id] { return generation }
            states[id] = .reading(generation)
            return generation
        }
    }

    public func isCurrent(_ generation: UUID, for id: UUID) -> Bool {
        lock.withLock { states[id] == .reading(generation) }
    }

    public func covers(for id: UUID) -> [Cover] {
        guard folder.isFileURL, let revision = lock.withLock({ revisionLocked(for: id) }) else { return [] }
        let directory = folder.appendingPathComponent(id.uuidString, isDirectory: true)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        var covers: [Cover] = []
        for name in names.filter({ $0.hasSuffix(".jpg") }).sorted() {
            guard !Task.isCancelled, lock.withLock({ revisionLocked(for: id) == revision }) else { return [] }
            let url = directory.appendingPathComponent(name)
            guard let stamp = SourceStamp.of(url),
                  let image = Self.decodeJPEG(at: url, maxPixelSize: Self.thumbnailPixelSize),
                  SourceStamp.of(url) == stamp else { continue }
            let source = PreviewSource(roll: id, revision: revision, url: url, stamp: stamp)
            covers.append(Cover(thumbnail: image, source: source))
        }
        return lock.withLock { revisionLocked(for: id) == revision ? covers : [] }
    }

    func cachedPreview(for source: PreviewSource) -> CGImage? {
        guard !Task.isCancelled, let cached = previewCache.object(forKey: source.url as NSURL),
              cached.source == source, SourceStamp.of(source.url) == source.stamp,
              isCurrent(source), !Task.isCancelled else { return nil }
        return cached.image
    }

    @concurrent public func preview(for source: PreviewSource) async -> CGImage? {
        if let cached = cachedPreview(for: source) { return cached }
        guard !Task.isCancelled, isCurrent(source), SourceStamp.of(source.url) == source.stamp,
              let image = Self.decodeJPEG(at: source.url, maxPixelSize: Self.pixelSize) else { return nil }
        return lock.withLock {
            guard revisionLocked(for: source.roll) == source.revision,
                  SourceStamp.of(source.url) == source.stamp, !Task.isCancelled else { return nil }
            let cached = CachedPreview(source: source, image: image)
            previewCache.setObject(cached, forKey: source.url as NSURL, cost: image.bytesPerRow * image.height)
            return image
        }
    }

    public func needsUpgrade(for id: UUID) -> Bool {
        guard folder.isFileURL else { return false }
        let directory = folder.appendingPathComponent(id.uuidString, isDirectory: true)
        let urls = lock.withLock { () -> [URL] in
            if case .pendingRemoval = states[id] { return [] }
            let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
            return names.filter { $0.hasSuffix(".jpg") }.sorted().map { directory.appendingPathComponent($0) }
        }
        guard !urls.isEmpty else { return false }
        return urls.contains { Self.coverVersion(at: $0) < Self.formatVersion }
    }

    @discardableResult
    public func keep(_ covers: [CGImage], for id: UUID, generation: UUID? = nil, replacing: Bool = true) -> [Cover]? {
        guard folder.isFileURL, !covers.isEmpty else { return nil }
        let directory = folder.appendingPathComponent(id.uuidString, isDirectory: true)
        func canWriteLocked() -> Bool {
            if Task.isCancelled { return false }
            if let generation, states[id] != .reading(generation) { return false }
            return replacing || !FileManager.default.fileExists(atPath: directory.path)
        }
        guard let revision = lock.withLock({ canWriteLocked() ? revisionLocked(for: id) : nil }),
              let staging = try? Self.makePrivateStagingDirectory(in: folder, id: id) else { return nil }
        var committed = false
        defer { if !committed { try? FileManager.default.removeItem(at: staging) } }

        var properties: [String: Any] = [kCGImageDestinationLossyCompressionQuality as String: Self.jpegQuality]
        // Undo can supply only browsing thumbnails. Leave them unversioned until a full scan replaces them.
        if replacing {
            properties[kCGImagePropertyExifDictionary as String] = [kCGImagePropertyExifUserComment as String: Self.formatTag]
        }
        var staged: [(thumbnail: CGImage, name: String, stamp: SourceStamp)] = []
        for (index, image) in covers.enumerated() {
            let name = String(format: "%02d.jpg", index)
            let url = staging.appendingPathComponent(name)
            guard !Task.isCancelled,
                  let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil)
            else { return nil }
            CGImageDestinationAddImage(destination, image, properties as CFDictionary)
            guard CGImageDestinationFinalize(destination), let stamp = SourceStamp.of(url) else { return nil }
            staged.append((Self.thumbnail(image), name, stamp))
        }

        return lock.withLock {
            guard revisionLocked(for: id) == revision, canWriteLocked() else { return nil }
            do {
                if replacing, FileManager.default.fileExists(atPath: directory.path) {
                    _ = try FileManager.default.replaceItemAt(directory, withItemAt: staging)
                } else {
                    try FileManager.default.moveItem(at: staging, to: directory)
                }
            } catch {
                return nil
            }
            committed = true
            let committedRevision = bumpRevisionLocked(for: id)
            return staged.map { item in
                let source = PreviewSource(roll: id, revision: committedRevision,
                                           url: directory.appendingPathComponent(item.name), stamp: item.stamp)
                return Cover(thumbnail: item.thumbnail, source: source)
            }
        }
    }

    public func remove(_ id: UUID) {
        lock.withLock {
            states[id] = nil
            bumpRevisionLocked(for: id)
            _ = deleteDirectory(for: id)
        }
    }

    private func deleteDirectory(for id: UUID) -> Bool {
        do {
            try FileManager.default.removeItem(at: folder.appendingPathComponent(id.uuidString, isDirectory: true))
            return true
        } catch CocoaError.fileNoSuchFile {
            return true
        } catch {
            return false
        }
    }

    @concurrent func removeExpired(_ ids: Set<UUID>) async -> Set<UUID> {
        ids.filter { id in
            lock.withLock {
                guard states[id] == nil, deleteDirectory(for: id) else { return false }
                bumpRevisionLocked(for: id)
                return true
            }
        }
    }

    public final class RemovedCovers: Sendable {
        private let store: RollCoverStore
        private let id: UUID
        fileprivate let token = UUID()

        fileprivate init(store: RollCoverStore, id: UUID) {
            self.store = store
            self.id = id
        }

        public func restore() {
            store.lock.withLock {
                guard store.states[id] == .pendingRemoval(token) else { return }
                store.states[id] = nil
                store.bumpRevisionLocked(for: id)
            }
        }

        deinit {
            store.lock.withLock {
                guard store.states[id] == .pendingRemoval(token) else { return }
                store.states[id] = nil
                store.bumpRevisionLocked(for: id)
                _ = store.deleteDirectory(for: id)
            }
        }
    }

    public func setAsideForUndo(_ id: UUID) -> RemovedCovers {
        let removed = RemovedCovers(store: self, id: id)
        lock.withLock {
            states[id] = .pendingRemoval(removed.token)
            bumpRevisionLocked(for: id)
        }
        return removed
    }

    public static func read(_ rollFolder: URL, count: Int = RollCoverStore.count) -> Read? {
        let files = RollScanner.rawFiles(in: rollFolder)
        guard !files.isEmpty else { return nil }
        let headers = files.map { ($0, try? ARWFrameInfo.read(from: $0)) }
        let documents = RollScanner.mergeDocuments(in: rollFolder)
        guard documents.isEmpty else { return read(headers, documents: documents, count: count) }
        let ordered = headers.sorted {
            RollScanner.capturedBefore($0.0, at: $0.1?.captureDate, $1.0, at: $1.1?.captureDate)
        }
        let firstCapture = headers.compactMap { $0.1?.captureDate }.min()
        var covers: [CGImage] = []
        for index in spread(ordered.count, count) {
            let (file, header) = ordered[index]
            guard let info = header else { continue }
            if let preview = info.preview,
               let image = try? EmbeddedJPEG.image(at: preview, in: file, maxPixelSize: pixelSize, orientation: info.orientation) {
                covers.append(image)
            }
        }
        return Read(frameCount: files.count, firstCapture: firstCapture, covers: covers)
    }

    private static func read(_ headers: [(URL, ARWFrameInfo?)], documents: [URL], count: Int) -> Read {
        let readable = headers.compactMap { url, info in info.map { (url, $0) } }
        let frames = RollScanner.mergeFrames(readable, documents: documents, digests: .shared).frames
            .sorted { RollScanner.capturedBefore($0.baseURL, at: $0.info.captureDate, $1.baseURL, at: $1.info.captureDate) }
        let covers = spread(frames.count, count).compactMap { index -> CGImage? in
            let frame = frames[index]
            return frame.info.preview.flatMap {
                try? EmbeddedJPEG.image(at: $0, in: frame.baseURL, maxPixelSize: pixelSize, orientation: frame.info.orientation)
            }
        }
        return Read(frameCount: headers.count, firstCapture: readable.compactMap { $0.1.captureDate }.min(), covers: covers,
                    shownFrameCount: frames.count + (headers.count - readable.count))
    }

    public static func spread(_ total: Int, _ count: Int) -> [Int] {
        guard total > count else { return Array(0..<total) }
        guard count > 1 else { return count == 1 ? [0] : [] }
        return (0..<count).map { Int((Double($0) * Double(total - 1) / Double(count - 1)).rounded()) }
    }
}

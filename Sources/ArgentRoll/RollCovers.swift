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
    private let previewCache: NSCache<NSString, CGImage>

    public init(folder: URL) {
        self.folder = folder
        let cache = NSCache<NSString, CGImage>()
        cache.totalCostLimit = Self.previewCacheCostLimit
        self.previewCache = cache
    }

    private func bumpRevisionLocked(for id: UUID) {
        revisions[id, default: 0] &+= 1
    }

    public func revision(for id: UUID) -> UInt64 {
        lock.withLock { revisions[id] ?? 0 }
    }

    private func cacheKey(for id: UUID, revision: UInt64, index: Int, maxPixelSize: Int) -> NSString {
        "\(id.uuidString)|\(revision)|\(index)|\(maxPixelSize)" as NSString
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

    public func covers(for id: UUID, maxPixelSize: Int = RollCoverStore.thumbnailPixelSize) -> [CGImage] {
        guard folder.isFileURL else { return [] }
        let directory = folder.appendingPathComponent(id.uuidString, isDirectory: true)
        let names = lock.withLock { () -> [String] in
            if case .pendingRemoval = states[id] { return [] }
            return (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        }
        return names.filter { $0.hasSuffix(".jpg") }.sorted().compactMap { name in
            Self.decodeJPEG(at: directory.appendingPathComponent(name), maxPixelSize: maxPixelSize)
        }
    }

    public func cachedPreview(for id: UUID, at index: Int, maxPixelSize: Int = RollCoverStore.pixelSize) -> CGImage? {
        guard index >= 0 else { return nil }
        let key = lock.withLock { () -> NSString? in
            if case .pendingRemoval = states[id] { return nil }
            return cacheKey(for: id, revision: revisions[id] ?? 0, index: index, maxPixelSize: maxPixelSize)
        }
        guard let key else { return nil }
        return previewCache.object(forKey: key)
    }

    public func preview(for id: UUID, at index: Int, maxPixelSize: Int = RollCoverStore.pixelSize) -> CGImage? {
        guard folder.isFileURL, index >= 0 else { return nil }
        let directory = folder.appendingPathComponent(id.uuidString, isDirectory: true)
        let target = lock.withLock { () -> (revision: UInt64, url: URL)? in
            if case .pendingRemoval = states[id] { return nil }
            let names = ((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? [])
                .filter { $0.hasSuffix(".jpg") }
                .sorted()
            guard names.indices.contains(index) else { return nil }
            return (revisions[id] ?? 0, directory.appendingPathComponent(names[index]))
        }
        guard let target else { return nil }
        let key = cacheKey(for: id, revision: target.revision, index: index, maxPixelSize: maxPixelSize)
        if let cached = previewCache.object(forKey: key) { return cached }
        guard let image = Self.decodeJPEG(at: target.url, maxPixelSize: maxPixelSize) else { return nil }
        let shouldCache = lock.withLock { () -> Bool in
            if case .pendingRemoval = states[id] { return false }
            return (revisions[id] ?? 0) == target.revision
        }
        if shouldCache {
            previewCache.setObject(image, forKey: key, cost: image.bytesPerRow * image.height)
        }
        return image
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

    public func keep(_ covers: [CGImage], for id: UUID, generation: UUID? = nil, replacing: Bool = true) {
        guard folder.isFileURL else { return }
        let directory = folder.appendingPathComponent(id.uuidString, isDirectory: true)
        let shouldWrite = lock.withLock { () -> Bool in
            if case .pendingRemoval = states[id] { return false }
            if let generation, states[id] != .reading(generation) { return false }
            if !replacing, FileManager.default.fileExists(atPath: directory.path) { return false }
            return true
        }
        guard shouldWrite else { return }

        // Encode JPEGs (with embedded format version metadata) into a private mkdtemp staging folder outside the lock.
        let staging: URL
        do {
            staging = try Self.makePrivateStagingDirectory(in: folder, id: id)
        } catch {
            return
        }
        var staged = false
        defer { if !staged { try? FileManager.default.removeItem(at: staging) } }

        let imageProperties: [String: Any] = [
            kCGImageDestinationLossyCompressionQuality as String: Self.jpegQuality,
            kCGImagePropertyExifDictionary as String: [kCGImagePropertyExifUserComment as String: Self.formatTag],
        ]
        for (index, image) in covers.enumerated() {
            let url = staging.appendingPathComponent(String(format: "%02d.jpg", index))
            guard let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else {
                return
            }
            CGImageDestinationAddImage(destination, image, imageProperties as CFDictionary)
            guard CGImageDestinationFinalize(destination) else { return }
        }

        lock.withLock {
            if case .pendingRemoval = states[id] { return }
            if let generation, states[id] != .reading(generation) { return }
            if !replacing, FileManager.default.fileExists(atPath: directory.path) { return }
            do {
                if FileManager.default.fileExists(atPath: directory.path) {
                    _ = try FileManager.default.replaceItemAt(directory, withItemAt: staging)
                } else {
                    try FileManager.default.moveItem(at: staging, to: directory)
                }
                staged = true
                bumpRevisionLocked(for: id)
            } catch {
                // Leave any prior directory intact on swap failure.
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
            lock.withLock { states[id] == nil && deleteDirectory(for: id) }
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

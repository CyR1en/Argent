import ArgentCore
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// The Rolls page's pictures of a roll: up to `count` of its frames, spread from its first to its last, from their
/// embedded previews, kept as small JPEGs in a folder of the roll's id so the page shows them without reaching the
/// roll's folder, even with its drive away.
public final class RollCoverStore: @unchecked Sendable {
    /// What reading a roll's folder found: its raws, the frames they make, the first frame's capture time, and the covers.
    public struct Read: @unchecked Sendable {
        public var frameCount: Int
        public var firstCapture: Date?
        public var covers: [CGImage]
        /// The frames the raws make, a merged frame one (`RollScanner.mergeFrames`), and each raw whose header cannot be
        /// read one, as `frameCount` counts it.
        public var shownFrameCount: Int

        public init(frameCount: Int, firstCapture: Date?, covers: [CGImage], shownFrameCount: Int? = nil) {
            self.frameCount = frameCount
            self.firstCapture = firstCapture
            self.covers = covers
            self.shownFrameCount = shownFrameCount ?? frameCount
        }
    }

    /// Frames on a roll's strip: more than the widest window shows.
    public static let count = 10
    /// A cover's longer side, in pixels: twice the strip's frame, for a Retina display.
    public static let pixelSize = 320

    public let folder: URL
    private let lock = NSLock()
    private enum State: Equatable {
        case reading(UUID)
        case pendingRemoval(UUID)
    }
    private var states: [UUID: State] = [:]

    /// `folder` holds a folder of covers for each roll; tests give a temporary one.
    public init(folder: URL) {
        self.folder = folder
    }

    /// Starts a read, superseding any earlier read for this roll.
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

    /// The covers kept for the roll `id`, in roll order; none when none are kept.
    public func covers(for id: UUID) -> [CGImage] {
        let directory = folder.appendingPathComponent(id.uuidString, isDirectory: true)
        let names = lock.withLock { () -> [String] in
            if case .pendingRemoval = states[id] { return [] }
            return (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        }
        return names.filter { $0.hasSuffix(".jpg") }.sorted().compactMap { name in
            let url = directory.appendingPathComponent(name)
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
            return CGImageSourceCreateImageAtIndex(source, 0, nil)
        }
    }

    /// Keeps `covers` as the roll `id`'s, in place of any kept before.
    public func keep(_ covers: [CGImage], for id: UUID, generation: UUID? = nil, replacing: Bool = true) {
        let directory = folder.appendingPathComponent(id.uuidString, isDirectory: true)
        lock.withLock {
            if case .pendingRemoval = states[id] { return }
            if let generation, states[id] != .reading(generation) { return }
            if replacing {
                try? FileManager.default.removeItem(at: directory)
            } else if FileManager.default.fileExists(atPath: directory.path) {
                return
            }
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            for (index, image) in covers.enumerated() {
                let url = directory.appendingPathComponent(String(format: "%02d.jpg", index))
                guard let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil)
                else { continue }
                CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
                CGImageDestinationFinalize(destination)
            }
        }
    }

    /// Lets go of the roll `id`'s covers, as when it leaves the library.
    public func remove(_ id: UUID) {
        lock.withLock {
            states[id] = nil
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
            }
        }

        deinit {
            store.lock.withLock {
                guard store.states[id] == .pendingRemoval(token) else { return }
                store.states[id] = nil
                _ = store.deleteDirectory(for: id)
            }
        }
    }

    public func setAsideForUndo(_ id: UUID) -> RemovedCovers {
        let removed = RemovedCovers(store: self, id: id)
        lock.withLock { states[id] = .pendingRemoval(removed.token) }
        return removed
    }

    /// Reads the roll in `rollFolder`, whose access the caller holds: how many raws it has, when its first frame was
    /// taken, and `count` covers spread across it. Reads every raw's header, a few small reads each, so the covers
    /// follow capture order, as the roll's frames do, and the first capture is the earliest of them all; it reads the
    /// small embedded previews of the frames it shows only, never a raw whole. `nil` when the folder holds no raws.
    ///
    /// A roll with merge documents has its covers spread across its frames as it shows them, a merged frame's from its base,
    /// and counts those frames too; its members are found as a roll opening finds them, without reading a raw whole.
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

    /// `count` indices from 0 to `total - 1`, spread evenly and in order, the first and the last among them; all of
    /// them when there are no more than `count`.
    public static func spread(_ total: Int, _ count: Int) -> [Int] {
        guard total > count else { return Array(0..<total) }
        guard count > 1 else { return count == 1 ? [0] : [] }
        return (0..<count).map { Int((Double($0) * Double(total - 1) / Double(count - 1)).rounded()) }
    }
}

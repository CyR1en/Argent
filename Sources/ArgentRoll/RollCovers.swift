import ArgentCore
import CoreGraphics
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
    public static let pixelSize = 320

    public let folder: URL
    private let lock = NSLock()
    private enum State: Equatable {
        case reading(UUID)
        case pendingRemoval(UUID)
    }
    private var states: [UUID: State] = [:]

    public init(folder: URL) {
        self.folder = folder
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

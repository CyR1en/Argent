import ArgentCore
import CoreGraphics
import Foundation

/// Small raw headers shared by the embedded previews, film measurements and the open roll.
/// A header is read once per file version, and never paired with another version's decode.
public final class FrameHeaders: @unchecked Sendable {
    public static let shared = FrameHeaders()

    public struct Snapshot: Sendable {
        public let frame: Frame
        public let source: SourceStamp
        /// A document's own stamp does not change when one of its members is replaced or removed.
        package let members: [(url: URL, source: SourceStamp)]

        init(frame: Frame, source: SourceStamp, members: [(url: URL, source: SourceStamp)] = []) {
            self.frame = frame
            self.source = source
            self.members = members
        }

        var membersAreCurrent: Bool {
            members.allSatisfy { SourceStamp.of($0.url) == $0.source }
        }

        /// The same files can occupy a different position in the roll after renumbering.
        func hasSameSource(as other: Snapshot) -> Bool {
            frame.url == other.frame.url && source == other.source && frame.baseURL == other.frame.baseURL
                && members.elementsEqual(other.members) { $0.url == $1.url && $0.source == $1.source }
        }

        /// The replacement document can name different files than the frame the watcher checked.
        package func recordSources(in seen: inout [URL: SourceStamp]) {
            seen[frame.url] = source
            for member in members { seen[member.url] = member.source }
        }

        /// A delayed picture still represents the raw, or the document and every raw it used.
        package var isCurrent: Bool {
            SourceStamp.of(frame.url) == source && membersAreCurrent
        }
    }

    private final class Entry {
        let info: ARWFrameInfo
        init(_ info: ARWFrameInfo) { self.info = info }
    }
    private final class Document {
        let document: MergeDocument
        init(_ document: MergeDocument) { self.document = document }
    }
    private let cache = NSCache<NSString, Entry>()
    private let documents = NSCache<NSString, Document>()

    #if DEBUG
    // Evict one header without touching a rendered image or the headers of other tests.
    func evictHeader(_ url: URL, source: SourceStamp) {
        cache.removeObject(forKey: "\(url.path)|\(source.key)" as NSString)
    }

    func hasHeader(_ url: URL, source: SourceStamp) -> Bool {
        cache.object(forKey: "\(url.path)|\(source.key)" as NSString) != nil
    }
    #endif

    public init() {
        cache.countLimit = 4096
        // A merged frame takes at least two of the raws the header cache above holds, so no more than half its count of
        // documents can have their members' headers kept with them; a document is a few kilobytes.
        documents.countLimit = 2048
    }

    /// The header of the raw there now, optionally only if it is still `expected`. For a merged frame, its document as it
    /// is now and each member's header, the base's as the frame's, at the document's version, while every member is still
    /// the raw the document names (`MergeDocument.Member.isUnchanged`); `nil` once one has gone or changed, as for a raw
    /// that can no longer be read.
    public func current(_ frame: Frame, matching expected: SourceStamp? = nil) -> Snapshot? {
        if let merge = frame.merge { return current(merged: frame, merge, matching: expected) }
        guard let source = SourceStamp.of(frame.url), expected == nil || expected == source else { return nil }
        let key = "\(frame.url.path)|\(source.key)" as NSString
        let info: ARWFrameInfo
        if let kept = cache.object(forKey: key) {
            info = kept.info
        } else {
            guard let read = try? ARWFrameInfo.read(from: frame.url), SourceStamp.of(frame.url) == source else { return nil }
            info = read
            cache.setObject(Entry(info), forKey: key)
        }
        guard SourceStamp.of(frame.url) == source else { return nil }
        return Snapshot(frame: frame.reading(info), source: source)
    }

    private func current(merged frame: Frame, _ merge: Frame.Merge, matching expected: SourceStamp?) -> Snapshot? {
        guard let source = SourceStamp.of(frame.url), expected == nil || expected == source else { return nil }
        let key = "\(frame.url.path)|\(source.key)" as NSString
        let document: MergeDocument
        if let kept = documents.object(forKey: key) {
            document = kept.document
        } else {
            // Read at each version of the file, so a document written again (Edit Merge) is the one given.
            guard let read = try? MergeDocument.read(frame.url), SourceStamp.of(frame.url) == source else { return nil }
            document = read
            documents.setObject(Document(read), forKey: key)
        }
        // A member keeps the URL the roll found it at, whatever the case of the document's name for it.
        let found = Dictionary(merge.members.map { ($0.url.lastPathComponent.lowercased(), $0.url) }, uniquingKeysWith: { a, _ in a })
        var members: [Frame.Merge.Member] = []
        var versions: [(url: URL, source: SourceStamp)] = []
        for (member, place) in zip(document.members, document.memberURLs(beside: frame.url)) {
            let url = found[member.fileName.lowercased()] ?? place
            guard let snapshot = current(Frame(id: 0, url: url, info: ARWFrameInfo()), matching: nil),
                  member.isUnchanged(url, info: snapshot.frame.info, stamp: snapshot.source) else { return nil }
            members.append(Frame.Merge.Member(url: url, info: snapshot.frame.info))
            versions.append((url, snapshot.source))
        }
        guard SourceStamp.of(frame.url) == source else { return nil }
        let now = Frame.Merge(document: document, members: members)
        return Snapshot(frame: Frame(id: frame.id, url: frame.url, info: now.base.info, merge: now), source: source, members: versions)
    }
}

/// Contact-sheet thumbnails from each frame's embedded preview, decoded on a bounded queue and
/// kept in a cache with a memory limit, and the frame view's first picture from the full-size
/// embedded JPEG.
///
/// The preview is 1616 by 1080 on the a7 IV and decodes at thumbnail size in about 5 ms on one
/// core, under 1 ms per frame across all of them (measured on the M4), so a whole roll's sheet
/// costs well under a second and nothing waits on the raw decoder. The full-size JPEG takes
/// 55 to 67 ms at 1920 to 3072 pixels (measured), so the frame view loads the frames beside
/// the one it shows ahead of time.
public final class ThumbnailLoader: @unchecked Sendable {
    private final class Entry {
        let image: CGImage
        let snapshot: FrameHeaders.Snapshot
        init(_ image: CGImage, snapshot: FrameHeaders.Snapshot) {
            self.image = image
            self.snapshot = snapshot
        }
    }

    private let cache = NSCache<NSString, Entry>()
    private let large = NSCache<NSString, Entry>()
    let queue = OperationQueue()
    private let lock = NSLock()
    private var thumbnailGeneration = 0
    private var fullSizeGeneration = 0

    /// `costLimit` is in bytes of decoded pixels; 256 MB holds about 370 thumbnails at 512 px.
    /// `largeCostLimit` holds the frame view's pictures, 17 MB each at 2560 by 1707.
    public init(costLimit: Int = 256 << 20, largeCostLimit: Int = 96 << 20) {
        cache.totalCostLimit = costLimit
        large.totalCostLimit = largeCostLimit
        queue.maxConcurrentOperationCount = ProcessInfo.processInfo.activeProcessorCount
        queue.qualityOfService = .userInitiated
        queue.name = "Argent thumbnails"
    }

    private func key(_ frame: Frame, source: SourceStamp, _ maxPixelSize: Int) -> String {
        "\(frame.url.path)|\(source.key)|\(maxPixelSize)"
    }

    /// The thumbnail if it is already decoded at this size.
    public func cached(_ frame: Frame, maxPixelSize: Int) -> CGImage? {
        guard let source = SourceStamp.of(frame.url),
              let entry = cache.object(forKey: key(frame, source: source, maxPixelSize) as NSString),
              entry.snapshot.membersAreCurrent else { return nil }
        return entry.image
    }

    /// The frame's preview, upright, with its longer side at most `maxPixelSize`; `nil` when
    /// the file has no readable preview.
    public func thumbnail(for frame: Frame, maxPixelSize: Int) async -> CGImage? {
        if let image = cached(frame, maxPixelSize: maxPixelSize) { return image }
        let generation = lock.withLock { thumbnailGeneration }
        // Cancelled with the cell's task, so a fast scroll does not queue every cell it passes.
        return await QueuedWork.run(on: queue) { [self] in
            guard let snapshot = FrameHeaders.shared.current(frame),
                  let range = snapshot.frame.info.preview ?? snapshot.frame.info.fullSizePreview,
                  let image = try? EmbeddedJPEG.image(at: range, in: snapshot.frame.baseURL, maxPixelSize: maxPixelSize,
                                                      orientation: snapshot.frame.info.orientation),
                  snapshot.isCurrent
            else { return nil }
            lock.withLock {
                guard thumbnailGeneration == generation else { return }
                cache.setObject(Entry(image, snapshot: snapshot), forKey: key(frame, source: snapshot.source, maxPixelSize) as NSString,
                                cost: image.bytesPerRow * image.height)
            }
            return image
        }
    }

    /// The full-size embedded JPEG if it is already decoded at this size.
    public func cachedFullSize(_ frame: Frame, maxPixelSize: Int) -> CGImage? {
        guard let source = SourceStamp.of(frame.url),
              let entry = large.object(forKey: key(frame, source: source, maxPixelSize) as NSString),
              entry.snapshot.membersAreCurrent else { return nil }
        return entry.image
    }

    /// The frame's largest embedded JPEG, the full crop size on the a7 IV, upright, with its
    /// longer side at most `maxPixelSize`; `nil` when the file has none or the task was
    /// cancelled before the decode started.
    public func fullSize(for frame: Frame, maxPixelSize: Int,
                         priority: Operation.QueuePriority = .veryHigh) async -> CGImage? {
        if let image = cachedFullSize(frame, maxPixelSize: maxPixelSize) { return image }
        let generation = lock.withLock { fullSizeGeneration }
        return await QueuedWork.run(on: queue, priority: priority) { [self] in
            if let image = cachedFullSize(frame, maxPixelSize: maxPixelSize) { return image }
            guard let snapshot = FrameHeaders.shared.current(frame),
                  let range = snapshot.frame.info.fullSizePreview ?? snapshot.frame.info.preview,
                  let image = try? EmbeddedJPEG.image(at: range, in: snapshot.frame.baseURL, maxPixelSize: maxPixelSize,
                                                      orientation: snapshot.frame.info.orientation),
                  snapshot.isCurrent
            else { return nil }
            lock.withLock {
                guard fullSizeGeneration == generation else { return }
                large.setObject(Entry(image, snapshot: snapshot), forKey: key(frame, source: snapshot.source, maxPixelSize) as NSString,
                                cost: image.bytesPerRow * image.height)
            }
            return image
        }
    }

    /// Frees the frame view's full-size pictures, for a develop.
    public func removeFullSize() {
        lock.withLock {
            fullSizeGeneration += 1
            large.removeAllObjects()
        }
    }

    /// Empties the caches. Queued decodes still finish, so every caller gets an answer.
    public func removeAll() {
        lock.withLock {
            thumbnailGeneration += 1
            fullSizeGeneration += 1
            cache.removeAllObjects()
            large.removeAllObjects()
        }
    }
}

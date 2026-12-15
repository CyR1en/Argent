import ArgentCore
import ArgentRoll
import Foundation

/// Native dimensions belong to a particular version of a frame, just like its rendered pictures.
struct FrameNativeSize {
    let request: FrameSourceRequest
    /// The picture's pixels the way it stands, upright or on its side, as one read of the file gave both (`measure`).
    let size: ARWLayout.Size?

    func pixels(for request: FrameSourceRequest) -> Int? {
        guard self.request == request else { return nil }
        // Zoom has always used a full-frame a7 IV as its fallback. Never present that estimate
        // as a measured pixel count to a person sizing a crop.
        return size.map { max($0.width, $0.height) } ?? 7008
    }

    func orientedSize(for request: FrameSourceRequest) -> ARWLayout.Size? {
        guard self.request == request, let size, size.width > 0, size.height > 0 else { return nil }
        return size
    }

    /// The raw's pixels the way its picture stands: its size after the decoder's trim and the turn its header records,
    /// both of the file as it was through the read, so a raw replaced meanwhile gives nothing and a frame's own `info`,
    /// which may still be the raw's before it, is not asked.
    static func measure(_ url: URL) -> ARWLayout.Size? {
        let raw = MergeDocument.baseURL(of: url)
        guard let stamp = SourceStamp.of(raw), let size = FrameZoom.fullSize(of: url),
              let info = try? ARWFrameInfo.read(from: raw), SourceStamp.of(raw) == stamp else { return nil }
        return oriented(size, portrait: info.isPortrait)
    }

    static func oriented(_ size: ARWLayout.Size, portrait: Bool) -> ARWLayout.Size? {
        guard size.width > 0, size.height > 0 else { return nil }
        let long = max(size.width, size.height), short = min(size.width, size.height)
        return portrait ? .init(width: short, height: long) : .init(width: long, height: short)
    }

    /// A header read may outlive the view task that requested it. Neither cancellation nor a
    /// replacement of the file may publish the old dimensions into the current frame view.
    static func load(_ request: FrameSourceRequest,
                     read: @Sendable (URL) async -> ARWLayout.Size? = { url in
                         await Task.detached(priority: .userInitiated) { measure(url) }.value
                     }) async -> FrameNativeSize? {
        guard !Task.isCancelled, request.isCurrent else { return nil }
        let size = await read(request.frame)
        guard !Task.isCancelled, request.isCurrent else { return nil }
        return FrameNativeSize(request: request, size: size)
    }
}

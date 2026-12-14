import ArgentCore
import Foundation

/// Native dimensions belong to a particular version of a frame, just like its rendered pictures.
struct FrameNativeSize {
    let request: FrameSourceRequest
    let size: ARWLayout.Size?

    func pixels(for request: FrameSourceRequest) -> Int? {
        guard self.request == request else { return nil }
        // Zoom has always used a full-frame a7 IV as its fallback. Never present that estimate
        // as a measured pixel count to a person sizing a crop.
        return size.map { max($0.width, $0.height) } ?? 7008
    }

    func orientedSize(for request: FrameSourceRequest, portrait: Bool) -> ARWLayout.Size? {
        guard self.request == request, let size else { return nil }
        return Self.oriented(size, portrait: portrait)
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
                         await Task.detached(priority: .userInitiated) { FrameZoom.fullSize(of: url) }.value
                     }) async -> FrameNativeSize? {
        guard !Task.isCancelled, request.isCurrent else { return nil }
        let size = await read(request.frame)
        guard !Task.isCancelled, request.isCurrent else { return nil }
        return FrameNativeSize(request: request, size: size)
    }
}

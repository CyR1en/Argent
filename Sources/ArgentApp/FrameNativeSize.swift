import ArgentCore
import ArgentRoll
import Foundation

struct FrameNativeSize {
    let request: FrameSourceRequest
    let size: ARWLayout.Size?

    func pixels(for request: FrameSourceRequest) -> Int? {
        guard self.request == request else { return nil }
        return size.map { max($0.width, $0.height) } ?? 7008
    }

    func orientedSize(for request: FrameSourceRequest) -> ARWLayout.Size? {
        guard self.request == request, let size, size.width > 0, size.height > 0 else { return nil }
        return size
    }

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

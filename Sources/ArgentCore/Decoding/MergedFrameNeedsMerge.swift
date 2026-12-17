import Foundation

public struct MergedFrameNeedsMerge: Error, LocalizedError, Equatable, Sendable {
    public static let fileExtension = "argentmerge"

    public let document: URL

    public init(document: URL) {
        self.document = document
    }

    public var errorDescription: String? {
        "\(document.deletingPathExtension().lastPathComponent) is a merged frame, made from its RAW files by a merge"
    }

    public static func refuse(_ url: URL) throws {
        if url.pathExtension.lowercased() == fileExtension { throw MergedFrameNeedsMerge(document: url) }
    }
}

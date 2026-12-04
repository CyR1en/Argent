import Foundation

/// Asked for a merged frame's pixels as if its file were a raw (docs/bracket-merge-plan.md, section 5.3). A merged frame's
/// file is its merge document, `DSC04101-merged.argentmerge`, which holds no pixels: they are made from its members' raws by
/// the merge, which a raw decoder does not do. Every decoder refuses such a file by its name before reading a byte of it, so
/// a request that reaches one fails cleanly instead of reading JSON as a raw.
public struct MergedFrameNeedsMerge: Error, LocalizedError, Equatable, Sendable {
    /// A merge document's extension (`MergeDocument.fileExtension`, which is this).
    public static let fileExtension = "argentmerge"

    public let document: URL

    public init(document: URL) {
        self.document = document
    }

    public var errorDescription: String? {
        "\(document.deletingPathExtension().lastPathComponent) is a merged frame, made from its RAW files by a merge"
    }

    /// Throws when `url` is a merge document, by its extension in any case.
    public static func refuse(_ url: URL) throws {
        if url.pathExtension.lowercased() == fileExtension { throw MergedFrameNeedsMerge(document: url) }
    }
}

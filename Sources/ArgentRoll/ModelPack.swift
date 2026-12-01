import Foundation

/// A pack of models the app downloads once, after a screen with their terms: the mask models (`MaskModelPack`) and Remove's model
/// (`RemoveModelPack`). What that screen, and the download behind it, need of a pack and no more; what a pack holds, how it is
/// cut for its release and how it is checked are each pack's own.
public protocol ModelPack: Sendable, Equatable {
    /// The pack this build of Argent installs.
    static var current: Self { get }
    /// Where a downloaded pack goes: `Models` in the app's Application Support.
    static var installedFolder: URL { get }
    /// What is downloaded, in bytes, and what it takes on disk once unpacked, for the free-space check and the screen.
    var bytes: Int64 { get }
    var installedBytes: Int64 { get }
    /// Downloads, checks and unpacks the pack, then puts it into `folder`. Nothing in `folder` changes unless every check passes.
    /// Cancelling the calling task stops it.
    func install(into folder: URL, step: @escaping @Sendable (MaskModelPack.Step) -> Void) async throws
}

extension MaskModelPack: ModelPack {
    public func install(into folder: URL, step: @escaping @Sendable (Step) -> Void) async throws {
        try await install(into: folder, step: step, coordinatePlacement: { try $0() })
    }
}

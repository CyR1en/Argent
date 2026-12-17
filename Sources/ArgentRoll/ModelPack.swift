import Foundation

public protocol ModelPack: Sendable, Equatable {
    static var current: Self { get }
    static var installedFolder: URL { get }
    var bytes: Int64 { get }
    var installedBytes: Int64 { get }
    func install(into folder: URL, step: @escaping @Sendable (MaskModelPack.Step) -> Void) async throws
}

extension MaskModelPack: ModelPack {
    public func install(into folder: URL, step: @escaping @Sendable (Step) -> Void) async throws {
        try await install(into: folder, step: step, coordinatePlacement: { try $0() })
    }
}

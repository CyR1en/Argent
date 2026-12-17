import CryptoKit
import Foundation

public struct PatchID: Sendable, Hashable, Codable, CustomStringConvertible {
    public let hex: String
    public init?(hex: String) {
        guard hex.count == 64, hex.allSatisfy({ $0.isASCII && ($0.isNumber || ("a"..."f").contains($0)) }) else { return nil }
        self.hex = hex
    }
    public var description: String { hex }
    public init(from decoder: Decoder) throws {
        let text = try decoder.singleValueContainer().decode(String.self)
        guard let id = PatchID(hex: text) else { throw RemovalError.invalid("a patch id is 64 lowercase hex digits") }
        self = id
    }
    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(hex)
    }
}

public struct PatchRef: Sendable, Equatable, Hashable, Codable {
    public static let sideRange = 16...4096
    public let id: PatchID
    public let width: Int
    public let height: Int
    public init(id: PatchID, width: Int, height: Int) throws {
        guard Self.sideRange.contains(width), Self.sideRange.contains(height) else {
            throw RemovalError.invalid("a patch's sides are \(Self.sideRange.lowerBound) to \(Self.sideRange.upperBound) pixels")
        }
        self.id = id; self.width = width; self.height = height
    }
    private enum CodingKeys: String, CodingKey { case id, width, height }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(id: c.decode(PatchID.self, forKey: .id), width: c.decode(Int.self, forKey: .width), height: c.decode(Int.self, forKey: .height))
    }
}

public struct Removal: Sendable, Equatable, Hashable, Codable, Identifiable {
    public static let limit = 64

    public let id: UUID
    public let patch: PatchRef
    public private(set) var isOn: Bool
    public private(set) var includesEffects: Bool

    public init(id: UUID = UUID(), patch: PatchRef, isOn: Bool = true, includesEffects: Bool = true) {
        self.id = id; self.patch = patch; self.isOn = isOn; self.includesEffects = includesEffects
    }

    public func setting(isOn: Bool) -> Removal {
        var result = self
        result.isOn = isOn
        return result
    }

    public func setting(includesEffects: Bool) -> Removal {
        var result = self
        result.includesEffects = includesEffects
        return result
    }

    public func replacingPatch(_ patch: PatchRef) -> Removal {
        Removal(id: id, patch: patch, isOn: isOn, includesEffects: includesEffects)
    }

    private enum CodingKeys: String, CodingKey { case id, patch, off, objectOnly }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(id: try c.decode(UUID.self, forKey: .id), patch: try c.decode(PatchRef.self, forKey: .patch),
                  isOn: !(try c.decodeIfPresent(Bool.self, forKey: .off) ?? false),
                  includesEffects: !(try c.decodeIfPresent(Bool.self, forKey: .objectOnly) ?? false))
    }
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(patch, forKey: .patch)
        if !isOn { try c.encode(true, forKey: .off) }
        if !includesEffects { try c.encode(true, forKey: .objectOnly) }
    }
}

extension Array where Element == Removal {
    public func validated() throws -> [Removal] {
        guard count <= Removal.limit else { throw RemovalError.invalid("a frame holds at most \(Removal.limit) removals") }
        guard Set(map(\.id)).count == count else { throw RemovalError.invalid("two removals share an id") }
        return self
    }

    public var patches: [PatchRef] {
        var seen = Set<PatchID>()
        return map(\.patch).filter { seen.insert($0.id).inserted }
    }

    public var renderDigest: String? {
        let shown = filter(\.isOn)
        guard !shown.isEmpty else { return nil }
        let text = shown.map { $0.patch.id.hex + ($0.includesEffects ? "+effects" : "+object") }.joined(separator: "\n")
        return SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

public enum RemovalError: Error, Equatable, LocalizedError, CustomStringConvertible {
    case invalid(String)
    case notBuilt(String, package: String)

    public var description: String {
        switch self {
        case .invalid(let why): return "Invalid removal: \(why)."
        case .notBuilt(let what, let package): return "\(what) is not built yet: package \(package) of docs/remove-plan.md builds it."
        }
    }

    public var errorDescription: String? { description }
}

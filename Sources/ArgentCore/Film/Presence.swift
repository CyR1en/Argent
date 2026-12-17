import Foundation

public struct Presence: Sendable, Equatable, Hashable {
    public enum Control: String, CaseIterable, Sendable, Codable {
        case texture, clarity, dehaze, vibrance, saturation

        public var title: String {
            switch self {
            case .texture: "Texture"
            case .clarity: "Clarity"
            case .dehaze: "Dehaze"
            case .vibrance: "Vibrance"
            case .saturation: "Saturation"
            }
        }
        public var range: ClosedRange<Float> { -100...100 }
        public var step: Float { 1 }
        public var flag: String { "--" + rawValue }

        public init?(flag: String) {
            guard let control = Self.allCases.first(where: { $0.flag == flag }) else { return nil }
            self = control
        }
        public var placement: Placement {
            switch self {
            case .texture, .clarity, .dehaze: .scene
            case .vibrance, .saturation: .print
            }
        }
    }

    public enum Placement: Sendable { case scene, print }

    public static let currentVersion = "2026-12-12-1"
    public static let identity = Presence()

    public private(set) var texture: Float = 0
    public private(set) var clarity: Float = 0
    public private(set) var dehaze: Float = 0
    public private(set) var vibrance: Float = 0
    public private(set) var saturation: Float = 0
    public private(set) var version = Presence.currentVersion

    public var isIdentity: Bool { self == Self.identity }

    private init() {}

    public init(_ values: [Control: Float], version: String = Presence.currentVersion) throws {
        try self.init(recorded: values, version: version)
        guard isIdentity || Self.supports(version: version) else { throw ManualDevelopmentError.unsupportedVersion(version) }
    }

    private init(recorded values: [Control: Float], version: String) throws {
        var result = Presence()
        for (control, value) in values { result.store(try Self.validated(value, for: control), at: control) }
        if !result.isAllZero { result.version = version }
        self = result
    }

    public func value(for control: Control) -> Float {
        switch control {
        case .texture: texture
        case .clarity: clarity
        case .dehaze: dehaze
        case .vibrance: vibrance
        case .saturation: saturation
        }
    }

    public func setting(_ control: Control, to value: Float) throws -> Presence {
        var values = Dictionary(uniqueKeysWithValues: Control.allCases.map { ($0, self.value(for: $0)) })
        values[control] = value
        return try Presence(values, version: version)
    }

    public func updatingVersion() throws -> Presence {
        try Presence(Dictionary(uniqueKeysWithValues: Control.allCases.map { ($0, value(for: $0)) }))
    }

    public func combined(with other: Presence) -> Presence {
        guard !isIdentity else { return other }
        guard !other.isIdentity else { return self }
        var values: [Control: Float] = [:]
        for control in Control.allCases {
            let sum = value(for: control) + other.value(for: control)
            values[control] = min(max(sum, control.range.lowerBound), control.range.upperBound)
        }
        return (try? Presence(recorded: values, version: other.version)) ?? other
    }

    public func acts(in placement: Placement) -> Bool {
        Control.allCases.contains { $0.placement == placement && value(for: $0) != 0 }
    }

    public static func supports(version: String) -> Bool { PresenceConstants.named(version) != nil }

    public func validateSupportedVersion() throws {
        guard isIdentity || Self.supports(version: version) else { throw ManualDevelopmentError.unsupportedVersion(version) }
    }

    private var isAllZero: Bool { Control.allCases.allSatisfy { value(for: $0) == 0 } }

    private mutating func store(_ value: Float, at control: Control) {
        switch control {
        case .texture: texture = value
        case .clarity: clarity = value
        case .dehaze: dehaze = value
        case .vibrance: vibrance = value
        case .saturation: saturation = value
        }
    }

    private static func validated(_ value: Float, for control: Control) throws -> Float {
        guard value.isFinite, control.range.contains(value) else { throw ManualDevelopmentError.invalidPresence(control, value) }
        return value == 0 ? 0 : value
    }
}

extension Presence: Codable {
    private struct Key: CodingKey {
        let stringValue: String
        var intValue: Int? { nil }
        init(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { nil }
        static let version = Key(stringValue: "version")
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: Key.self)
        let values = try Dictionary(uniqueKeysWithValues: Control.allCases.map {
            ($0, try c.decode(Float.self, forKey: Key(stringValue: $0.rawValue)))
        })
        try self.init(recorded: values, version: c.decode(String.self, forKey: .version))
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: Key.self)
        try c.encode(version, forKey: .version)
        for control in Control.allCases { try c.encode(value(for: control), forKey: Key(stringValue: control.rawValue)) }
    }
}

public enum PresenceError: Error, Equatable, LocalizedError, CustomStringConvertible {
    case notBuilt(String, package: String)

    public var description: String {
        switch self {
        case .notBuilt(let what, let package): return "\(what) is not built yet: package \(package) of docs/presence-plan.md builds it."
        }
    }

    public var errorDescription: String? { description }
}

public struct AutoPresence: Sendable, Equatable, Hashable, Codable {
    public static let identity = AutoPresence()

    public var presence: Presence
    public var referenceStops: Float

    public var isActive: Bool { !presence.isIdentity }

    public init(presence: Presence = .identity, referenceStops: Float = 0) {
        self.presence = presence
        self.referenceStops = presence.isIdentity ? 0 : (referenceStops == 0 ? 0 : referenceStops)
    }

    private enum CodingKeys: String, CodingKey { case presence, referenceStops }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let presence = try values.decode(Presence.self, forKey: .presence)
        let referenceStops = try values.decode(Float.self, forKey: .referenceStops)
        guard referenceStops.isFinite, (-32...32).contains(referenceStops) else {
            throw DecodingError.dataCorruptedError(forKey: .referenceStops, in: values,
                debugDescription: "Automatic Presence tonal reference must be finite and in -32...32.")
        }
        self.init(presence: presence, referenceStops: referenceStops)
    }

    public func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(presence, forKey: .presence)
        try values.encode(referenceStops, forKey: .referenceStops)
    }
}

import Foundation

public typealias AgentObject = [String: AgentValue]

public enum AgentValue: Codable, Equatable, Sendable {
    case null
    case bool(Bool)
    case integer(Int64)
    case number(Double)
    case string(String)
    case array([AgentValue])
    case object(AgentObject)

    public static func == (lhs: Self, rhs: Self) -> Bool {
        switch (lhs, rhs) {
        case (.null, .null): true
        case (.bool(let a), .bool(let b)): a == b
        case (.integer(let a), .integer(let b)): a == b
        case (.number(let a), .number(let b)): a == b
        case (.integer(let integer), .number(let number)),
             (.number(let number), .integer(let integer)): Int64(exactly: number) == integer
        case (.string(let a), .string(let b)): a == b
        case (.array(let a), .array(let b)): a == b
        case (.object(let a), .object(let b)): a == b
        default: false
        }
    }

    public init(from decoder: any Decoder) throws {
        let value = try decoder.singleValueContainer()
        if value.decodeNil() { self = .null }
        else if let bool = try? value.decode(Bool.self) { self = .bool(bool) }
        else if let integer = try? value.decode(Int64.self) { self = .integer(integer) }
        else if let number = try? value.decode(Double.self) { self = .number(number) }
        else if let string = try? value.decode(String.self) { self = .string(string) }
        else if let array = try? value.decode([AgentValue].self) { self = .array(array) }
        else { self = .object(try value.decode(AgentObject.self)) }
    }

    public func encode(to encoder: any Encoder) throws {
        var value = encoder.singleValueContainer()
        switch self {
        case .null: try value.encodeNil()
        case .bool(let bool): try value.encode(bool)
        case .integer(let integer): try value.encode(integer)
        case .number(let number): try value.encode(number)
        case .string(let string): try value.encode(string)
        case .array(let array): try value.encode(array)
        case .object(let object): try value.encode(object)
        }
    }
}

public struct AgentCall: Codable, Equatable, Sendable {
    public let id: UUID
    public let tool: String
    public let arguments: AgentObject
    /// When this process first had the call. The channel does not carry it.
    public private(set) var came = ContinuousClock.now

    private enum CodingKeys: CodingKey { case id, tool, arguments }

    public init(id: UUID = UUID(), tool: String, arguments: AgentObject = [:]) {
        self.id = id
        self.tool = tool
        self.arguments = arguments
    }

    public static func == (a: Self, b: Self) -> Bool { a.id == b.id && a.tool == b.tool && a.arguments == b.arguments }
}

public struct AgentToolResult: Sendable {
    public let fields: AgentObject
    public let code: AgentCode?
    public let pictures: [Data]

    public init(fields: AgentObject = [:], code: AgentCode? = nil, pictures: [Data] = []) {
        self.fields = fields
        self.code = code
        self.pictures = pictures
    }
}

public enum ChannelMessage: Codable, Equatable, Sendable {
    case hello(stamp: BuildStamp, hostName: String?)
    case ready(stamp: BuildStamp)
    case call(AgentCall)
    case cancel(id: UUID)
    case progress(id: UUID, completed: Double, total: Double?)
    case reply(id: UUID, fields: AgentObject, code: AgentCode?, pictureLengths: [Int])
    case accessEnded(code: AgentCode)
}

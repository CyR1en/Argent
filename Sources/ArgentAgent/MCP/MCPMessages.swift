import Foundation

enum MCPID: Hashable {
    case string(Data)
    case integer(Int64)

    init?(_ value: AgentValue?) {
        switch value {
        case .string(let string): self = .string(Data(string.utf8))
        case .integer(let integer): self = .integer(integer)
        default: return nil
        }
    }

    var json: AgentValue {
        switch self {
        case .string(let bytes): .string(String(decoding: bytes, as: UTF8.self))
        case .integer(let integer): .integer(integer)
        }
    }
}

struct MCPError: Error {
    let code: Int64
    let message: String
    let data: AgentObject?

    init(_ code: Int64, _ message: String, data: AgentObject? = nil) {
        self.code = code
        self.message = message
        self.data = data
    }

    static let parse = Self(-32700, "Parse error")
    static let invalidRequest = Self(-32600, "Invalid request")
    static let methodNotFound = Self(-32601, "Method not found")
    static let internalError = Self(-32603, "Internal error")

    static func invalidParams(_ message: String) -> Self { Self(-32602, message) }

    func reply(to id: MCPID?) -> AgentObject {
        var body: AgentObject = ["code": .integer(code), "message": .string(message)]
        body["data"] = data.map(AgentValue.object)
        return ["jsonrpc": .string("2.0"), "id": id?.json ?? .null, "error": .object(body)]
    }
}

struct MCPMessage {
    let id: MCPID?
    let method: String
    let params: AgentObject
    let meta: AgentObject

    enum Incoming {
        case message(MCPMessage)
        case error(MCPID?, MCPError)
        case ignore
    }

    static func decode(_ bytes: Data) -> Incoming {
        guard let value = try? JSONDecoder().decode(AgentValue.self, from: bytes) else {
            let validJSON = (try? JSONSerialization.jsonObject(with: bytes, options: .fragmentsAllowed)) != nil
            return .error(nil, validJSON ? .invalidRequest : .parse)
        }
        let object = value.object
        let id = MCPID(object?["id"])
        guard let object, object["jsonrpc"] == .string("2.0"),
              let method = object["method"]?.string,
              object["result"] == nil, object["error"] == nil,
              object["id"] == nil || id != nil else {
            return .error(id, .invalidRequest)
        }
        let params = object["params"]?.object
        let meta = params?["_meta"]?.object
        guard object["params"] == nil || params != nil, params?["_meta"] == nil || meta != nil else {
            return id == nil ? .ignore : .error(id, .invalidParams("Expected object params and _meta"))
        }
        return .message(MCPMessage(id: id, method: method, params: params ?? [:], meta: meta ?? [:]))
    }

    static func result(_ body: AgentObject, to id: MCPID) -> AgentObject {
        ["jsonrpc": .string("2.0"), "id": id.json, "result": .object(body)]
    }

    static func progress(_ token: MCPID, completed: Double, total: Double?) -> AgentObject {
        var params: AgentObject = ["progressToken": token.json, "progress": .number(completed)]
        params["total"] = total.map(AgentValue.number)
        return ["jsonrpc": .string("2.0"), "method": .string("notifications/progress"), "params": .object(params)]
    }
}

extension AgentValue {
    var object: AgentObject? {
        if case .object(let object) = self { return object }
        return nil
    }

    var array: [AgentValue]? {
        if case .array(let array) = self { return array }
        return nil
    }

    var string: String? {
        if case .string(let string) = self { return string }
        return nil
    }

    var numericValue: Double? {
        switch self {
        case .integer(let integer): Double(integer)
        case .number(let number) where number.isFinite: number
        default: nil
        }
    }
}

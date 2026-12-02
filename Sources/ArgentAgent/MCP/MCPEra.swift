enum MCPEra: String, CaseIterable {
    case modern = "2026-07-28"
    case november = "2025-11-25"
    case june = "2025-06-18"

    static let supportedVersions = Self.allCases.map { AgentValue.string($0.rawValue) }
    static let prefix = "io.modelcontextprotocol/"
    static let serverInfoKey = prefix + "serverInfo"
    static let capabilities: AgentValue = .object(["tools": .object([:])])
    static let cache: AgentObject = ["ttlMs": .integer(0), "cacheScope": .string("private")]

    func result(_ fields: AgentObject, serverInfo: AgentObject) -> AgentObject {
        guard self == .modern else { return fields }
        var fields = fields
        fields["resultType"] = .string("complete")
        fields["_meta"] = .object([Self.serverInfoKey: .object(serverInfo)])
        return fields
    }
}

struct MCPEraNegotiation {
    private enum Legacy {
        case idle
        case initializing(MCPEra, String?)
        case ready(MCPEra, String?)
    }

    private var legacy = Legacy.idle

    func context(for message: MCPMessage) throws(MCPError) -> (era: MCPEra, clientName: String?) {
        if message.method == "server/discover" || message.meta.keys.contains(where: { $0.hasPrefix(MCPEra.prefix) }) {
            return try modernContext(message.meta)
        }

        switch legacy {
        case .idle:
            if message.method == "initialize" || message.method == "ping" { return (.november, nil) }
            return try modernContext(message.meta)
        case .initializing(let era, let name):
            guard message.method == "ping" || message.method == "initialize" else {
                throw .invalidParams("Send notifications/initialized first")
            }
            return (era, name)
        case .ready(let era, let name):
            return (era, name)
        }
    }

    mutating func initialize(_ params: AgentObject) throws(MCPError) -> MCPEra {
        guard case .idle = legacy else {
            throw .invalidParams("The legacy session has already been initialized")
        }
        guard let version = params["protocolVersion"]?.string else {
            throw .invalidParams("Invalid initialize params")
        }
        let requested = MCPEra(rawValue: version)
        let era = requested.flatMap { $0 == .modern ? nil : $0 } ?? .november
        let name = Self.clientName(params["clientInfo"])
        if requested == era {
            guard name != nil else { throw .invalidParams("Invalid initialize params") }
            guard era.acceptsClientCapabilities(params["capabilities"]) else {
                throw .invalidParams("Invalid client capabilities")
            }
        }
        legacy = .initializing(era, name)
        return era
    }

    mutating func initialized() {
        if case .initializing(let era, let name) = legacy { legacy = .ready(era, name) }
    }

    private func modernContext(_ meta: AgentObject) throws(MCPError) -> (MCPEra, String?) {
        let prefix = MCPEra.prefix
        guard let version = meta[prefix + "protocolVersion"]?.string else {
            throw .invalidParams("Invalid or missing request metadata")
        }
        guard version == MCPEra.modern.rawValue else {
            throw MCPError(-32022, "Unsupported protocol version",
                           data: ["requested": .string(version), "supported": .array(MCPEra.supportedVersions)])
        }
        let client = meta[prefix + "clientInfo"]
        let name = Self.clientName(client)
        let logLevel = meta[prefix + "logLevel"]
        let levels: [AgentValue] = ["debug", "info", "notice", "warning", "error", "critical", "alert", "emergency"]
            .map(AgentValue.string)
        guard MCPEra.modern.acceptsClientCapabilities(meta[prefix + "clientCapabilities"]),
              client == nil || name != nil,
              logLevel == nil || logLevel.map(levels.contains) == true else {
            throw .invalidParams("Invalid or missing request metadata")
        }
        return (.modern, name)
    }

    private static func clientName(_ value: AgentValue?) -> String? {
        guard let identity = value?.object, identity["version"]?.string != nil else { return nil }
        return identity["name"]?.string
    }
}

private extension MCPEra {
    func acceptsClientCapabilities(_ value: AgentValue?) -> Bool {
        guard let value, let schema = Self.clientCapabilitySchemas[self] else { return false }
        return MCPValidation.validatesClientCapabilities(value, against: schema)
    }

    static let clientCapabilitySchemas: [Self: AgentObject] = {
        let object: AgentValue = .object(["type": .string("object")])
        func objectWith(_ properties: AgentObject) -> AgentValue {
            .object(["type": .string("object"), "properties": .object(properties)])
        }
        func mapOf(_ value: AgentValue) -> AgentValue {
            .object(["type": .string("object"), "additionalProperties": value])
        }

        let june: AgentObject = [
            "elicitation": object, "experimental": mapOf(object), "sampling": object,
            "roots": objectWith(["listChanged": .object(["type": .string("boolean")])]),
        ]
        var november = june
        november["elicitation"] = objectWith(["form": object, "url": object])
        november["sampling"] = objectWith(["context": object, "tools": object])
        november["tasks"] = objectWith([
            "cancel": object, "list": object, "requests": objectWith([
                "elicitation": objectWith(["create": object]),
                "sampling": objectWith(["createMessage": object]),
            ]),
        ])

        let jsonObject: AgentValue = .object(["$ref": .string("#/$defs/JSONObject")])
        let jsonValue: AgentValue = .object(["$ref": .string("#/$defs/JSONValue")])
        let modern: AgentObject = [
            "type": .string("object"),
            "properties": .object([
                "elicitation": objectWith(["form": jsonObject, "url": jsonObject]),
                "experimental": mapOf(jsonObject), "extensions": mapOf(jsonObject), "roots": object,
                "sampling": objectWith(["context": jsonObject, "tools": jsonObject]),
            ]),
            "$defs": .object([
                "JSONObject": mapOf(jsonValue),
                "JSONValue": .object(["anyOf": .array([
                    jsonObject, .object(["type": .string("array"), "items": jsonValue]),
                    .object(["type": .array(["string", "integer", "boolean"].map(AgentValue.string))]),
                ])]),
            ]),
        ]
        return [
            .modern: modern,
            .november: ["type": .string("object"), "properties": .object(november)],
            .june: ["type": .string("object"), "properties": .object(june)],
        ]
    }()
}

@testable import ArgentAgent
import Foundation
import Testing

struct ReleasedMCPSchema {
    let era: MCPEra
    private let root: AgentObject
    private let definitions: AgentObject

    init(_ era: MCPEra) throws {
        self.era = era
        let file = replayDirectory.appending(path: "Schemas/\(era.rawValue).json")
        root = try JSONDecoder().decode(AgentObject.self, from: Data(contentsOf: file))
        definitions = try #require(root[era == .june ? "definitions" : "$defs"]?.object)
    }

    func check(_ response: AgentObject, as methodSchema: String?, outputSchema: AgentObject? = nil) throws {
        if response["id"] == .null {
            // JSON-RPC requires null when the ID is unreadable. MCP's schemas exclude that ID.
            #expect(response["jsonrpc"] == .string("2.0"))
            #expect(response["error"]?.object?["code"] != nil)
            #expect(response["result"] == nil)
        } else if response["error"] != nil {
            let name = methodSchema ?? (era == .june ? "JSONRPCError" : "JSONRPCErrorResponse")
            try validate(.object(response), as: name)
        } else if response["method"] != nil {
            try validate(.object(response), as: "ProgressNotification")
            #expect(response["jsonrpc"] == .string("2.0"))
            #expect(response["id"] == nil)
        } else {
            try validate(.object(response), as: era == .june ? "JSONRPCResponse" : "JSONRPCResultResponse")
            let result = try #require(response["result"]?.object)
            try validate(.object(result), as: try #require(methodSchema))
            if era == .modern {
                #expect(result["resultType"] == .string("complete"))
                let server = try #require(result["_meta"]?.object?["io.modelcontextprotocol/serverInfo"]?.object)
                #expect(server["name"]?.string != nil)
                #expect(server["version"]?.string != nil)
            } else {
                #expect(result["resultType"] == nil)
                #expect(result["_meta"] == nil)
            }

            if methodSchema == "CallToolResult" {
                let content = try #require(result["content"]?.array)
                #expect(content.dropLast().allSatisfy { $0.object?["type"] == .string("image") })
                let text = try #require(content.last?.object)
                #expect(text["type"] == .string("text"))
                let textBytes = Data(try #require(text["text"]?.string).utf8)
                let fields = try JSONDecoder().decode(AgentObject.self, from: textBytes)
                if content.count > 1 {
                    #expect(result["structuredContent"] == nil, "\(era.rawValue) image result included structuredContent")
                } else {
                    #expect(result["structuredContent"] == .object(fields))
                }
                if result["isError"] != .bool(true) {
                    let schema = try #require(outputSchema)
                    let failure = MCPValidation.validate(.object(fields), against: schema, field: "result")
                    #expect(failure == nil, "\(era.rawValue) tool output failed at \(failure?.field ?? "")")
                }
            }
        }
    }

    private func validate(_ value: AgentValue, as name: String) throws {
        let schema = try #require(definitions[name]?.object)
        let failure = MCPValidation.validate(value, against: schema, root: root, field: name)
        #expect(failure == nil, "\(era.rawValue) \(name) failed at \(failure?.field ?? "")")
    }

    func acceptsClientCapabilities(_ value: AgentValue) throws -> Bool {
        let schema = try #require(definitions["ClientCapabilities"]?.object)
        return MCPValidation.validate(value, against: schema, root: root) == nil
    }
}

struct SchemaConformanceTests {
    @Test(arguments: MCPEra.allCases)
    func clientCapabilitiesMatchTheReleasedShapes(_ era: MCPEra) throws {
        let bytes = Data("""
        [
          {}, [], {"custom":[null,1.5]}, {"roots":[]}, {"roots":{"listChanged":true}},
          {"roots":{"listChanged":"custom"}}, {"sampling":false}, {"sampling":{"tools":[]}},
          {"sampling":{"tools":{"values":[true,1,{"nested":"value"}]}}},
          {"sampling":{"context":{"value":null}}}, {"elicitation":{"url":false}},
          {"elicitation":{"form":{}}}, {"experimental":{"extension":[]}},
          {"experimental":{"extension":{"value":1.5}}}, {"extensions":{"example.com/client":[]}},
          {"extensions":{"example.com/client":{"value":{"nested":true}}}},
          {"tasks":{"list":[]}}, {"tasks":{"requests":{"elicitation":{"create":[]}}}},
          {"tasks":{"requests":{"sampling":{"createMessage":{}}}}}
        ]
        """.utf8)
        let values = try JSONDecoder().decode([AgentValue].self, from: bytes)
        let schema = try ReleasedMCPSchema(era)
        for value in values {
            var negotiation = MCPEraNegotiation()
            let accepted: Bool
            if era == .modern {
                let message = MCPMessage(id: nil, method: "server/discover", params: [:], meta: [
                    MCPEra.prefix + "protocolVersion": .string(era.rawValue),
                    MCPEra.prefix + "clientCapabilities": value,
                ])
                accepted = (try? negotiation.context(for: message)) != nil
            } else {
                accepted = (try? negotiation.initialize([
                    "protocolVersion": .string(era.rawValue), "capabilities": value,
                    "clientInfo": .object(["name": .string("Fixture"), "version": .string("1")]),
                ])) != nil
            }
            #expect(try accepted == schema.acceptsClientCapabilities(value), "\(era.rawValue) capabilities: \(value)")
        }
    }

    @Test func boundedValidationUsesLocalReferencesAndStageFields() throws {
        let value = ToolSchema(["$ref": .string("#/$defs/Value")])
        let schema = ToolSchema(["type": .string("object"), "additionalProperties": .bool(false),
                                 "$defs": .object(["Value": .object(["type": .string("integer"),
                                                                      "maximum": .integer(Int64.max - 1)])])],
                                properties: ["value": ToolField(value, stage: .one, required: true),
                                             "hidden": ToolField(value, stage: .two)])
        let stageOne = schema.json(at: .one)
        #expect(MCPValidation.validate(.object(["value": .integer(Int64.max - 1)]), against: stageOne) == nil)
        #expect(MCPValidation.validate(.object(["value": .integer(Int64.max)]), against: stageOne)?.code == .outOfRange)
        #expect(MCPValidation.validate(.object(["value": .bool(true)]), against: stageOne)?.field == "arguments.value")
        #expect(MCPValidation.validate(.object(["value": .integer(1), "hidden": .integer(1)]), against: stageOne) != nil)
        #expect(MCPValidation.validate(.object([:]), against: stageOne)?.field == "arguments.value")
        #expect(MCPValidation.validate(.integer(1), against: ["$ref": .string("https://example.com/schema")]) != nil)
        #expect(MCPValidation.validate(.integer(1), against: ["$ref": .string("#")])?.code == .tooLarge)
    }

    @Test func disallowedPropertiesNameTheirPath() {
        let closed: AgentObject = ["type": .string("object"), "additionalProperties": .bool(false)]
        var schema = closed
        schema["properties"] = .object([
            "mask": .object(["properties": .object(["shape": .object(closed)])]),
            "frames": .object(["type": .string("array"), "items": .object(closed)]),
        ])
        let cases: [(AgentObject, String)] = [
            (["grain": .bool(true)], "arguments.grain"),
            (["mask": .object(["shape": .object(["extra": .null])])], "arguments.mask.shape.extra"),
            (["frames": .array([.object([:]), .object(["extra": .null])])], "arguments.frames[1].extra"),
            (["zeta": .null, "alpha": .null], "arguments.alpha"),
        ]
        for (arguments, field) in cases {
            let refusal = MCPValidation.validate(.object(arguments), against: schema)
            #expect(refusal?.code == .invalidArguments)
            #expect(refusal?.field == field)
        }
    }

    @Test func disallowedPropertiesOnlyNamePlainASCIIKeys() {
        let schema: AgentObject = ["type": .string("object"), "additionalProperties": .bool(false)]
        let unsafe = ["", "scene.tone", "frames[1]", "paper grade", "print\"stock", "label\nNext step",
                      "é", String(repeating: "a", count: 65), String(repeating: "a", count: 1_100)]
        for name in unsafe {
            let refusal = MCPValidation.validate(.object([name: .null]), against: schema, field: "arguments.look")
            #expect(refusal?.code == .invalidArguments)
            #expect(refusal?.field == "arguments.look")
        }

        let longestPlain = "A0_" + String(repeating: "a", count: 61)
        let boundary = MCPValidation.validate(.object([longestPlain: .null]), against: schema)
        #expect(boundary?.code == .invalidArguments)
        #expect(boundary?.field == "arguments." + longestPlain)

        let mixed = MCPValidation.validate(.object(["": .null, "a.b": .null, "alpha": .null, "zeta": .null]),
                                            against: schema)
        #expect(mixed?.code == .invalidArguments)
        #expect(mixed?.field == "arguments.alpha")

        let noPlain = MCPValidation.validate(.object(["": .null, "a.b": .null]), against: schema)
        #expect(noPlain?.code == .invalidArguments)
        #expect(noPlain?.field == "arguments")
    }

    @Test(arguments: ["plain", "oneOf", "anyOf"])
    func allowedValuesAreCheckedBeforeDisallowedProperties(_ keyword: String) {
        let closed: AgentObject = [
            "type": .string("object"), "additionalProperties": .bool(false),
            "properties": .object([
                "rating": .object(["type": .string("integer"), "minimum": .integer(-2), "maximum": .integer(1)]),
                "frames": .object(["type": .string("array"), "maxItems": .integer(1)]),
            ]),
        ]
        let fallback: AgentValue = .object(["type": .string("string")])
        let schema = keyword == "plain" ? closed : [keyword: .array([fallback, .object(closed)])]

        let range = MCPValidation.validate(.object(["rating": .integer(2), "extra": .null]), against: schema)
        #expect(range?.code == .outOfRange)
        #expect(range?.field == "arguments.rating")
        #expect(range?.minimum == .integer(-2) && range?.maximum == .integer(1))

        let size = MCPValidation.validate(.object(["frames": .array([.null, .null]), "extra": .null]), against: schema)
        #expect(size?.code == .tooLarge)
        #expect(size?.field == "arguments.frames")
        #expect(size?.limit == .integer(1))
    }

    @Test func aMissingRequiredPropertyWinsOverTheMinimumPropertyCount() {
        let schema: AgentObject = ["type": .string("object"), "properties": .object([
            "look": .object(["type": .string("object"), "minProperties": .integer(1),
                             "required": .array([.string("revision")])]),
        ])]
        let refusal = MCPValidation.validate(.object(["look": .object([:])]), against: schema)
        #expect(refusal?.code == .invalidArguments)
        #expect(refusal?.field == "arguments.look.revision")
    }

    @Test(arguments: ["oneOf", "anyOf"])
    func alternativeSchemasNameDisallowedPropertiesAndKeepLimitErrors(_ keyword: String) {
        let closed: AgentValue = .object(["type": .string("object"), "additionalProperties": .bool(false)])
        let text: AgentValue = .object(["type": .string("string")])
        let unknown: AgentValue = .object(["halation": .integer(120)])
        let refusal = MCPValidation.validate(unknown, against: [keyword: .array([closed, text])])
        #expect(refusal?.code == .invalidArguments)
        #expect(refusal?.field == "arguments.halation")
        #expect(MCPValidation.validate(unknown, against: [keyword: .array([closed, .bool(true)])]) == nil)

        let number: AgentValue = .object(["properties": .object([
            "rating": .object(["type": .string("integer"), "minimum": .integer(-2), "maximum": .integer(1)]),
        ])])
        let range = MCPValidation.validate(.object(["rating": .integer(2)]),
                                           against: [keyword: .array([number, closed])])
        #expect(range?.code == .outOfRange)
        #expect(range?.field == "arguments.rating")
        #expect(range?.minimum == .integer(-2) && range?.maximum == .integer(1))

        let array: AgentValue = .object(["properties": .object([
            "frames": .object(["type": .string("array"), "maxItems": .integer(1)]),
        ])])
        let size = MCPValidation.validate(.object(["frames": .array([.integer(1), .integer(2)])]),
                                          against: [keyword: .array([array, closed])])
        #expect(size?.code == .tooLarge)
        #expect(size?.field == "arguments.frames")
        #expect(size?.limit == .integer(1))
    }

    @Test(arguments: ["oneOf", "anyOf"])
    func alternativeSchemasPreserveBoundsAndItemLimits(_ keyword: String) throws {
        let fallback: AgentValue = .object(["type": .string("string")])
        let number: AgentValue = .object(["type": .string("number"),
                                          "exclusiveMinimum": .integer(0), "exclusiveMaximum": .integer(3)])
        let array: AgentValue = .object(["type": .string("array"), "maxItems": .integer(2)])

        let range = try #require(MCPValidation.validate(.integer(0), against: [keyword: .array([number, fallback])],
                                                          field: "arguments.value")).result
        #expect(range.code == .outOfRange)
        #expect(range.fields["field"] == .string("arguments.value"))
        #expect(range.fields["minimum"] == .integer(0))
        #expect(range.fields["maximum"] == .integer(3))

        let size = try #require(MCPValidation.validate(.array([.integer(1), .integer(2), .integer(3)]),
                                                         against: [keyword: .array([array, fallback])],
                                                         field: "arguments.items")).result
        #expect(size.code == .tooLarge)
        #expect(size.fields["field"] == .string("arguments.items"))
        #expect(size.fields["limit"] == .integer(2))
    }

    @Test func validationAppliesArrayStringAndCombinationRules() {
        let number: AgentValue = .object(["type": .string("number"), "exclusiveMinimum": .integer(0)])
        let text: AgentValue = .object(["type": .string("string"), "maxLength": .integer(2),
                                        "pattern": .string("^[a-z]+$")])
        let schema: AgentObject = ["type": .string("array"), "prefixItems": .array([text]), "items": number,
                                  "contains": .object(["const": .integer(2)]), "uniqueItems": .bool(true),
                                  "minItems": .integer(2), "maxItems": .integer(3)]
        #expect(MCPValidation.validate(.array([.string("ok"), .integer(2), .number(0.5)]), against: schema) == nil)
        #expect(MCPValidation.validate(.array([.string("OK"), .integer(2)]), against: schema) != nil)
        #expect(MCPValidation.validate(.array([.string("ok"), .integer(2), .number(2)]), against: schema) != nil)
        #expect(MCPValidation.validate(.array([.string("abc"), .integer(2)]), against: schema) != nil)
        #expect(MCPValidation.validate(.array([.string("ok"), .integer(3)]), against: schema) != nil)
        #expect(MCPValidation.validate(.array([.string("ok"), .integer(2), .integer(0)]), against: schema)?.code == .outOfRange)

        let either: AgentObject = ["oneOf": .array([number, .object(["type": .string("integer")])])]
        #expect(MCPValidation.validate(.number(0.5), against: either) == nil)
        #expect(MCPValidation.validate(.integer(1), against: either) != nil)
    }
}

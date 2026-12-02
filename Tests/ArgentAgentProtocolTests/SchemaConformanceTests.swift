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

    func check(_ response: AgentObject, as methodSchema: String?) throws {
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
                let structured = try #require(result["structuredContent"]?.object)
                let content = try #require(result["content"]?.array)
                #expect(content.dropLast().allSatisfy { $0.object?["type"] == .string("image") })
                let text = try #require(content.last?.object)
                #expect(text["type"] == .string("text"))
                let textBytes = Data(try #require(text["text"]?.string).utf8)
                #expect(try JSONDecoder().decode(AgentObject.self, from: textBytes) == structured)
            }
        }
    }

    private func validate(_ value: AgentValue, as name: String) throws {
        let schema = try #require(definitions[name]?.object)
        let failure = MCPValidation.validate(value, against: schema, root: root, field: name)
        #expect(failure == nil, "\(era.rawValue) \(name) failed at \(failure?.field ?? "")")
    }
}

struct SchemaConformanceTests {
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

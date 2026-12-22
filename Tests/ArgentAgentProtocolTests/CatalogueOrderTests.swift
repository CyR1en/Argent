@testable import ArgentAgent
import Foundation
import Testing

struct CatalogueOrderTests {
    @Test func namesAndStagesMatchThePlan() {
        let stageOne = ["status", "view_frame", "adjust_frames"]
        let stageTwo = ["list_frames", "get_frame", "view_roll", "compare_frames", "review_frames", "list_stocks",
                        "list_presets", "set_roll_look", "paste_adjustments", "reset_frames", "set_flags", "undo"]
        let stageThree = ["add_mask", "update_mask", "delete_mask", "develop", "develop_status"]
        #expect(AgentCatalogue.shippedStage == .one)
        #expect(AgentCatalogue.tools(at: .one).map(\.name) == stageOne)
        #expect(AgentCatalogue.tools(at: .two).map(\.name) == stageOne + stageTwo)
        #expect(AgentCatalogue.tools(at: .three).map(\.name) == stageOne + stageTwo + stageThree)
        #expect(AgentCatalogue.all.map(\.name) == stageOne + stageTwo + stageThree)
    }

    @Test func aSchemaTheListShortensIsStillCheckedWhole() throws {
        func child(_ schema: AgentObject, _ path: [String]) throws -> AgentObject {
            try path.reduce(schema) { try #require($0["properties"]?.object?[$1]?.object) }
        }
        let short = [("adjust_frames", ["curves", "blue"], ["curves", "tone"]), ("adjust_frames", ["light_offset"], nil),
                     ("adjust_frames", ["presence_offset"], nil), ("adjust_frames", ["balance_offset"], nil),
                     ("view_frame", ["try_settings", "geometry"], nil), ("view_frame", ["try_settings", "light"], nil)]
            as [(String, [String], [String]?)]
        for (name, path, like) in short {
            let tool = try #require(AgentCatalogue.tools(at: .two).first { $0.name == name })
            let listed = try child(tool.inputSchema.listedJSON(at: .two), path), whole = try child(tool.inputSchema.json(at: .two), path)
            #expect(listed["type"] == .string("object") && listed["properties"] == nil && whole["properties"] != nil)
            if let like { #expect(try child(tool.inputSchema.listedJSON(at: .two), like) == whole) }
            let unknown = path.reversed().reduce(AgentValue.object(["other": .integer(1)])) { .object([$1: $0]) }
            var arguments = try #require(unknown.object)
            if name == "adjust_frames" { arguments["references"] = tool.example?.arguments["references"] }
            let issue = MCPValidation.validate(.object(arguments), against: tool.inputSchema.json(at: .two))
            #expect(issue?.field == "arguments.\(path.joined(separator: ".")).other")
        }
    }

    @Test func aSchemaTheListPointsElsewhereIsTheSameShapeThere() throws {
        func value(_ root: AgentObject, at pointer: String) throws -> AgentValue {
            try pointer.dropFirst(2).split(separator: "/").reduce(.object(root)) { value, key in
                try #require(value.object?[String(key)] ?? Int(key).flatMap { value.array?[$0] }, "\(pointer)")
            }
        }
        func pointers(_ listed: AgentValue, _ whole: AgentValue) -> [(String, AgentValue)] {
            if let fields = listed.object, let shapes = whole.object {
                if let pointer = fields["$ref"]?.string, shapes["$ref"] == nil { return [(pointer, whole)] }
                return fields.flatMap { key, field in shapes[key].map { pointers(field, $0) } ?? [] }
            }
            if let items = listed.array, let shapes = whole.array { return zip(items, shapes).flatMap(pointers) }
            return []
        }
        for stage in AgentStage.allCases {
            var tools: Set<String> = []
            for tool in AgentCatalogue.tools(at: stage) {
                let listed = tool.inputSchema.listedJSON(at: stage), whole = tool.inputSchema.json(at: stage)
                for (pointer, shape) in pointers(.object(listed), .object(whole)) {
                    #expect(try value(listed, at: pointer) == shape, "\(tool.name) \(pointer)")
                    tools.insert(tool.name)
                }
            }
            #expect(tools == Set(stage == .one ? [] : ["adjust_frames", "paste_adjustments"] + (stage == .three ? ["add_mask"] : [])))
        }
    }

    @Test func bothRollReadsTakeOneOptionalFrameFilter() throws {
        let filters = ["flagged", "unflagged", "shown", "edited", "unedited"]
        #expect(AgentFrameFilter.allCases.map(\.rawValue) == filters)
        let taking = AgentCatalogue.tools(at: .three).filter { $0.inputSchema.properties?["only"] != nil }
        #expect(taking.map(\.name).filter(["list_frames", "view_roll"].contains) == ["list_frames", "view_roll"])
        for name in ["list_frames", "view_roll"] {
            let tool = try #require(AgentCatalogue.tools(at: .two).first { $0.name == name })
            #expect(tool.description.contains("unless only is shown") && tool.description.contains("with the same only"))
            let schema = tool.inputSchema.listedJSON(at: .two)
            #expect(schema["properties"]?.object?["only"] == .object(["enum": .array(filters.map(AgentValue.string))]))
            #expect(MCPValidation.validate(.object([:]), against: schema) == nil)
            for filter in filters { #expect(MCPValidation.validate(.object(["only": .string(filter)]), against: schema) == nil) }
            for other in [AgentValue.string("all"), .string("Flagged"), .null, .array([.string("flagged")])] {
                let issue = MCPValidation.validate(.object(["only": other]), against: schema)
                #expect(issue?.code == .invalidArguments && issue?.field == "arguments.only")
            }
        }
    }

    @Test func stageOneListKeepsItsOriginalWireBytes() throws {
        func entry(_ tool: ToolDescriptor) -> AgentObject {
            ["name": .string(tool.name), "description": .string(tool.description),
             "inputSchema": .object(tool.inputSchema.listedJSON(at: .one)), "annotations": .object(tool.annotations)]
        }
        let shipped = AgentCatalogue.tools(at: .one).map(entry)
        var baseline = AgentCatalogue.all.filter { $0.stage == .one }.map(entry)
        let index = try #require(baseline.firstIndex { $0["name"] == .string("adjust_frames") })
        let schema = #"""
        {"type":"object","additionalProperties":false,"minProperties":2,"required":["reference"],"properties":{
          "reference":{"type":"object","additionalProperties":false,"required":["frame_id","opening_id","revision"],"properties":{
            "opening_id":{"type":"string","format":"uuid"},"frame_id":{"type":"string","format":"uuid"},
            "revision":{"type":"string","pattern":"^[0-9a-f]{64}$"}}},
          "light":{"type":"object","additionalProperties":false,"minProperties":1,"properties":{
            "exposure":{"type":"number","minimum":-5,"maximum":5},"contrast":{"type":"number","minimum":-100,"maximum":100},
            "highlights":{"type":"number","minimum":-100,"maximum":100},"shadows":{"type":"number","minimum":-100,"maximum":100},
            "whites":{"type":"number","minimum":-100,"maximum":100},"blacks":{"type":"number","minimum":-100,"maximum":100}}},
          "presence":{"type":"object","additionalProperties":false,"minProperties":1,"properties":{
            "texture":{"type":"number","minimum":-100,"maximum":100},"clarity":{"type":"number","minimum":-100,"maximum":100},
            "dehaze":{"type":"number","minimum":-100,"maximum":100},"vibrance":{"type":"number","minimum":-100,"maximum":100},
            "saturation":{"type":"number","minimum":-100,"maximum":100}}}}}
        """#
        baseline[index] = [
            "name": .string("adjust_frames"), "inputSchema": try JSONDecoder().decode(AgentValue.self, from: Data(schema.utf8)),
            "description": .string("Set Light and Presence on the frame open on the roll page. Take its reference and revision from status. Send only the values to change. Exposure is in EV. Other values use the inspector's scale. Changes form one Undo step in Argent."),
            "annotations": .object(["readOnlyHint": .bool(false), "openWorldHint": .bool(false)]),
        ]
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        #expect(try encoder.encode(shipped) == encoder.encode(baseline))
    }

    @Test func stageTwoAdjustmentTargetsAreExclusive() throws {
        let tool = try #require(AgentCatalogue.tools(at: .two).first { $0.name == "adjust_frames" })
        let schema = tool.inputSchema.json(at: .two)
        let reference: AgentValue = .object([
            "opening_id": .string("11111111-1111-4111-8111-111111111111"),
            "frame_id": .string("22222222-2222-4222-8222-222222222222"),
            "revision": .string(String(repeating: "a", count: 64)),
        ])
        let light: AgentValue = .object(["exposure": .integer(1)])
        let presence: AgentValue = .object(["clarity": .integer(5)])
        let references: AgentValue = .array([reference])
        for invalid in [
            ["light": light, "presence": presence],
            ["reference": reference, "references": references, "light": light],
            ["reference": reference, "light_offset": light],
        ] {
            #expect(MCPValidation.validate(.object(invalid), against: schema)?.code == .invalidArguments)
        }
        #expect(MCPValidation.validate(.object(["reference": reference, "light": light]), against: schema) == nil)
        #expect(MCPValidation.validate(.object(["references": references, "light_offset": light]), against: schema) == nil)
        let later = try #require(AgentCatalogue.tools(at: .three).first { $0.name == "adjust_frames" })
        #expect(later.inputSchema.json(at: .three) == schema)
        let example = try MCPValidation.fixtureExample(for: tool, at: .two)
        #expect(example.arguments["references"] != nil && example.result["outcomes"] != nil)
    }

    @Test func labBalanceSchemasDistinguishRollAndFrameModes() throws {
        let rollInputSchema = AgentCatalogue.setRollLook.inputSchema.json(at: .two)
        let rollOutputSchema = AgentCatalogue.setRollLook.outputSchema.json(at: .two)
        let adjustSchema = try #require(AgentCatalogue.tools(at: .two).first { $0.name == "adjust_frames" }).inputSchema.json(at: .two)
        let opening = AgentValue.string("11111111-1111-4111-8111-111111111111")
        let revision = AgentValue.string(String(repeating: "a", count: 64))
        let reference: AgentValue = .object([
            "opening_id": opening, "frame_id": .string("22222222-2222-4222-8222-222222222222"), "revision": revision,
        ])

        for mode in AgentLabBalance.allCases {
            let rollArgs: AgentObject = ["opening_id": opening, "revision": revision, "lab_balance": .string(mode.rawValue)]
            let validForRollInput = AgentLabBalance.rollInputCases.contains(mode)
            #expect((MCPValidation.validate(.object(rollArgs), against: rollInputSchema) == nil) == validForRollInput, "\(mode.rawValue)")

            let rollReply: AgentObject = [
                "outcome": .string("unchanged"),
                "opening_id": opening,
                "look": .object([
                    "revision": revision, "stock_id": .string("fixture-colour"), "rendered_stock_id": .string("fixture-colour"),
                    "rated_at_stops": .integer(0), "lab_balance": .string(mode.rawValue),
                    "monochrome_filter": .null, "paper_grade": .null,
                    "process_id": .null, "print_medium_id": .null, "film_format": .string("35mm"),
                    "capture_illuminant_id": .null, "spatial_optics": .bool(false),
                ]),
            ]
            #expect(MCPValidation.validate(.object(rollReply), against: rollOutputSchema) == nil, "\(mode.rawValue)")

            let frameArgs: AgentObject = [
                "references": .array([reference]), "look": .object(["lab_balance": .string(mode.rawValue)]),
            ]
            let validForFrame = AgentLabBalance.frameCases.contains(mode)
            #expect((MCPValidation.validate(.object(frameArgs), against: adjustSchema) == nil) == validForFrame, "\(mode.rawValue)")
        }
    }

    @Test func fixtureExamplesFollowTheSelectedStageForm() throws {
        let text = ToolSchema(["type": .string("string")])
        let later = ToolDescriptor("staged_fixture", stage: .three, description: "Third stage.", readOnly: true,
            outputSchema: .object(["third": ToolField(text, stage: .three, required: true)]),
            example: ToolExample(result: ["third": .string("stage three")]))
        let initial = ToolDescriptor("staged_fixture", stage: .one, description: "First stage.", readOnly: true,
            outputSchema: .object(["first": ToolField(text, stage: .one, required: true)]),
            example: ToolExample(result: ["first": .string("stage one")]), laterForms: [later])
        let first = try MCPValidation.fixtureExample(for: initial, at: .one)
        let second = try MCPValidation.fixtureExample(for: initial, at: .two)
        let third = try MCPValidation.fixtureExample(for: initial, at: .three)
        #expect(first.result == ["first": .string("stage one")])
        #expect(second.result == first.result)
        #expect(third.result == ["third": .string("stage three")])
    }

    @Test func onlyDebugCanRaiseTheShippedStage() {
        #expect(AgentCatalogue.stage(environment: [:]) == .one)
        for invalid in ["", "0", "4", "next"] {
            #expect(AgentCatalogue.stage(environment: ["ARGENT_AGENT_STAGE": invalid]) == .one)
        }
        #if DEBUG
        #expect(AgentCatalogue.stage(environment: ["ARGENT_AGENT_STAGE": "2"]) == .two)
        #expect(AgentCatalogue.stage(environment: ["ARGENT_AGENT_STAGE": "3"]) == .three)
        #else
        #expect(AgentCatalogue.stage(environment: ["ARGENT_AGENT_STAGE": "3"]) == .one)
        #endif
    }

    @Test func schemasHideLaterFieldsAndTheirRequiredNames() {
        let text = ToolSchema(["type": .string("string")])
        let frame = ToolSchema.object([
            "id": ToolField(text, stage: .one, required: true),
            "mask": ToolField(text, stage: .three, required: true),
        ])
        let schema = ToolSchema.object([
            "frame": ToolField(frame, stage: .one, required: true),
            "stock": ToolField(text, stage: .two, required: true),
        ])
        let tool = ToolDescriptor("example", stage: .one, description: "An example.", readOnly: true,
                                  inputSchema: schema, outputSchema: schema)
        for schema in [tool.inputSchema, tool.outputSchema] {
            let oldFrame = ToolSchema.object(["id": ToolField(text, stage: .one, required: true)])
            #expect(schema.json(at: .one)["properties"] == .object(["frame": .object(oldFrame.json(at: .one))]))
            #expect(schema.json(at: .one)["required"] == .array([.string("frame")]))
            #expect(schema.json(at: .two)["required"] == .array([.string("frame"), .string("stock")]))
            #expect(schema.json(at: .three)["properties"] == .object([
                "frame": .object(frame.json(at: .three)), "stock": .object(text.json(at: .three)),
            ]))
            #expect(frame.json(at: .three)["required"] == .array([.string("id"), .string("mask")]))
        }
    }
}

struct ChannelMessageValueTests {
    @Test func headerRoundTripsJSONValuesWithoutLosingIntegerPrecision() throws {
        let call = ChannelMessage.call(AgentCall(tool: "adjust_frames", arguments: [
            "fraction": .number(0.25), "whole": .number(1), "integer": .integer(.max), "flag": .bool(true),
        ]))
        #expect(try JSONDecoder().decode(ChannelMessage.self, from: JSONEncoder().encode(call)) == call)
        #expect(AgentValue.bool(true) != .integer(1))
        #expect(AgentValue.integer(Int64.max) != .number(Double(Int64.max)))
    }
}

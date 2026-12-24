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
                     ("adjust_frames", ["geometry", "perspective"], nil),
                     ("adjust_frames", ["lens", "defringe", "green_hue"], ["lens", "defringe", "purple_hue"]),
                     ("view_frame", ["try_settings", "geometry"], nil), ("view_frame", ["try_settings", "light"], nil)]
            as [(String, [String], [String]?)]
        for (name, path, like) in short {
            let tool = try #require(AgentCatalogue.tools(at: .two).first { $0.name == name })
            let listed = try child(tool.inputSchema.listedJSON(at: .two), path), whole = try child(tool.inputSchema.json(at: .two), path)
            #expect(listed["type"] == .string("object") && listed["properties"] == nil && whole["properties"] != nil)
            if let like {
                let shape = open(.object(try child(tool.inputSchema.listedJSON(at: .two), like)))
                #expect(shape.object?.filter { $0.key != "description" } == open(.object(whole)).object?.filter { $0.key != "description" })
            }
            let unknown = path.reversed().reduce(AgentValue.object(["other": .integer(1)])) { .object([$1: $0]) }
            var arguments = try #require(unknown.object)
            if name == "adjust_frames" { arguments["references"] = tool.example?.arguments["references"] }
            let issue = MCPValidation.validate(.object(arguments), against: tool.inputSchema.json(at: .two))
            if path.last != "green_hue" { #expect(issue?.field == "arguments.\(path.joined(separator: ".")).other") }
            #expect(issue?.field.hasPrefix("arguments.\(path.joined(separator: "."))") == true)
        }

        let tool = try #require(AgentCatalogue.tools(at: .two).first { $0.name == "adjust_frames" })
        let point: AgentValue = .object(["x": .number(0.1), "y": .number(0.1)]), line: AgentObject = ["axis": .string("vertical"), "start": point]
        for warp in [["quad": .object(["top_left": point])], ["guided_lines": .array([.object(line), .object(line)])]] as [AgentObject] {
            let arguments: AgentObject = ["references": try #require(tool.example?.arguments["references"]), "geometry": .object(warp)]
            let issue = MCPValidation.validate(.object(arguments), against: tool.inputSchema.json(at: .two))
            #expect(issue?.field.hasPrefix("arguments.geometry.\(warp.keys.first ?? "")") == true, "\(issue?.field ?? "accepted")")
        }

        let looks = try [tool.inputSchema.listedJSON(at: .two), tool.inputSchema.json(at: .two)].map { try child($0, ["look"]) }
        let values: [(String, [AgentValue], [AgentValue])] = [
            ("stock", [.object(["id": .string("a"), "revision": .string(String(repeating: "a", count: 64))])], [.string("a"), .object(["id": .string("a")])]),
            ("rated_at", [.integer(-2), .integer(1)], [.integer(2), .number(0.5)]), ("halation", [.integer(200)], [.integer(201), .bool(true)]),
            ("lab_balance", [.string("auto"), .string("cool")], [.string("print"), .integer(1)]),
            ("grain", [.string("natural"), .string("off")], [.string("on")]), ("paper_grade", [.integer(-1), .integer(5)], [.integer(6)]),
            ("monochrome_filter", [.string("none"), .string("red")], [.string("green")]),
        ]
        #expect(Set(values.map(\.0)) == Set(looks[1]["properties"]?.object?.keys.map { $0 } ?? []))
        for (field, taken, refused) in values {
            for look in looks {
                for value in taken + [.null] { #expect(MCPValidation.validate(.object([field: value]), against: look) == nil, "\(field) \(value)") }
                for value in refused { #expect(MCPValidation.validate(.object([field: value]), against: look) != nil, "\(field) \(value)") }
            }
        }
    }

    /// Codex 0.180.0 shows its model what a oneOf at the top of a schema holds and none of the fields beside it. In a schema of over 5,000
    /// bytes it drops every description, then empties what lies three deep. It counts the keywords below alone.
    @Test func aHostPassesOnEveryDescription() throws {
        func kept(_ schema: AgentValue) -> AgentValue {
            guard var fields = schema.object else { return schema }
            fields = fields.filter { ["$ref", "type", "description", "enum", "items", "minItems", "properties", "required",
                                      "additionalProperties", "anyOf", "oneOf", "allOf"].contains($0.key) }
            fields["items"] = fields["items"].map(kept)
            fields["properties"] = fields["properties"]?.object.map { .object($0.mapValues(kept)) }
            for name in ["anyOf", "oneOf", "allOf"] { fields[name] = fields[name]?.array.map { .array($0.map(kept)) } }
            if (fields["type"]?.array ?? [fields["type"] ?? .null]).contains(.string("object")), fields["properties"] == nil {
                fields["properties"] = .object([:])
            }
            return .object(fields)
        }
        /// Codex's newer models read the schema as TypeScript, which has a comment for a property and none for an array's items.
        func describesItems(_ schema: AgentValue) -> Bool {
            if let fields = schema.object { return fields["items"]?.object?["description"]?.string != nil || fields.values.contains(where: describesItems) }
            return schema.array?.contains(where: describesItems) ?? false
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        for tool in AgentCatalogue.tools(at: .three) {
            let listed = tool.inputSchema.listedJSON(at: .three), whole = tool.inputSchema.json(at: .three)
            #expect(!describesItems(.object(listed)), "\(tool.name)")
            #expect(listed["type"] == .string("object") && ["oneOf", "anyOf", "allOf"].allSatisfy { listed[$0] == nil }, "\(tool.name)")
            let bytes = try encoder.encode(kept(.object(listed))).count
            #expect(bytes <= 5_000, "\(tool.name) \(bytes)")
            #expect((whole["oneOf"] == nil) == (tool.rule == nil), "\(tool.name)")
            for rule in whole["oneOf"]?.array ?? [] {
                for case .string(let field) in rule.object?["required"]?.array ?? [] where field != "kind" {
                    #expect(tool.description.contains(field), "\(tool.name) \(field)")
                }
            }
        }
    }

    /// The list leaves it to the check to refuse other fields inside a long schema.
    private func open(_ value: AgentValue) -> AgentValue {
        if let fields = value.object { return .object(fields.filter { $0.key != "additionalProperties" }.mapValues(open)) }
        return value.array.map { .array($0.map(open)) } ?? value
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
                    #expect(try open(value(listed, at: pointer)) == open(shape), "\(tool.name) \(pointer)")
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
        let edits: AgentValue = .array([.object(["reference": reference, "light": light])])
        for invalid in [
            ["light": light, "presence": presence],
            ["reference": reference, "references": references, "light": light],
            ["reference": reference, "light_offset": light],
            ["reference": reference], ["references": references],
            ["edits": edits, "references": references], ["edits": edits, "reference": reference],
            ["edits": edits, "references": references, "reference": reference], ["edits": edits, "references": references, "light": light],
        ] {
            #expect(MCPValidation.validate(.object(invalid), against: schema)?.field == "arguments", "\(invalid.keys.sorted())")
        }
        #expect(MCPValidation.validate(.object(["edits": edits]), against: schema) == nil)
        #expect(MCPValidation.validate(.object(["edits": .array([.object(["reference": reference])]), "light_offset": light]), against: schema) == nil)
        let stageOne = try #require(AgentCatalogue.tools(at: .one).first { $0.name == "adjust_frames" }).inputSchema.json(at: .one)
        #expect(MCPValidation.validate(.object(["edits": edits]), against: stageOne) != nil)
        #expect(MCPValidation.validate(.object(["reference": reference, "light": light]), against: schema) == nil)
        #expect(MCPValidation.validate(.object(["references": references, "light_offset": light]), against: schema) == nil)
        let later = try #require(AgentCatalogue.tools(at: .three).first { $0.name == "adjust_frames" })
        #expect(later.inputSchema.json(at: .three) == schema)
        let example = try MCPValidation.fixtureExample(for: tool, at: .two)
        #expect(example.arguments["references"] != nil && example.result["outcomes"] != nil)
    }

    @Test func anEntryOfEditsIsListedShortAndCheckedWhole() throws {
        let tool = try #require(AgentCatalogue.tools(at: .two).first { $0.name == "adjust_frames" })
        let schema = tool.inputSchema.json(at: .two), listed = tool.inputSchema.listedJSON(at: .two)
        #expect(listed["properties"]?.object?["edits"] == (try JSONDecoder().decode(AgentValue.self, from: Data("""
        {"type":"array","minItems":1,"maxItems":36,"description":"Each entry takes this tool's edit groups beside its reference.",
         "items":{"type":"object","required":["reference"],"properties":{"reference":{"$ref":"#/properties/reference"}}}}
        """.utf8))))
        let whole = try #require(schema["properties"]?.object)
        let entry = try #require(whole["edits"]?.object?["items"]?.object)
        var groups = whole
        for target in ["references", "edits"] { groups[target] = nil }
        #expect(entry["properties"] == .object(groups) && entry["required"] == .array([.string("reference")]))
        #expect(entry["additionalProperties"] == .bool(false))

        let reference = try #require(tool.example?.arguments["references"]?.array?.first)
        func field(_ second: AgentObject) -> String? {
            let entries = [["reference": reference], second.merging(["reference": reference]) { given, _ in given }].map(AgentValue.object)
            return MCPValidation.validate(.object(["edits": .array(entries), "light": .object(["exposure": .integer(1)])]), against: schema)?.field
        }
        let centre: AgentValue = .object(["x": .number(0.5), "y": .number(0.5)])
        #expect(field([:]) == nil)
        #expect(field(["geometry": .object(["crop_to": .object(["aspect": .string("wide"), "center": centre])])])
            == "arguments.edits[1].geometry.crop_to.aspect")
        #expect(field(["light": .object(["warmth": .integer(1)])]) == "arguments.edits[1].light.warmth")
        #expect(field(["flagged": .bool(true)]) == "arguments.edits[1].flagged")
        #expect(field(["reference": .null]) == "arguments.edits[1].reference")
    }

    @Test func theLimitOfFramesCanEachTakeTheLongestEdit() throws {
        let tool = try #require(AgentCatalogue.tools(at: .two).first { $0.name == "adjust_frames" })
        let reference = try #require(tool.example?.arguments["references"]?.array?.first)
        func every(_ limits: [String: Int64]) -> AgentValue { .object(limits.mapValues { _ in .number(1.5) }) }
        let points = (0..<32).map { AgentValue.object(["input": .integer($0 * 8), "output": .integer($0 * 8)]) }
        let curve: AgentValue = .object(["points": .array(points),
                                         "regions": .object(["shadows": .integer(1), "darks": .integer(1), "lights": .integer(1), "highlights": .integer(1)])])
        let hue: AgentValue = .object(["low": .integer(20), "high": .integer(60)])
        let line: AgentValue = .object(["axis": .string("vertical"), "start": .object(["x": .number(0.1), "y": .number(0.1)]),
                                        "end": .object(["x": .number(0.1), "y": .number(0.9)])])
        let entry: AgentValue = .object([
            "reference": reference, "light": every(AgentCatalogue.lightLimits), "presence": every(AgentCatalogue.presenceLimits),
            "balance": every(AgentCatalogue.balanceLimits),
            "curves": .object(["tone": curve, "red": curve, "green": curve, "blue": curve]),
            "lens": .object(["distortion": .object(["on": .bool(true), "amount": .integer(90)]),
                             "defringe": .object(["purple_amount": .integer(3), "purple_hue": hue, "green_amount": .integer(3), "green_hue": hue]),
                             "vignetting": .object(["amount": .integer(4), "midpoint": .integer(50)])]),
            "geometry": .object([
                "crop_to": .object(["aspect": .string("3:4"), "center": .object(["x": .number(0.5), "y": .number(0.5)])]),
                "quarter_turns": .integer(1), "flip_horizontal": .bool(true), "flip_vertical": .bool(true), "straighten": .number(1.5),
                "constrain_to_image": .bool(true), "guided_lines": .array([line, line, line, line]),
                "perspective": .object(["vertical": .integer(1), "horizontal": .integer(1), "aspect": .integer(1), "scale": .integer(100),
                                        "offset_x": .integer(1), "offset_y": .integer(1)]),
            ]),
            "look": .object(["stock": .object(["id": .string("toy"), "revision": .string(String(repeating: "a", count: 64))]),
                             "rated_at": .integer(1), "lab_balance": .string("auto"), "grain": .string("off"), "halation": .integer(100),
                             "monochrome_filter": .string("red"), "paper_grade": .integer(2)]),
        ])
        let limit = AgentCatalogue.adjustmentBatchLimit, schema = tool.inputSchema.json(at: .two)
        #expect(MCPValidation.validate(.object(["edits": .array(Array(repeating: entry, count: limit))]), against: schema) == nil)
        let over = MCPValidation.validate(.object(["edits": .array(Array(repeating: entry, count: limit + 1))]), against: schema)
        #expect(over?.code == .tooLarge && over?.field == "arguments.edits" && over?.limit == .integer(Int64(limit)))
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

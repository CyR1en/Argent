@testable import ArgentAgent
import Foundation
import Testing

struct CatalogueOrderTests {
    @Test func namesAndStagesMatchThePlan() {
        let stageOne = ["status", "view_frame", "adjust_frames"]
        let stageTwo = ["list_frames", "get_frame", "view_roll", "compare_frames", "list_stocks", "list_presets",
                        "set_roll_look", "paste_adjustments", "reset_frames", "set_flags", "undo"]
        let stageThree = ["add_mask", "update_mask", "delete_mask", "develop", "develop_status"]
        #expect(AgentCatalogue.shippedStage == .one)
        #expect(AgentCatalogue.tools(at: .one).map(\.name) == stageOne)
        #expect(AgentCatalogue.tools(at: .two).map(\.name) == stageOne + stageTwo)
        #expect(AgentCatalogue.tools(at: .three).map(\.name) == stageOne + stageTwo + stageThree)
        #expect(AgentCatalogue.all.map(\.name) == stageOne + stageTwo + stageThree)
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

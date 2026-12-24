@testable import ArgentAgent
import Foundation
import Testing

struct RefusalSchemaTests {
    @Test func validationNamesTheSameFirstAllowedPropertyFiftyTimes() {
        let schema: AgentObject = ["type": .string("object"), "properties": .object([
            "alpha": .object(["type": .string("boolean")]), "beta": .object(["type": .string("integer")]),
        ])]
        let inputs = (0..<50).map { trial in
            var input = AgentObject(minimumCapacity: 2 + trial)
            for name in trial.isMultiple(of: 2) ? ["beta", "alpha"] : ["alpha", "beta"] {
                input[name] = .string("invalid")
            }
            return input
        }
        let fields = inputs.map { MCPValidation.validate(.object($0), against: schema)?.field }
        #expect(Set(fields) == ["arguments.alpha"])
    }

    @Test func aWriteWithoutAFramesRevisionSaysToReadTheFrameAgain() throws {
        let advice = AgentValue.string("This reference has no revision. Read the frame again, then send the reference that read returns.")
        var checked: Set<String> = []
        for tool in AgentCatalogue.tools(at: .three) where !tool.readOnly {
            let schema = tool.inputSchema.json(at: .three)
            let example = try MCPValidation.fixtureExample(for: tool, at: .three).arguments
            var calls = [example]
            if tool.name == "adjust_frames", let references = example["references"]?.array {
                let light = AgentValue.object(["contrast": .integer(5)])
                calls.append(["reference": references[0], "light": light])
                calls.append(["edits": .array(references.map { .object(["reference": $0, "light": light]) })])
            }
            for arguments in calls {
                try #require(MCPValidation.validate(.object(arguments), against: schema) == nil, "\(tool.name)")
                for (field, bare) in Self.withoutARevision(.object(arguments), at: "arguments") {
                    let refusal = MCPValidation.validate(bare, against: schema)
                    #expect(refusal?.code == .invalidArguments && refusal?.field == field, "\(tool.name) \(refusal?.field ?? "accepted")")
                    #expect(refusal?.result.fields["next"] == advice, "\(tool.name) \(field)")
                    checked.insert(tool.name)
                }
            }
        }
        #expect(checked == ["adjust_frames", "paste_adjustments", "reset_frames", "set_flags", "add_mask", "update_mask", "delete_mask"])

        // The roll's look and a stock have revisions of their own, which come from other reads.
        let look = try #require(AgentCatalogue.setRollLook.example?.arguments)
        for bare in [look.filter { $0.key != "revision" }, look.merging(["stock": .object(["id": .string("toy")])]) { $1 }] {
            let refusal = MCPValidation.validate(.object(bare), against: AgentCatalogue.setRollLook.inputSchema.json(at: .three))
            #expect(refusal?.code == .invalidArguments && refusal?.result.fields["next"] != advice, "\(refusal?.field ?? "accepted")")
        }
    }

    /// The value once for each frame reference in it, with that reference's revision left out, and the field then missing.
    private static func withoutARevision(_ value: AgentValue, at path: String) -> [(field: String, value: AgentValue)] {
        switch value {
        case .object(let fields):
            let own = fields["frame_id"] != nil && fields["revision"] != nil
                ? [(field: path + ".revision", value: AgentValue.object(fields.filter { $0.key != "revision" }))] : []
            return own + fields.flatMap { name, child in
                withoutARevision(child, at: path + "." + name).map { ($0.field, .object(fields.merging([name: $0.value]) { $1 })) }
            }
        case .array(let items):
            return items.indices.flatMap { index in
                withoutARevision(items[index], at: "\(path)[\(index)]").map { bare in
                    var changed = items
                    changed[index] = bare.value
                    return (bare.field, .array(changed))
                }
            }
        default:
            return []
        }
    }

    @Test func rollLookOutputRequiresFailureAdviceOnlyWithFailedSave() throws {
        let descriptor = AgentCatalogue.setRollLook
        let schema = descriptor.outputSchema.json(at: .two)
        let saved = try #require(descriptor.example?.result)
        var failed = saved
        failed["save"] = .string("save_failed")
        var savedWithAdvice = saved
        savedWithAdvice["next"] = .string("Tell the person the roll look could not be saved.")
        #expect(MCPValidation.validatesToolOutput(saved, against: schema))
        #expect(!MCPValidation.validatesToolOutput(failed, against: schema))
        #expect(!MCPValidation.validatesToolOutput(savedWithAdvice, against: schema))
        failed["next"] = savedWithAdvice["next"]
        #expect(MCPValidation.validatesToolOutput(failed, against: schema))

        var unchanged = saved
        unchanged["outcome"] = .string("unchanged")
        unchanged["save"] = nil
        unchanged["step_id"] = nil
        #expect(MCPValidation.validatesToolOutput(unchanged, against: schema))
        unchanged["save"] = .string("save_failed")
        #expect(!MCPValidation.validatesToolOutput(unchanged, against: schema))
        unchanged["next"] = savedWithAdvice["next"]
        #expect(MCPValidation.validatesToolOutput(unchanged, against: schema))
    }

    @Test func rollLookRefusalCatalogueMatchesTheG6Schema() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let suite = root.appendingPathComponent("scripts/agent-gates/g6-cases/set_roll_look.json")
        let data = try Data(contentsOf: suite)
        let gate = try JSONDecoder().decode(AgentObject.self, from: data)["baseline_refusal_schema"]
        let catalogue = AgentCatalogue.rollLookBaselineRefusal.json(at: .two)
        #expect(gate == .object(catalogue))
        if let evidence = ProcessInfo.processInfo.environment["ARGENT_G1_EVIDENCE"] {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let output = URL(fileURLWithPath: evidence).appendingPathComponent("set-roll-look-refusal-schema.json")
            try encoder.encode(catalogue).write(to: output)
        }
    }

    @Test(arguments: ["adjust_frames", "paste_adjustments", "reset_frames"])
    func batchNotReadyRowsRequireTheReason(_ name: String) throws {
        let tool = try #require(AgentCatalogue.tools(at: .two).first { $0.name == name })
        let schema = tool.outputSchema.json(at: .two)
        let reference: AgentObject = [
            "opening_id": .string("11111111-1111-4111-8111-111111111111"),
            "frame_id": .string("22222222-2222-4222-8222-222222222222"),
            "revision": .string(String(repeating: "a", count: 64)),
        ]
        var row: AgentObject = [
            "reference": .object(reference), "outcome": .string("skipped"),
            "code": .string("not_ready"), "next": .string("Read this frame again."),
        ]
        #expect(!MCPValidation.validatesToolOutput(["outcomes": .array([.object(row)])], against: schema))
        row["reason"] = .string("baseline_outdated")
        #expect(MCPValidation.validatesToolOutput(["outcomes": .array([.object(row)])], against: schema))
        for reason in ["adjustment_unavailable", "saved_adjustments_unreadable", "adjustments_held"] {
            row["reason"] = .string(reason)
            #expect(MCPValidation.validatesToolOutput(["outcomes": .array([.object(row)])], against: schema))
        }
        row["reason"] = .string("unrecognized_reason")
        #expect(!MCPValidation.validatesToolOutput(["outcomes": .array([.object(row)])], against: schema))
    }
}

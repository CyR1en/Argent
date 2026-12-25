@testable import ArgentAgent
import Foundation
import Testing

struct GuideBudgetTests {
    @Test(arguments: AgentStage.allCases, MCPEra.allCases)
    func guideAndCatalogueFitTheirWireBudgets(stage: AgentStage, era: MCPEra) async throws {
        let replies = try await discover(stage: stage, era: era)
        let guide = try #require(replies[0]["instructions"]?.string)
        #expect(guide == AgentCatalogue.instructions(for: stage))
        #expect(guide.hasPrefix("Argent edits and develops photos") && guide.utf8.count <= 2_500)
        #expect(guide.contains("internal_error"))
        #expect(guide.contains("view_roll") == (stage >= .two))
        #expect(guide.contains("develop_status") == (stage >= .three))
        #expect(guide.contains("Argent has Warmth and Magenta") && !guide.contains("no white balance"))
        #expect(guide.contains("Only the person can set them") == (stage == .one))
        #expect(guide.contains("Set balance for warmth") == (stage >= .two))

        let tools = try #require(replies[1]["tools"]?.array)
        #expect(tools.compactMap { $0.object?["name"]?.string } == AgentCatalogue.tools(at: stage).map(\.name))
        #expect(tools.allSatisfy { $0.object?["outputSchema"] == nil })
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        let bytes = try encoder.encode(AgentValue.array(tools)).count
        let limit = stage == .one ? 8_000 : 32_000
        #expect(bytes <= limit)
    }

    /// The names of a page's frames and what else it takes for each decide how many it has room for. A camera's own names leave room for all.
    @Test func aFrameTakesNoMoreBesideItsNameThanItsPageAllowsFor() throws {
        let third = AgentValue.number(1 / 3.0), faint = AgentValue.number(2.2843567251461987e-05), mean = AgentValue.number(128.35608552631578)
        let longest: [(tool: String, list: String, fields: AgentObject, bytesPerFrame: Int, most: Int)] = [
            ("list_frames", "frames", [
                "gap_seconds": .number(86_399.33333333333), "iso": .integer(102_400), "shutter_seconds": .number(1 / 60.0),
                "focal_length_mm": .number(70.5), "pixel_size": .object(["width": .integer(9_504), "height": .integer(6_336)]), "flagged": .bool(false),
                "edited_parts": .array(AgentEditedPart.allCases.map { .string($0.rawValue) }),
            ], AgentCatalogue.listFramesBytesPerFrame, AgentCatalogue.listFramesMaximumPageSize),
            ("view_roll", "tiles", [
                "id": .string("8B0B6A29"), "picture": .string("starting_point"),
                "measurements": .object([
                    "luminance": .object(["p05": third, "p50": third, "p95": third]), "shadows_clipped": faint, "highlights_clipped": faint,
                    "channel_means": .object(["red": mean, "green": mean, "blue": mean]), "sample_count": .integer(65_536),
                    "ends": .string("display"), "region": .object(["x": .integer(0), "y": .integer(0), "width": .integer(1), "height": .integer(1)]),
                ]),
            ], AgentCatalogue.rollViewBytesPerFrame, AgentCatalogue.rollViewMaximumPageSize),
            ("review_frames", "frames", ["group": .string("g12345")],
             AgentCatalogue.reviewFramesBytesPerFrame, AgentCatalogue.reviewFramesMaximumPageSize),
        ]
        for (name, list, fields, bytesPerFrame, most) in longest {
            let example = try #require(AgentCatalogue.tools(at: .two).first { $0.name == name }?.example?.result)
            var row = try #require(example[list]?.array?.first?.object).merging(fields) { $1 }
            row["name"] = .string("")
            var bytes = try JSONEncoder().encode(row).count + 1
            // Two frames at least share a group.
            if let group = example["groups"]?.array?.first { bytes += try JSONEncoder().encode(group).count / 2 + 1 }
            #expect(bytes <= bytesPerFrame, "\(name)")
            #expect(most * (bytesPerFrame + "DSC00001-HDR".utf8.count) + 500 <= AgentCatalogue.resultTextMaximum, "\(name)")
        }
    }

    private func discover(stage: AgentStage, era: MCPEra) async throws -> [AgentObject] {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }

        let inputURL = directory.appendingPathComponent("requests.jsonl")
        let outputURL = directory.appendingPathComponent("replies.jsonl")
        try (requests(for: era) + "\n").write(to: inputURL, atomically: true, encoding: .utf8)
        try Data().write(to: outputURL)
        let input = try FileHandle(forReadingFrom: inputURL)
        defer { try? input.close() }
        let output = try FileHandle(forWritingTo: outputURL)
        defer { try? output.close() }

        try await MCPServer(backend: DiscoveryBackend(), version: "test", stage: stage).run(input: input, output: output)

        let lines = try String(contentsOf: outputURL, encoding: .utf8).split(separator: "\n")
        try #require(lines.count == 2)
        return try lines.map { line in
            let reply = try JSONDecoder().decode(AgentObject.self, from: Data(line.utf8))
            return try #require(reply["result"]?.object)
        }
    }

    private func requests(for era: MCPEra) -> String {
        if era == .modern {
            return """
            {"jsonrpc":"2.0","id":1,"method":"server/discover","params":{"_meta":{"io.modelcontextprotocol/protocolVersion":"\(era.rawValue)","io.modelcontextprotocol/clientCapabilities":{}}}}
            {"jsonrpc":"2.0","id":2,"method":"tools/list","params":{"_meta":{"io.modelcontextprotocol/protocolVersion":"\(era.rawValue)","io.modelcontextprotocol/clientCapabilities":{}}}}
            """
        }
        return """
        {"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"\(era.rawValue)","capabilities":{},"clientInfo":{"name":"test","version":"1"}}}
        {"jsonrpc":"2.0","method":"notifications/initialized"}
        {"jsonrpc":"2.0","id":2,"method":"tools/list"}
        """
    }
}

private struct DiscoveryBackend: AgentBackend {
    func call(_ call: AgentCall, clientName: String?,
              progress: @escaping @Sendable (Double, Double?) async -> Void) async -> AgentToolResult {
        Issue.record("Discovery or listing reached the app")
        return AgentToolResult()
    }
}

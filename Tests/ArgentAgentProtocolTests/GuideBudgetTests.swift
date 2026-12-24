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

    @Test func theLongestListPageReachesTheModelWhole() throws {
        let tool = try #require(AgentCatalogue.tools(at: .two).first { $0.name == "list_frames" })
        var row = try #require(tool.example?.result["frames"]?.array?.first?.object)
        row.merge([
            "name": .string("DSC00001-HDR"), "gap_seconds": .number(3_600.5), "focal_length_mm": .number(70.5), "shutter_seconds": .number(0.0166666),
            "pixel_size": .object(["width": .integer(7_008), "height": .integer(4_672)]),
            "edited_parts": .array(AgentEditedPart.allCases.map { .string($0.rawValue) }),
        ]) { $1 }
        let rows = Array(repeating: AgentValue.object(row), count: AgentCatalogue.listFramesMaximumPageSize)
        #expect(try JSONEncoder().encode(AgentValue.array(rows)).count < 40_000)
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

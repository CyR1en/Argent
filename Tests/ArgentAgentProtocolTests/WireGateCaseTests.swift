@testable import ArgentAgent
import Foundation
import Testing

struct WireGateCaseTests {
    /// G6 runs on a signed build, long after a tool's output changes. Its cases name every field they allow, so they must follow.
    @Test func theWireGateAllowsEveryFieldAToolReturns() throws {
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../scripts/agent-gates/g6-cases").standardizedFileURL
        let cases = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "json" }
        var checked: Set<String> = []
        for url in cases.sorted(by: { $0.path < $1.path }) {
            let suite = try JSONDecoder().decode(AgentObject.self, from: Data(contentsOf: url))
            guard let name = suite["tool"]?.string, Self.reads.contains(name), let schema = suite["schema"]?.object else { continue }
            let tool = try #require(AgentCatalogue.tools(at: .three).first { $0.name == name })
            let active = try #require(suite["cases"]?.array).compactMap(\.object)
            let last = active.map { Self.stage($0["max_stage"]) ?? 3 }.max() ?? 3
            let stage = try #require(AgentStage(rawValue: last))
            let allowed = Self.fields(schema, definitions: suite["definitions"]?.object ?? [:])
            let returned = Self.fields(AgentCatalogue.tools(at: stage).first { $0.name == name }?.outputSchema.json(at: stage) ?? [:])
            #expect(returned.subtracting(allowed).sorted() == [], "\(url.lastPathComponent)")
            checked.insert(tool.name)
        }
        #expect(checked == Self.reads)
    }

    private static let reads: Set<String> = ["status", "list_frames", "get_frame", "view_frame", "list_stocks", "list_presets"]

    private static func stage(_ value: AgentValue?) -> Int? {
        if case .integer(let stage)? = value { Int(stage) } else { nil }
    }

    /// The path of every field the schema names, through its lists, choices and definitions.
    private static func fields(_ schema: AgentObject, definitions: AgentObject = [:], at path: String = "") -> Set<String> {
        if let name = schema["$ref"]?.string { return fields(definitions[name]?.object ?? [:], definitions: definitions, at: path) }
        var found: Set<String> = []
        for (name, child) in schema["properties"]?.object ?? [:] {
            let place = path.isEmpty ? name : "\(path).\(name)"
            found.insert(place)
            found.formUnion(fields(child.object ?? [:], definitions: definitions, at: place))
        }
        for choice in ["anyOf", "oneOf"].flatMap({ schema[$0]?.array ?? [] }) {
            found.formUnion(fields(choice.object ?? [:], definitions: definitions, at: path))
        }
        if let items = schema["items"]?.object { found.formUnion(fields(items, definitions: definitions, at: path + "[]")) }
        return found
    }
}

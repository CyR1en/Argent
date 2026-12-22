@testable import ArgentAgent
import Foundation
import Testing

struct WireGateCaseTests {
    /// G6 runs on a signed build, long after a tool's output changes. Its cases name every field they allow, so they must follow.
    /// A write's case checks one outcome, so it answers only for the fields each outcome must hold.
    @Test func theWireGateAllowsEveryFieldAToolReturns() throws {
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../scripts/agent-gates/g6-cases").standardizedFileURL
        let cases = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "json" }
        var checked: Set<String> = []
        for url in cases.sorted(by: { $0.path < $1.path }) {
            let suite = try JSONDecoder().decode(AgentObject.self, from: Data(contentsOf: url))
            guard let name = suite["tool"]?.string, let schema = suite["schema"]?.object else { continue }
            let tool = try #require(AgentCatalogue.tools(at: .three).first { $0.name == name })
            let active = try #require(suite["cases"]?.array).compactMap(\.object)
            let last = active.map { Self.stage($0["max_stage"]) ?? 3 }.max() ?? 3
            let stage = try #require(AgentStage(rawValue: last))
            let allowed = Self.fields(schema, definitions: suite["definitions"]?.object ?? [:])
            let returned = Self.fields(AgentCatalogue.tools(at: stage).first { $0.name == name }?.outputSchema.json(at: stage) ?? [:],
                                       requiredOnly: !Self.reads.contains(name))
            #expect(returned.subtracting(allowed).subtracting(Self.unsent[name] ?? []).sorted() == [], "\(url.lastPathComponent)")
            checked.insert(tool.name)
        }
        #expect(checked.isSuperset(of: Self.reads), "\(checked.sorted())")
    }

    private static let reads: Set<String> = ["status", "list_frames", "get_frame", "view_frame", "review_frames", "list_stocks", "list_presets",
                                             "develop_status"]

    /// What a shared schema allows and the tool leaves out.
    private static let unsent: [String: Set<String>] = ["develop_status": ["outcomes[].reference.revision"]]

    private static func stage(_ value: AgentValue?) -> Int? {
        if case .integer(let stage)? = value { Int(stage) } else { nil }
    }

    /// The path of every field the schema names, through its lists, choices and definitions.
    private static func fields(_ schema: AgentObject, definitions: AgentObject = [:], requiredOnly: Bool = false,
                               at path: String = "") -> Set<String> {
        func inside(_ schema: AgentObject, _ path: String) -> Set<String> {
            fields(schema, definitions: definitions, requiredOnly: requiredOnly, at: path)
        }
        if let name = schema["$ref"]?.string { return inside(definitions[name]?.object ?? [:], path) }
        let required = Set(schema["required"]?.array?.compactMap(\.string) ?? [])
        var found: Set<String> = []
        for (name, child) in schema["properties"]?.object ?? [:] where !requiredOnly || required.contains(name) {
            let place = path.isEmpty ? name : "\(path).\(name)"
            found.insert(place)
            found.formUnion(inside(child.object ?? [:], place))
        }
        let choices = ["anyOf", "oneOf"].flatMap { schema[$0]?.array ?? [] }.map { inside($0.object ?? [:], path) }
        if requiredOnly, let first = choices.first {
            found.formUnion(choices.dropFirst().reduce(first) { $0.intersection($1) })
        } else {
            choices.forEach { found.formUnion($0) }
        }
        if let items = schema["items"]?.object { found.formUnion(inside(items, path + "[]")) }
        return found
    }
}

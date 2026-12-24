@testable import ArgentAgent
import Foundation
import Testing

struct ProtocolReplayTests {
    @Test func wireIDsRetainTheirTypeAndStringBytes() throws {
        let ids = ["1", "\"1\"", "9223372036854775807", "\"é\"", "\"e\\u0301\""]
        let decoded = try ids.map { id in
            let bytes = Data(#"{"jsonrpc":"2.0","method":"ping","id":\#(id)}"#.utf8)
            guard case .message(let message) = MCPMessage.decode(bytes) else {
                Issue.record("Rejected request ID \(id)")
                return try #require(nil as MCPID?)
            }
            return try #require(message.id)
        }
        #expect(Set(decoded).count == ids.count)
        #expect(decoded[2].json == .integer(Int64.max))
    }
}

extension ProtocolReplayTests {
    @Test(arguments: MCPEra.allCases)
    func fixtureExampleRepliesFitToolSchema(_ era: MCPEra) async throws {
        let tool = ToolDescriptor("fixture_example", stage: .one, description: "Exercise fixture outputs.", readOnly: true,
                                  inputSchema: Self.exampleInput, outputSchema: Self.exampleOutput,
                                  example: Self.example)
        try await checkFixtureExamples([tool], at: .one, era: era, transcript: "fixture-example-\(era.rawValue).log")
    }

    @Test func fixtureExamplesRejectMissingOrInvalidValues() {
        let wrongType = ToolField(ToolSchema(["type": .string("boolean")]), stage: .one, required: true)
        let cases = [
            (ToolDescriptor("input_required", stage: .one, description: "", readOnly: true, inputSchema: Self.exampleInput),
             "missing G1 example at arguments.reference"),
            (ToolDescriptor("output_required", stage: .one, description: "", readOnly: true, outputSchema: Self.exampleOutput),
             "missing G1 example at result.revision"),
            (ToolDescriptor("invalid_input", stage: .one, description: "", readOnly: true,
                            inputSchema: .object(["reference": wrongType]), example: Self.example),
             "invalid G1 example at arguments.reference"),
            (ToolDescriptor("invalid_output", stage: .one, description: "", readOnly: true,
                            inputSchema: Self.exampleInput, outputSchema: .object(["revision": wrongType]),
                            example: Self.example),
             "invalid G1 example at result.revision"),
        ]
        for (tool, diagnostic) in cases {
            do {
                _ = try MCPValidation.fixtureExample(for: tool, at: .one)
                Issue.record("Accepted \(tool.name)")
            } catch {
                #expect(error.localizedDescription == "\(tool.name): \(diagnostic)")
            }
        }
    }

    @Test(arguments: MCPEra.allCases)
    func catalogueExamplesFitTheWire(_ era: MCPEra) async throws {
        let stage = AgentCatalogue.activeStage
        try await checkFixtureExamples(AgentCatalogue.tools(at: stage), at: stage, era: era,
                                       transcript: "examples-stage-\(stage.rawValue)-\(era.rawValue).log")
    }

    private static let exampleInput: ToolSchema = .object([
        "reference": ToolField(ToolSchema(["type": .string("string")]), stage: .one, required: true),
    ])
    private static let exampleOutput: ToolSchema = .object([
        "revision": ToolField(ToolSchema(["type": .string("integer")]), stage: .one, required: true),
    ])
    private static let example = ToolExample(arguments: ["reference": .string("synthetic-reference")],
                                             result: ["revision": .integer(7)])

    private func checkFixtureExamples(_ tools: [ToolDescriptor], at stage: AgentStage,
                                      era: MCPEra, transcript: String) async throws {
        let fixtures = try tools.map { tool in (tool, try MCPValidation.fixtureExample(for: tool, at: stage)) }
        let results = Dictionary(uniqueKeysWithValues: fixtures.map { tool, example in (tool.name, example.result) })
        let server = MCPServer(backend: ExampleReplayBackend(results: results), version: "1.0", stage: stage, tools: tools)
        let schema = try ReleasedMCPSchema(era)
        try await withWire(server) { wire in
            try await wire.initialize(era, schema: schema)
            for (index, fixture) in fixtures.enumerated() {
                let (tool, example) = fixture
                let id = AgentValue.integer(Int64(index + 1))
                try await wire.send(["method": .string("tools/call"), "id": id, "params": .object([
                    "name": .string(tool.name), "arguments": .object(example.arguments), "_meta": .string("$modern"),
                ])], era: era)
                let response = try await wire.response()
                try schema.check(response, as: "CallToolResult", outputSchema: tool.outputSchema.json(at: stage))
                let result = try #require(response["result"]?.object)
                #expect(response["id"] == id)
                #expect(result["isError"] == .bool(false), "\(tool.name)")
                #expect(result["structuredContent"] == .object(example.result), "\(tool.name)")
            }
            try await wire.save(transcript)
        }
    }

    @Test(arguments: MCPEra.allCases)
    func recordedExchanges(_ era: MCPEra) async throws {
        let outputSchema = ReplayBackend.tool.outputSchema.json(at: .one)
        if era == .modern, let evidence = ProcessInfo.processInfo.environment["ARGENT_G1_EVIDENCE"] {
            let receipt = URL(fileURLWithPath: evidence).appending(path: "replay-output-schema.json")
            try JSONEncoder().encode(outputSchema).write(to: receipt, options: .atomic)
        }
        let cases = try FileManager.default.contentsOfDirectory(at: replayDirectory, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "json" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
        #expect(cases.count >= 9)
        for url in cases {
            let exchange = try JSONDecoder().decode(Exchange.self, from: Data(contentsOf: url))
            guard exchange.eras?.contains(era.rawValue) ?? true else { continue }
            let name = url.deletingPathExtension().lastPathComponent
            let schema = try ReleasedMCPSchema(era)
            let server = MCPServer(backend: ReplayBackend(), version: "1.0", stage: .one,
                                   tools: [ReplayBackend.tool], instructions: "A fixture guide.")
            try await withWire(server, socket: exchange.socket ?? false) { wire in
                if exchange.handshake ?? true { try await wire.initialize(era, schema: schema) }
                for step in exchange.steps {
                    if let raw = step.raw { try await wire.send(raw) }
                    if let oversized = step.oversized { try await wire.send(String(repeating: "x", count: oversized)) }
                    if let request = step.send { try await wire.send(request, era: era) }
                    if let expected = step.expect {
                        let response = try await wire.response()
                        let replySchema = try step.replyEra.map { try ReleasedMCPSchema(#require(MCPEra(rawValue: $0))) }
                        try (replySchema ?? schema).check(response, as: step.schema, outputSchema: outputSchema)
                        #expect(response.isSuperset(of: resolve(expected, era: era)),
                                "\(name) \(era.rawValue): \(response)")
                        if let imageCount = step.imageCount {
                            let blocks = try #require(response["result"]?.object?["content"]?.array)
                            #expect(blocks.filter { $0.object?["type"] == .string("image") }.count == imageCount)
                        }
                    }
                    if let quiet = step.quietMs {
                        #expect(try await wire.read(timeout: .milliseconds(quiet)) == .timeout)
                    }
                    if step.close == true {
                        try await wire.closeInput()
                    }
                    if step.close == true || step.eof == true {
                        #expect(try await wire.read() == .eof)
                    }
                }
                try await wire.save("\(name)-\(era.rawValue).log")
            }
        }
    }

    /// A host sends the calls of one message together, which can be a look at each frame of a long run.
    @Test func callsBeyondFourWaitTheirTurn() async throws {
        let backend = HeldBackend()
        try await withWire(MCPServer(backend: backend, version: "1.0", stage: .one, tools: [ReplayBackend.tool])) { wire in
            try await wire.sendBatch((1...14).map { call(id: $0, mode: "read") }, era: .modern)
            try await backend.waitForStarts(4)
            #expect(try await wire.read(timeout: .milliseconds(50)) == .timeout)
            for id in 1...14 as ClosedRange<Int64> {
                await backend.finish(id)
                let response = try await wire.response()
                #expect(response["id"] == .integer(id) && response["result"]?.object?["isError"] == .bool(false))
                try await backend.waitForStarts(min(14, 4 + Int(id)))
            }
            let started = await backend.started
            #expect(Set(started.prefix(4)) == Set(1...4) && Array(started.dropFirst(4)) == Array(5...14))
            #expect(await backend.mostAtOnce == 4)
        }
    }

    @Test func aWaitingCallGivenUpIsNeverStarted() async throws {
        let backend = HeldBackend()
        try await withWire(MCPServer(backend: backend, version: "1.0", stage: .one, tools: [ReplayBackend.tool])) { wire in
            try await wire.sendBatch((1...7).map { call(id: $0, mode: "read") }, era: .modern)
            try await backend.waitForStarts(4)
            try await wire.send(["method": .string("notifications/cancelled"), "params": .object(["requestId": .integer(5)])], era: .modern)
            // Lines are taken in order, so a reply to the next one shows that the cancellation was.
            try await wire.send(["method": .string("tools/list"), "id": .integer(100), "params": .object(["_meta": .string("$modern")])], era: .modern)
            #expect(try await wire.response()["id"] == .integer(100))
            for id in [1, 2, 3, 4, 6, 7] as [Int64] {
                await backend.finish(id)
                #expect(try await wire.response()["id"] == .integer(id))
            }
            #expect(await !backend.started.contains(5))

            // A call started before is given up too, and its place goes to the next in line.
            try await wire.sendBatch((21...26).map { call(id: $0, mode: "read") }, era: .modern)
            try await backend.waitForStarts(10)
            try await wire.send(["method": .string("notifications/cancelled"), "params": .object(["requestId": .integer(21)])], era: .modern)
            try await backend.waitForStarts(11)
            #expect(await backend.started.last == 25)
            try await wire.closeInput()
            #expect(try await wire.read() == .eof)
            #expect(await backend.started.last == 25, "a call still waiting when the host leaves is not started")
        }
    }

    @Test func moreCallsThanCanWaitReportAppBusy() async throws {
        let backend = HeldBackend()
        try await withWire(MCPServer(backend: backend, version: "1.0", stage: .one, tools: [ReplayBackend.tool])) { wire in
            try await wire.sendBatch((1...65).map { call(id: $0, mode: "read") }, era: .modern)
            let response = try await wire.response()
            #expect(response["id"] == .integer(65))
            let result = try #require(response["result"]?.object)
            #expect(result["isError"] == .bool(true))
            #expect(result["structuredContent"]?.object?["code"] == .string("app_busy"))
        }
    }

    /// The list leaves both tools' rules out, so a call that breaks one is told it in words.
    @Test func aCallWhoseFieldsDoNotGoTogetherIsToldWhichDo() async throws {
        let frame = try #require(AgentCatalogue.addMask.example?.arguments["reference"]), point = AgentValue.object(["x": .number(0.5), "y": .number(0.2)])
        let light = AgentValue.object(["exposure": .number(0.2)]), look = AgentValue.object(["grain": .string("off")])
        let calls: [(String, AgentObject)] = [
            ("adjust_frames", ["light": light]), ("adjust_frames", ["reference": frame]), ("adjust_frames", ["reference": frame, "look": look]),
            ("adjust_frames", ["references": .array([frame])]), ("adjust_frames", ["reference": frame, "light_offset": light]),
            ("adjust_frames", ["references": .array([frame]), "edits": .array([.object(["reference": frame, "light": light])])]),
            ("add_mask", ["reference": frame, "kind": .string("linear"), "full": point]), ("add_mask", ["reference": frame, "kind": .string("linear")]),
            ("add_mask", ["reference": frame, "kind": .string("radial"), "full": point, "zero": point]), ("add_mask", ["reference": frame]),
        ]
        try await withWire(MCPServer(backend: ReplayBackend(), version: "1.0", stage: .three)) { wire in
            func refusal(_ name: String, _ arguments: AgentObject) async throws -> AgentObject {
                try await wire.send(["method": .string("tools/call"), "id": .integer(1), "params": .object([
                    "name": .string(name), "arguments": .object(arguments), "_meta": .string("$modern"),
                ])], era: .modern)
                return try #require(await wire.response()["result"]?.object?["structuredContent"]?.object)
            }
            for (name, arguments) in calls {
                let rule = try #require(AgentCatalogue.tools(at: .three).first { $0.name == name }?.rule)
                let fields = try await refusal(name, arguments)
                #expect(fields == ["code": .string("invalid_arguments"), "field": .string("arguments"), "next": .string(rule)], "\(arguments.keys.sorted())")
            }
            // The listed schema shows a field that this kind of mask does not take, so naming it alone would say nothing.
            let kinds: [(String, AgentObject)] = [("feather", ["kind": .string("linear"), "full": point, "zero": point, "feather": .integer(20)]),
                                                  ("full", ["kind": .string("sky"), "full": point])]
            for (field, arguments) in kinds {
                let fields = try await refusal("add_mask", arguments.merging(["reference": frame]) { _, new in new })
                #expect(fields["field"] == .string("arguments.\(field)"))
                #expect(fields["next"] == AgentCatalogue.addMask.rule.map(AgentValue.string))
            }
            let unknown: [(String, AgentObject)] = [("light.brightness", ["reference": frame, "light": .object(["brightness": .integer(1)])]),
                                                    ("sharpness", ["references": .array([frame]), "light": light, "sharpness": .integer(3)])]
            for (field, arguments) in unknown {
                let fields = try await refusal("adjust_frames", arguments)
                #expect(fields["field"] == .string("arguments.\(field)"))
                #expect(fields["next"] == .string("Use the fields and types in the tool's input schema."))
            }
        }
    }

    /// Four pictures that nobody reads for a while are more than the pipe takes. The bridge holds them all and starts no other call.
    @Test func aHostThatReadsLateGetsEveryPicture() async throws {
        let backend = ReplayBackend()
        try await withWire(MCPServer(backend: backend, version: "1.0", stage: .one, tools: [ReplayBackend.tool])) { wire in
            try await wire.sendBatch((1...10).map { call(id: $0, mode: "bulk") }, era: .modern)
            try await backend.waitForAdmissions(4)
            try await Task.sleep(for: .milliseconds(200))
            #expect(await backend.admissions == 4)
            var ids: Set<Int64> = []
            for _ in 1...10 {
                let response = try await wire.response()
                #expect(response["result"]?.object?["isError"] == .bool(false))
                if case .integer(let id)? = response["id"] { ids.insert(id) }
            }
            #expect(ids == Set(1...10))
        }
    }

    @Test(arguments: MCPEra.allCases)
    func cataloguesMatchTheStage(_ era: MCPEra) async throws {
        let schema = try ReleasedMCPSchema(era)
        for stage in AgentStage.allCases {
            let server = MCPServer(backend: ReplayBackend(), version: "1.0", stage: stage)
            try await withWire(server) { wire in
                try await wire.initialize(era, schema: schema)
                try await wire.send(["method": .string("tools/list"), "id": .integer(5), "params": .object([
                    "_meta": .string("$modern"),
                ])], era: era)
                let response = try await wire.response()
                try schema.check(response, as: "ListToolsResult")
                let result = try #require(response["result"]?.object)
                let expected = AgentCatalogue.tools(at: stage).map { tool in
                    AgentValue.object(["name": .string(tool.name), "description": .string(tool.description),
                                       "inputSchema": .object(tool.inputSchema.listedJSON(at: stage)),
                                       "annotations": .object(tool.annotations)])
                }
                #expect(result["tools"] == .array(expected))
                #expect(result["nextCursor"] == nil)
                #expect(result["ttlMs"] == (era == .modern ? .integer(0) : nil))
                #expect(result["cacheScope"] == (era == .modern ? .string("private") : nil))
                try await wire.save("catalogue-stage-\(stage.rawValue)-\(era.rawValue).log")
            }
        }
    }

    @Test(arguments: [false, true])
    func backpressureKeepsFramesWholeAndDropsCancelledReplies(_ socket: Bool) async throws {
        let backend = ReplayBackend()
        let server = MCPServer(backend: backend, version: "1.0", stage: .one, tools: [ReplayBackend.tool])
        let schema = try ReleasedMCPSchema(.modern)
        try await withWire(server, socket: socket) { wire in
            try await wire.send(call(id: 1, mode: "bulk"), era: .modern)
            try await wire.waitForReadable()
            try await wire.send(call(id: 2, mode: "before", token: "held"), era: .modern)
            try await backend.waitForAdmissions(2)
            try await wire.send(["method": .string("notifications/cancelled"), "params": .object([
                "requestId": .integer(2),
            ])], era: .modern)
            try await wire.send(call(id: 3, mode: "read"), era: .modern)
            try await backend.waitForAdmissions(3)
            let bulk = try await wire.response()
            try schema.check(bulk, as: "CallToolResult", outputSchema: ReplayBackend.tool.outputSchema.json(at: .one))
            #expect(bulk["id"] == .integer(1))
            let image = try #require(bulk["result"]?.object?["content"]?.array?.first?.object?["data"]?.string)
            #expect(Data(base64Encoded: image)?.count == 600_000)
            let next = try await wire.response()
            try schema.check(next, as: "CallToolResult", outputSchema: ReplayBackend.tool.outputSchema.json(at: .one))
            #expect(next["id"] == .integer(3))
            try await wire.closeInput()
            #expect(try await wire.read() == .eof)
        }
    }

    private func call(id: Int64, mode: String, token: String? = nil) -> AgentObject {
        var meta = modernMeta.object ?? [:]
        meta["progressToken"] = token.map(AgentValue.string)
        return ["method": .string("tools/call"), "id": .integer(id), "params": .object([
            "name": .string("fixture"), "arguments": .object(["mode": .string(mode), "items": .array([.integer(id)])]), "_meta": .object(meta),
        ])]
    }
}

private struct Exchange: Decodable {
    let eras: [String]?
    let handshake: Bool?
    let socket: Bool?
    let steps: [Step]

    struct Step: Decodable {
        let send: AgentObject?
        let raw: String?
        let oversized: Int?
        let expect: AgentObject?
        let schema: String?
        let imageCount: Int?
        let replyEra: String?
        let quietMs: Int?
        let close: Bool?
        let eof: Bool?
    }
}

let replayDirectory = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appending(path: "Replay")

private let modernMeta: AgentValue = .object([
    "io.modelcontextprotocol/protocolVersion": .string("2026-07-28"),
    "io.modelcontextprotocol/clientCapabilities": .object([:]),
])

private func resolve(_ object: AgentObject, era: MCPEra) -> AgentObject {
    object.compactMapValues { value in
        switch value {
        case .string("$modern"): era == .modern ? modernMeta : nil
        case .string("$revision"): .string(era.rawValue)
        case .object(let object): .object(resolve(object, era: era))
        default: value
        }
    }
}

private extension AgentObject {
    func isSuperset(of expected: AgentObject) -> Bool {
        expected.allSatisfy { key, value in
            if let object = value.object { return self[key]?.object?.isSuperset(of: object) == true }
            return self[key] == value
        }
    }
}

private struct ExampleReplayBackend: AgentBackend {
    let results: [String: AgentObject]

    func call(_ call: AgentCall, clientName: String?,
              progress: @escaping @Sendable (Double, Double?) async -> Void) async -> AgentToolResult {
        AgentToolResult(fields: results[call.tool] ?? [:])
    }
}

/// Holds each call until it is let go, and keeps the order the calls started in.
private actor HeldBackend: AgentBackend {
    private(set) var started: [Int64] = []
    private(set) var mostAtOnce = 0
    private var held: [Int64: CheckedContinuation<Void, Never>] = [:]

    func call(_ call: AgentCall, clientName: String?,
              progress: @escaping @Sendable (Double, Double?) async -> Void) async -> AgentToolResult {
        guard case .integer(let id)? = call.arguments["items"]?.array?.first else { return AgentToolResult(code: .internalError) }
        started.append(id)
        await withTaskCancellationHandler {
            await withCheckedContinuation {
                held[id] = $0
                mostAtOnce = max(mostAtOnce, held.count)
            }
        } onCancel: {
            Task { await self.finish(id) }
        }
        return AgentToolResult()
    }

    func finish(_ id: Int64) { held.removeValue(forKey: id)?.resume() }

    func waitForStarts(_ count: Int) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while started.count < count {
            if ContinuousClock.now >= deadline { throw ReplayWire.Failure.io }
            try await Task.sleep(for: .milliseconds(5))
        }
    }
}

private actor ReplayBackend: AgentBackend {
    static let tool: ToolDescriptor = {
        let count = ToolField(ToolSchema(["type": .string("integer")]), stage: .one, required: true)
        let client = ToolField(ToolSchema(["type": .array([.string("string"), .string("null")])]),
                               stage: .one, required: true)
        return ToolDescriptor("fixture", stage: .one, description: "Exercise an MCP call.", readOnly: false,
                                     inputSchema: .object([
                                         "mode": ToolField(ToolSchema(["enum": .array([
                                             "read", "before", "after", "progress", "picture", "bulk", "large", "large_text", "outdated",
                                             "saved_adjustments_unreadable", "adjustment_unavailable",
                                         ].map(AgentValue.string))]), stage: .one),
                                         "items": ToolField(ToolSchema([
                                             "type": .string("array"), "minItems": .integer(1), "maxItems": .integer(2),
                                         ], subschemas: ["items": ToolSchema(["type": .string("integer")])]), stage: .one),
                                         "value": ToolField(ToolSchema(["type": .string("integer"),
                                                                        "minimum": .integer(0), "maximum": .integer(3)]),
                                                            stage: .one),
                                     ]),
                                     outputSchema: .object(["admissions": count, "client": client, "writes": count]))
    }()
    private var writes: Int64 = 0
    private(set) var admissions: Int64 = 0

    func waitForAdmissions(_ count: Int64) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while admissions < count {
            if ContinuousClock.now >= deadline { throw ReplayWire.Failure.io }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    func call(_ call: AgentCall, clientName: String?,
              progress: @escaping @Sendable (Double, Double?) async -> Void) async -> AgentToolResult {
        admissions += 1
        var pictures: [Data] = []
        switch call.arguments["mode"]?.string {
        case "before", "after":
            if call.arguments["mode"] == .string("after") { writes += 1 }
            await progress(1, 2)
            do {
                try await Task.sleep(for: .seconds(2))
                if call.arguments["mode"] == .string("before") { writes += 1 }
            } catch {}
            await progress(2, 2)
        case "progress":
            await progress(1, 2)
            try? await Task.sleep(for: .milliseconds(65))
            await progress(0, 2)
            await progress(2, 2)
        case "picture":
            pictures = [Data([0xff, 0xd8, 0xff, 0xd9])]
        case "bulk":
            pictures = [Data(count: 600_000)]
        case "large":
            pictures = [Data(count: 2 * 1024 * 1024 + 1)]
        case "large_text":
            return AgentToolResult(fields: ["client": .string(String(repeating: "a", count: 256 * 1024))])
        case "outdated":
            return AgentToolResult(fields: ["next": .string("Reconnect Argent.")], code: .bridgeOutdated)
        case "saved_adjustments_unreadable":
            return AgentToolResult(fields: [
                "reason": .string("saved_adjustments_unreadable"),
                "next": .string("This frame’s saved adjustments could not be read. An agent cannot repair them. Leave this frame out and tell the person which frame it is."),
                "reference": .object([
                    "opening_id": .string("11111111-1111-4111-8111-111111111111"),
                    "frame_id": .string("22222222-2222-4222-8222-222222222222"),
                ]),
            ], code: .notReady)
        case "adjustment_unavailable":
            let url = replayDirectory.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
                .appending(path: "scripts/agent-gates/g6-cases/fixtures/set-roll-look-neutral-refusal.json")
            guard let data = try? Data(contentsOf: url),
                  var fields = try? JSONDecoder().decode(AgentObject.self, from: data)
            else { return AgentToolResult(fields: [:], code: .internalError) }
            fields.removeValue(forKey: "code")
            return AgentToolResult(fields: fields, code: .notReady)
        default:
            break
        }
        return AgentToolResult(fields: ["writes": .integer(writes), "admissions": .integer(admissions),
                                        "client": clientName.map(AgentValue.string) ?? .null], pictures: pictures)
    }
}

private func withWire(_ server: MCPServer, socket: Bool = false,
                      _ body: (ReplayWire) async throws -> Void) async throws {
    let input: FileHandle
    let output: FileHandle
    let wire: ReplayWire
    if socket {
        var fds: [Int32] = [0, 0]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 else { throw ReplayWire.Failure.io }
        input = FileHandle(fileDescriptor: fds[0], closeOnDealloc: true)
        output = input
        let peer = FileHandle(fileDescriptor: fds[1], closeOnDealloc: true)
        wire = ReplayWire(writer: peer, reader: peer, socket: true)
    } else {
        let requests = Pipe()
        let replies = Pipe()
        input = requests.fileHandleForReading
        output = replies.fileHandleForWriting
        wire = ReplayWire(writer: requests.fileHandleForWriting, reader: replies.fileHandleForReading, socket: false)
    }
    let runner = Task {
        defer {
            try? output.close()
            if input != output { try? input.close() }
        }
        try await server.run(input: input, output: output)
    }
    do {
        try await body(wire)
        try await wire.closeInput()
        try await runner.value
    } catch {
        try? await wire.closeInput()
        runner.cancel()
        _ = await runner.result
        throw error
    }
}

private actor ReplayWire {
    enum Read: Equatable {
        case line(Data)
        case timeout
        case eof
    }

    enum Failure: Error { case io, expectedReply(Read) }

    private let writer: FileHandle
    private let reader: FileHandle
    private let socket: Bool
    private var buffer = Data()
    private var transcript: [String] = []
    private var inputClosed = false

    init(writer: FileHandle, reader: FileHandle, socket: Bool) {
        self.writer = writer
        self.reader = reader
        self.socket = socket
    }

    func initialize(_ era: MCPEra, schema: ReleasedMCPSchema) async throws {
        guard era != .modern else { return }
        try send(["method": .string("initialize"), "id": .integer(0), "params": .object([
            "protocolVersion": .string(era.rawValue), "capabilities": .object([:]),
            "clientInfo": .object(["name": .string("Replay"), "version": .string("1")]),
        ])], era: era)
        let response = try await response()
        try schema.check(response, as: "InitializeResult")
        #expect(response["result"]?.object?["protocolVersion"] == .string(era.rawValue))
        try send(["method": .string("notifications/initialized")], era: era)
    }

    func send(_ request: AgentObject, era: MCPEra) throws {
        try sendBatch([request], era: era)
    }

    func sendBatch(_ requests: [AgentObject], era: MCPEra) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let lines = try requests.map { request in
            var request = resolve(request, era: era)
            request["jsonrpc"] = .string("2.0")
            return String(decoding: try encoder.encode(request), as: UTF8.self)
        }
        try send(lines.joined(separator: "\n"))
    }

    func send(_ raw: String) throws {
        transcript.append(raw.utf8.count > 262_144 ? "> [\(raw.utf8.count)-byte request]" : "> \(raw)")
        try writer.write(contentsOf: Data((raw + "\n").utf8))
    }

    func closeInput() throws {
        if inputClosed { return }
        inputClosed = true
        if socket {
            guard shutdown(writer.fileDescriptor, SHUT_WR) == 0 || errno == ENOTCONN else { throw Failure.io }
        } else {
            try writer.close()
        }
        transcript.append("> [EOF]")
    }

    func response() async throws -> AgentObject {
        let read = try await read()
        guard case .line(let bytes) = read else { throw Failure.expectedReply(read) }
        transcript.append("< " + String(decoding: bytes, as: UTF8.self))
        return try JSONDecoder().decode(AgentObject.self, from: bytes)
    }

    func waitForReadable() async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        var descriptor = pollfd(fd: reader.fileDescriptor, events: Int16(POLLIN), revents: 0)
        while poll(&descriptor, 1, 0) == 0 {
            if ContinuousClock.now >= deadline { throw Failure.io }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    func read(timeout: Duration = .seconds(3)) async throws -> Read {
        let deadline = ContinuousClock.now + timeout
        while true {
            if let newline = buffer.firstIndex(of: 0x0a) {
                let data = Data(buffer[..<newline])
                buffer.removeSubrange(...newline)
                return .line(data)
            }
            let remaining = (deadline - ContinuousClock.now).components
            let ms = remaining.seconds * 1000 + remaining.attoseconds / 1_000_000_000_000_000
            if ms <= 0 { return .timeout }
            let fd = reader.fileDescriptor
            let bytes = try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global().async {
                    continuation.resume(with: Result { try Self.read(fd, timeout: Int32(ms)) })
                }
            }
            guard let bytes else { return .timeout }
            if bytes.isEmpty { return .eof }
            buffer.append(bytes)
        }
    }

    private static func read(_ fd: Int32, timeout: Int32) throws -> Data? {
        var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        let ready = poll(&descriptor, 1, timeout)
        if ready == 0 { return nil }
        guard ready > 0 else { throw Failure.io }
        var buffer = Data(count: 16_384)
        let bytes = buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
        guard bytes >= 0 else { throw Failure.io }
        buffer.count = bytes
        return buffer
    }

    func save(_ name: String) throws {
        guard let evidence = ProcessInfo.processInfo.environment["ARGENT_G1_EVIDENCE"] else { return }
        try (transcript.joined(separator: "\n") + "\n").write(
            to: URL(fileURLWithPath: evidence).appending(path: name), atomically: true, encoding: .utf8
        )
    }
}

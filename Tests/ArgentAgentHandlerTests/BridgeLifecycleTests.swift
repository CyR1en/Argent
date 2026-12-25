import ArgentAgent
@testable import ArgentApp
import ArgentTestSupport
import Darwin
import Dispatch
import Foundation
import Synchronization
import Testing

@Suite(.timeLimit(.minutes(1)))
struct BridgeLifecycleTests {
    @Test func listingDoesNotReachTheAppAndOffOnlyKnocks() async throws {
        let area = try Area()
        defer { area.remove() }
        let launches = Mutex(0)
        let knocks = Mutex(0)
        let bridge = area.bridge(launch: {
            launches.withLock { $0 += 1 }
            return true
        }, knock: { knocks.withLock { $0 += 1 } })
        let host = Host(bridge)
        defer { host.closeInput() }

        try host.send("tools/list", id: 1)
        let list = try await host.receive()
        if case .array(let tools) = list?["result"]?["tools"] {
            #expect(tools.compactMap { $0["name"] } == AgentCatalogue.tools(at: .one).map { .string($0.name) })
        } else { Issue.record("Expected the shipped tool list.") }
        #expect(launches.withLock { $0 } == 0)
        #expect(knocks.withLock { $0 } == 0)

        try host.send("tools/call", id: 2, params: ["name": .string("status")])
        let off = try await host.receive()
        #expect(off?["result"]?["structuredContent"]?["code"] == .string("agents_off"))
        #expect(launches.withLock { $0 } == 0)
        #expect(knocks.withLock { $0 } == 1)
        host.closeInput()
        try await host.server.value
    }

    @Test func theFirstCallLaunchesAndLaterCallsUseTheSameConnection() async throws {
        let area = try Area(enabled: true)
        defer { area.remove() }
        let launches = AsyncStream<ChannelListener>.makeStream()
        let count = Mutex(0)
        let bridge = area.bridge(launch: {
            count.withLock { $0 += 1 }
            launches.continuation.yield(try ChannelListener(path: area.path))
            return true
        })
        var started = launches.stream.makeAsyncIterator()

        let first = AgentCall(tool: "status")
        let waiting = Task { await bridge.call(first, clientName: "Fixture host", progress: { _, _ in }) }
        let app = try #require(await started.next())
        defer { app.close() }
        let peer = try await app.accept()
        defer { peer.close() }
        #expect(try await ChannelBootstrap.server(on: peer, stamp: area.stamp) == "Fixture host")
        #expect(try await peer.receive()?.message == .call(first))
        try await peer.send(ChannelPacket(replyTo: first.id, result: AgentToolResult(code: .waitingForPerson)))
        #expect(await waiting.value.code == .waitingForPerson)

        let second = AgentCall(tool: "status")
        let allowed = Task { await bridge.call(second, clientName: nil, progress: { _, _ in }) }
        #expect(try await peer.receive()?.message == .call(second))
        let picture = Data([0xff, 0xd8, 0xff, 0xd9])
        try await peer.send(ChannelPacket(replyTo: second.id, result: AgentToolResult(pictures: [picture])))
        #expect(await allowed.value.pictures == [picture])
        #expect(count.withLock { $0 } == 1)
        await bridge.close()
    }

    @Test func startupTimesOutAndRereadsTheSwitchWhileWaiting() async throws {
        let area = try Area(enabled: true)
        defer { area.remove() }
        let count = Mutex(0)
        let timed = area.bridge(timeout: .milliseconds(150), launch: {
            count.withLock { $0 += 1 }
            return true
        })
        let unreachable = await timed.call(AgentCall(tool: "status"), clientName: nil, progress: { _, _ in })
        #expect(unreachable.code == .appUnreachable)
        #expect(count.withLock { $0 } == 1)

        let knocks = Mutex(0)
        let switched = area.bridge(launch: {
            try area.switchFile.setEnabled(false)
            return true
        }, knock: { knocks.withLock { $0 += 1 } })
        let off = await switched.call(AgentCall(tool: "status"), clientName: nil, progress: { _, _ in })
        #expect(off.code == .agentsOff)
        #expect(knocks.withLock { $0 } == 1)
    }

    @Test func anOutdatedBridgeRepliesAndClosesWithoutWaitingForStdin() async throws {
        let area = try Area(enabled: true)
        defer { area.remove() }
        let app = try ChannelListener(path: area.path)
        defer { app.close() }
        let host = Host(area.bridge())
        defer { host.closeInput() }
        try host.send("tools/call", id: 1, params: ["name": .string("status")])

        let peer = try await app.accept()
        defer { peer.close() }
        await #expect(throws: AgentCode.bridgeOutdated) {
            _ = try await ChannelBootstrap.server(on: peer, stamp: BuildStamp("a newer build"))
        }
        let answer = try await host.receive()
        #expect(answer?["result"]?["structuredContent"]?["code"] == .string("bridge_outdated"))
        if case .string(let next) = answer?["result"]?["structuredContent"]?["next"] {
            #expect(next.contains("Reconnect Argent in the host"))
        } else { Issue.record("The outdated error must tell the person to reconnect.") }
        try await host.server.value
    }

    @Test func lostAppLeavesTheOutcomeUnknownAndASecondCallLaunchesAgain() async throws {
        let area = try Area(enabled: true)
        defer { area.remove() }
        let app = try ChannelListener(path: area.path)
        defer { app.close() }
        let launches = AsyncStream<ChannelListener>.makeStream()
        let bridge = area.bridge(launch: {
            launches.continuation.yield(try ChannelListener(path: area.path))
            return true
        })

        let first = AgentCall(tool: "status")
        let lost = Task { await bridge.call(first, clientName: nil, progress: { _, _ in }) }
        let oldPeer = try await area.accept(on: app)
        #expect(try await oldPeer.receive()?.message == .call(first))
        app.close()
        oldPeer.close()
        let failure = await lost.value
        #expect(failure.code == .appUnreachable)
        if case .string(let next) = failure.fields["next"] {
            #expect(next.contains("outcome is unknown"))
        } else { Issue.record("A lost call must report its unknown outcome.") }

        let second = AgentCall(tool: "status")
        let renewed = Task { await bridge.call(second, clientName: nil, progress: { _, _ in }) }
        var started = launches.stream.makeAsyncIterator()
        let nextApp = try #require(await started.next())
        defer { nextApp.close() }
        let peer = try await area.accept(on: nextApp)
        defer { peer.close() }
        #expect(try await peer.receive()?.message == .call(second))
        try await peer.send(ChannelPacket(replyTo: second.id, result: AgentToolResult(code: .waitingForPerson)))
        #expect(await renewed.value.code == .waitingForPerson)
        await bridge.close()
    }

    @Test func cancellationReachesTheAppAndDoesNotCancelAnotherCall() async throws {
        let area = try Area(enabled: true)
        defer { area.remove() }
        let app = try ChannelListener(path: area.path)
        defer { app.close() }
        let host = Host(area.bridge())
        defer { host.closeInput() }
        try host.send("tools/call", id: 1, params: ["name": .string("status")], progressToken: 7)
        let peer = try await area.accept(on: app)
        defer { peer.close() }
        let first = try await peer.receive()
        guard case .call(let cancelled) = first?.message else {
            Issue.record("Expected the first MCP call to reach the socket.")
            return
        }
        try await peer.send(.progress(id: cancelled.id, completed: 1, total: 2))
        let progress = try await host.receive()
        #expect(progress?["method"] == .string("notifications/progress"))
        #expect(progress?["params"]?["progressToken"] == .integer(7))
        try host.send("tools/call", id: 2, params: ["name": .string("status")])
        let second = try await peer.receive()
        guard case .call(let continued) = second?.message else {
            Issue.record("Expected a second call on the same socket.")
            return
        }
        try host.send("notifications/cancelled", params: ["requestId": .integer(1)])
        #expect(try await peer.receive()?.message == .cancel(id: cancelled.id))
        try await peer.send(.progress(id: cancelled.id, completed: 2, total: 2))
        try await peer.send(ChannelPacket(replyTo: cancelled.id, result: AgentToolResult()))
        try await peer.send(ChannelPacket(replyTo: continued.id, result: AgentToolResult()))
        #expect(try await host.receive()?["id"] == .integer(2))
        host.closeInput()
        try await host.server.value
        #expect(try await peer.receive() == nil)
    }

    @Test func aWaitingCallReachesTheAppAfterTheCancelThatFreedItsPlace() async throws {
        let area = try Area(enabled: true)
        defer { area.remove() }
        let app = try ChannelListener(path: area.path)
        defer { app.close() }
        let host = Host(area.bridge())
        defer { host.closeInput() }

        let status: AgentObject = ["name": .string("status")]
        try host.send("tools/call", id: 1, params: status)
        let peer = try await area.accept(on: app)
        defer { peer.close() }
        let cancelled = try await receiveCall(on: peer, waitingFor: "held call 1")
        for id in 2...4 {
            try host.send("tools/call", id: Int64(id), params: status)
            _ = try await receiveCall(on: peer, waitingFor: "held call \(id)")
        }
        try host.send("tools/call", id: 5, params: status)
        try await Task.sleep(for: .milliseconds(50))
        try host.send("notifications/cancelled", params: ["requestId": .integer(1)])
        let packet = try await receivePacket(on: peer, waitingFor: "cancellation")
        try #require(packet?.message == .cancel(id: cancelled.id))
        let fifth = try await receiveCall(on: peer, waitingFor: "waiting call")
        try await peer.send(ChannelPacket(replyTo: fifth.id, result: AgentToolResult()))
        let answer = try await host.receive()
        #expect(answer?["id"] == .integer(5) && answer?["result"]?["isError"] == .bool(false))
        host.closeInput()
        try await host.server.value
    }

    @Test(arguments: [AgentCode.appUnreachable, .agentsOff, .rollChanged])
    func callsThatWaitAsAccessEndsNeitherStartArgentNorKnock(reason: AgentCode) async throws {
        let area = try Area(enabled: true)
        defer { area.remove() }
        let app = try ChannelListener(path: area.path)
        defer { app.close() }
        let launches = Mutex(0), knocks = Mutex(0)
        let host = Host(area.bridge(timeout: .milliseconds(150), launch: {
            launches.withLock { $0 += 1 }
            return true
        }, knock: { knocks.withLock { $0 += 1 } }))
        defer { host.closeInput() }
        func code() async throws -> AgentValue? { try await host.receive()?["result"]?["structuredContent"]?["code"] }

        let status: AgentObject = ["name": .string("status")]
        for id in 1...10 { try host.send("tools/call", id: Int64(id), params: status) }
        let peer = try await area.accept(on: app)
        defer { peer.close() }
        for id in 1...4 { _ = try await receiveCall(on: peer, waitingFor: "call \(id)") }
        try host.send("tools/list", id: 11)
        #expect(try await host.receive()?["id"] == .integer(11), "The other six calls came before this answer.")

        app.close()
        if reason == .agentsOff { try area.switchFile.setEnabled(false) }
        try await peer.endAccess(reason)
        for _ in 1...10 { #expect(try await code() == .string(reason.rawValue)) }
        #expect(launches.withLock { $0 } == 0 && knocks.withLock { $0 } == 0)

        try host.send("tools/call", id: 12, params: status)
        #expect(try await code() == .string((reason == .rollChanged ? .appUnreachable : reason).rawValue))
        #expect(launches.withLock { $0 } == (reason == .agentsOff ? 0 : 1))
        #expect(knocks.withLock { $0 } == (reason == .agentsOff ? 1 : 0))
        host.closeInput()
        try await host.server.value
    }

    /// The app ends a connection a moment after agents go off, and only it knows why. What comes in between neither knocks nor ends it.
    @Test(arguments: [AgentCode.agentsOff, .notAllowed])
    func agentsGoingOffUnderACallLeavesTheReasonToTheApp(reason: AgentCode) async throws {
        let area = try Area(enabled: true)
        defer { area.remove() }
        let app = try ChannelListener(path: area.path)
        defer { app.close() }
        let knocks = Mutex(0)
        let bridge = area.bridge(knock: { knocks.withLock { $0 += 1 } })
        func status() async -> AgentCode? {
            await bridge.call(AgentCall(tool: "status"), clientName: nil, progress: { _, _ in }).code
        }

        let (peer, held) = try await area.hold("status", in: bridge, on: app)
        defer { peer.close() }
        try area.switchFile.setEnabled(false)
        #expect(await status() == .agentsOff)
        try await peer.send(ChannelPacket(replyTo: held.call.id, result: AgentToolResult()))
        try await peer.endAccess(reason)
        #expect(await held.task.value.code == reason)
        #expect(knocks.withLock { $0 } == 0)

        #expect(await status() == .agentsOff)
        #expect(knocks.withLock { $0 } == 1)
        if reason == .notAllowed {
            try area.switchFile.setEnabled(true)
            #expect(await status() == .notAllowed)
        }
    }

    @MainActor
    @Test(arguments: [false, true])
    func notNowStandsWhenAgentsAreTurnedOnAgainOrArgentIsReopened(reopened: Bool) async throws {
        let area = try Area()
        defer { area.remove() }
        let fixture = try AgentFixtureRoll.make()
        defer { try? fixture.remove() }
        let model = agentFixtureModel(fixture)
        await model.open(fixture.roll)
        var service = AgentService(container: area.directory)
        service.start(for: model)
        try service.setEnabled(true)
        let bridge = AgentBridge(switchFile: area.switchFile, socketPath: area.path, launch: { false })
        func status() async -> AgentCode? {
            await bridge.call(AgentCall(tool: "status"), clientName: nil, progress: { _, _ in }).code
        }
        #expect(await status() == .waitingForPerson)
        let asked = try #require(service.state.connections.values.first)
        #expect(service.decline(asked.id, opening: try #require(service.state.openingID)))
        #expect(await status() == .notAllowed)

        if reopened {
            await service.stop()
            service = AgentService(container: area.directory)
            service.start(for: model)
        } else {
            try service.setEnabled(false)
            #expect(await status() == .agentsOff)
            try service.setEnabled(true)
        }
        #expect(await status() == .notAllowed)
        #expect(service.state.connections.values.allSatisfy { $0.grant.openingID == nil })
        await bridge.close()
        await service.stop()
    }

    @MainActor
    @Test func aFullAppAdmitsAReplacementBridgeAfterSocketEOF() async throws {
        let area = try Area()
        defer { area.remove() }
        let fixture = try AgentFixtureRoll.make()
        defer { try? fixture.remove() }
        let model = agentFixtureModel(fixture)
        let service = AgentService(container: area.directory)
        service.start(for: model)
        try service.setEnabled(true)

        func bridge() -> AgentBridge {
            AgentBridge(switchFile: area.switchFile, socketPath: area.path, launch: {
                Issue.record("The test service is already listening.")
                return false
            })
        }
        var connected: [AgentBridge] = []
        for _ in 0..<16 {
            let next = bridge()
            let status = await next.call(AgentCall(tool: "status"), clientName: nil, progress: { _, _ in })
            #expect(status.code == .noRoll)
            connected.append(next)
        }
        #expect(service.state.connections.count == 16)
        let replacement = bridge()
        let full = await replacement.call(AgentCall(tool: "status"), clientName: nil, progress: { _, _ in })
        #expect(full.code == .appUnreachable)
        await connected.removeFirst().close()
        let deadline = ContinuousClock.now + .seconds(5)
        while service.state.connections.count == 16, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(service.state.connections.count == 15)
        let admitted = await replacement.call(AgentCall(tool: "status"), clientName: nil, progress: { _, _ in })
        #expect(admitted.code == .noRoll)
        #expect(service.state.connections.count == 16)
        await replacement.close()
        for bridge in connected { await bridge.close() }
        await service.stop()
    }

    private func receiveCall(on peer: ChannelConnection, waitingFor description: String) async throws -> AgentCall {
        guard case .call(let call) = try await receivePacket(on: peer, waitingFor: description)?.message else {
            Issue.record("Expected \(description) on the channel.")
            throw POSIXError(.EPROTO)
        }
        return call
    }

    private func receivePacket(on peer: ChannelConnection, waitingFor description: String) async throws -> ChannelPacket? {
        try await withThrowingTaskGroup(of: ChannelPacket?.self) { group in
            group.addTask { try await peer.receive() }
            group.addTask {
                try await Task.sleep(for: .seconds(5))
                Issue.record("Timed out waiting for \(description).")
                throw POSIXError(.ETIMEDOUT)
            }
            defer { group.cancelAll() }
            return try await group.next() ?? nil
        }
    }

    @Test func aRefusalDropsItsCallsAndStandsUntilTheHostStartsAnotherBridge() async throws {
        let area = try Area(enabled: true)
        defer { area.remove() }
        let app = try ChannelListener(path: area.path)
        defer { app.close() }
        let bridge = area.bridge()
        let (peer, held) = try await area.hold("status", in: bridge, on: app)
        defer { peer.close() }
        try await peer.endAccess(.notAllowed)
        #expect(await held.value.code == .notAllowed)
        for _ in 0..<2 {
            let later = await bridge.call(AgentCall(tool: "status"), clientName: nil, progress: { _, _ in })
            #expect(later.code == .notAllowed)
        }
    }

    @Test(arguments: [true, false])
    func aChangedRollIsToldOnceAndThenStatusAsksAgain(whileHeld: Bool) async throws {
        let area = try Area(enabled: true)
        defer { area.remove() }
        let app = try ChannelListener(path: area.path)
        defer { app.close() }
        let bridge = area.bridge()
        let (peer, held) = try await area.hold("status", in: bridge, on: app)
        let early = [AgentCall(tool: "view_frame"), AgentCall(tool: "status")]
        defer { peer.close() }
        if whileHeld {
            try await peer.endAccess(.rollChanged)
            #expect(await held.value.code == .rollChanged)
        } else {
            try await peer.send(ChannelPacket(replyTo: held.call.id, result: AgentToolResult()))
            #expect(await held.value.code == nil)
            try await peer.endAccess(.rollChanged)
            #expect(try await peer.receive() == nil)
            let told = await bridge.call(AgentCall(tool: "status"), clientName: nil, progress: { _, _ in })
            #expect(told.code == .rollChanged)
        }
        // Neither a call that may name a frame of the old roll nor one sent before the host was told asks about the new roll.
        for call in [AgentCall(tool: "view_frame")] + early {
            #expect(await bridge.call(call, clientName: nil, progress: { _, _ in }).code == .rollChanged)
        }

        let (next, asking) = try await area.hold("status", in: bridge, on: app)
        defer { next.close() }
        try await next.send(ChannelPacket(replyTo: asking.call.id, result: AgentToolResult(code: .waitingForPerson)))
        #expect(await asking.value.code == .waitingForPerson)
        for call in early {
            #expect(await bridge.call(call, clientName: nil, progress: { _, _ in }).code == .rollChanged, "It does not reach the new roll either.")
        }
        await bridge.close()
    }

    @Test func turningAgentsOnAgainLetsTheNextCallAskAgain() async throws {
        let area = try Area(enabled: true)
        defer { area.remove() }
        let app = try ChannelListener(path: area.path)
        defer { app.close() }
        let bridge = area.bridge()
        let (peer, held) = try await area.hold("status", in: bridge, on: app)
        defer { peer.close() }
        try area.switchFile.setEnabled(false)
        try await peer.endAccess(.agentsOff)
        #expect(await held.value.code == .agentsOff)
        let off = await bridge.call(AgentCall(tool: "status"), clientName: nil, progress: { _, _ in })
        #expect(off.code == .agentsOff)

        try area.switchFile.setEnabled(true)
        let (next, asking) = try await area.hold("status", in: bridge, on: app)
        defer { next.close() }
        try await next.send(ChannelPacket(replyTo: asking.call.id, result: AgentToolResult(code: .waitingForPerson)))
        #expect(await asking.value.code == .waitingForPerson)
        await bridge.close()
    }

    @Test func activeAgentCallsBlockAnUpdateRelaunch() {
        #expect(UpdateController.activeWorkDescription(
            isDeveloping: false, isImporting: false, isDownloadingModels: false, isMovingFrames: false,
            hasActiveAgentCalls: true
        ) == "handling an agent call")
    }

    private struct Area {
        let directory: URL
        let stamp = BuildStamp("the same build")
        var switchFile: AgentSwitchFile { AgentSwitchFile(container: directory) }
        var path: String { ChannelSocket.path(in: directory) }

        init(enabled: Bool = false) throws {
            directory = URL(fileURLWithPath: "/tmp/argent-p10-\(UUID())", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            if enabled { try switchFile.setEnabled(true) }
        }

        func bridge(timeout: Duration = .seconds(2), launch: @escaping @Sendable () async throws -> Bool = {
            Issue.record("The app was already listening.")
            return false
        }, knock: @escaping @Sendable () -> Void = {}) -> AgentBridge {
            AgentBridge(switchFile: switchFile, socketPath: path, stamp: stamp, startupTimeout: timeout,
                        launch: launch, knock: knock)
        }

        func accept(on app: ChannelListener) async throws -> ChannelConnection {
            let peer = try await app.accept()
            _ = try await ChannelBootstrap.server(on: peer, stamp: stamp)
            return peer
        }

        /// A call that has reached the app and waits there for its reply.
        func hold(_ tool: String, in bridge: AgentBridge, on app: ChannelListener) async throws -> (ChannelConnection, Held) {
            let call = AgentCall(tool: tool)
            let task = Task { await bridge.call(call, clientName: nil, progress: { _, _ in }) }
            let peer = try await accept(on: app)
            #expect(try await peer.receive()?.message == .call(call))
            return (peer, Held(call: call, task: task))
        }

        func remove() { try? FileManager.default.removeItem(at: directory) }
    }

    private struct Held {
        let call: AgentCall
        let task: Task<AgentToolResult, Never>
        var value: AgentToolResult { get async { await task.value } }
    }

    private final class Host: Sendable {
        let input = Pipe()
        let output = Pipe()
        let server: Task<Void, Error>

        init(_ bridge: AgentBridge) {
            let input = self.input
            let output = self.output
            server = Task {
                let mcp = MCPServer(backend: bridge, version: "test", stage: .one)
                try await mcp.run(input: input.fileHandleForReading, output: output.fileHandleForWriting)
                await bridge.close()
                try output.fileHandleForWriting.close()
            }
        }

        func send(_ method: String, id: Int64? = nil, params: AgentObject = [:], progressToken: Int64? = nil) throws {
            var meta: AgentObject = [
                "io.modelcontextprotocol/protocolVersion": .string("2026-07-28"),
                "io.modelcontextprotocol/clientCapabilities": .object([:]),
            ]
            if let progressToken { meta["progressToken"] = .integer(progressToken) }
            var parameters = params
            parameters["_meta"] = .object(meta)
            var message: AgentObject = [
                "jsonrpc": .string("2.0"), "method": .string(method), "params": .object(parameters),
            ]
            if let id { message["id"] = .integer(id) }
            var line = try JSONEncoder().encode(message)
            line.append(0x0a)
            try input.fileHandleForWriting.write(contentsOf: line)
        }

        func closeInput() { try? input.fileHandleForWriting.close() }

        func receive() async throws -> AgentValue? {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global().async { [output] in
                    continuation.resume(with: Result {
                        let file = output.fileHandleForReading
                        let deadline = ContinuousClock.now + .seconds(5)
                        var data = Data()
                        while ContinuousClock.now < deadline {
                            var descriptor = pollfd(fd: file.fileDescriptor, events: Int16(POLLIN), revents: 0)
                            if poll(&descriptor, 1, 50) <= 0 { continue }
                            guard let byte = try file.read(upToCount: 1), !byte.isEmpty else { return nil }
                            if byte.first == 0x0a { return try JSONDecoder().decode(AgentValue.self, from: data) }
                            data.append(byte)
                        }
                        throw POSIXError(.ETIMEDOUT)
                    })
                }
            }
        }
    }
}

private extension AgentValue {
    subscript(_ key: String) -> AgentValue? {
        guard case .object(let fields) = self else { return nil }
        return fields[key]
    }
}

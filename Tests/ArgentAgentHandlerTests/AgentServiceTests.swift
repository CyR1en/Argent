import ArgentAgent
@testable import ArgentApp
import ArgentRoll
import ArgentTestSupport
import Foundation
import Synchronization
import Testing

@MainActor
struct AgentServiceTests {
    @Test func noRollWaitDeclineAndAllowAreScopedToOneConnection() async throws {
        let fixture = try AgentFixtureRoll.make()
        defer { try? fixture.remove() }
        let model = agentFixtureModel(fixture)
        let container = try agentTestContainer()
        defer { try? FileManager.default.removeItem(at: container) }
        let service = AgentService(container: container)
        service.start(for: model)
        let first = service.state.connect(hostName: "Same\nHost")
        let second = service.state.connect(hostName: "Same\nHost")
        let status = AgentCall(tool: "status")
        #expect(await service.dispatch(status, from: first)?.code == .agentsOff)
        try service.setEnabled(true)
        #expect(await service.dispatch(status, from: first)?.code == .noRoll)
        #expect(service.state.questions.isEmpty)
        #expect(service.state.connections[first]?.hostName == "Same Host")
        #expect(service.state.connections[first]?.hostName == service.state.connections[second]?.hostName)
        #expect(service.state.connections[first]?.number != service.state.connections[second]?.number)
        await model.open(fixture.roll)
        #expect(await service.dispatch(status, from: first)?.code == .waitingForPerson)
        #expect(await service.dispatch(status, from: first)?.code == .waitingForPerson)
        #expect(service.state.questions.map(\.id) == [first])
        let opening = try #require(service.state.openingID)
        #expect(service.decline(first, opening: opening))
        #expect(await service.dispatch(status, from: first)?.code == .notAllowed)
        #expect(service.state.questions.isEmpty)
        #expect(await service.dispatch(status, from: second)?.code == .waitingForPerson)
        #expect(service.allow(second, opening: opening, changeEdits: false, seePreviews: false))
        #expect(await service.dispatch(status, from: second)?.code == nil)
        #expect(await service.dispatch(AgentCall(tool: "adjust_frames"), from: second)?.code == .notAllowed)
        #expect(await service.dispatch(AgentCall(tool: "list_frames"), from: second, stage: .one)?.code == .invalidArguments)
        await model.open(fixture.roll)
        #expect(await service.dispatch(status, from: second)?.code == .rollChanged)
        #expect(service.state.openingID != opening)
        await service.stop()
    }

    @Test(arguments: ["status", "view_frame", "adjust_frames"])
    func revokeDropsAnInFlightReplyAndPreventsAnUncommittedWrite(tool: String) async throws {
        let fixture = try AgentFixtureRoll.make()
        defer { try? fixture.remove() }
        let model = agentFixtureModel(fixture)
        await model.open(fixture.roll)
        await model.manualRestoreTask?.value
        let container = try agentTestContainer()
        defer { try? FileManager.default.removeItem(at: container) }
        let service = AgentService(container: container)
        service.start(for: model)
        try service.setEnabled(true)
        let connection = service.state.connect(hostName: "fixture")
        _ = await service.dispatch(AgentCall(tool: "status"), from: connection)
        let opening = try #require(service.state.openingID)
        #expect(service.allow(connection, opening: opening, changeEdits: true, seePreviews: true))
        let started = AsyncStream<Void>.makeStream()
        let release = AsyncStream<Void>.makeStream()
        var writes = 0
        var reported = 0
        let hold = AgentToolHandler(tool) { _, context in
            started.continuation.yield(())
            for await _ in release.stream { break }
            context.reportProgress(1, 1)
            if tool == "adjust_frames" {
                try context.checkAccess(.edits)
                writes += 1
            }
            return AgentToolResult(fields: ["private": .string("held reply")])
        }
        let call = Task {
            await service.dispatch(AgentCall(tool: tool), from: connection, handler: hold, progress: { _, _ in reported += 1 })
        }
        var waiter = started.stream.makeAsyncIterator()
        await waiter.next()
        service.disconnect(connection)
        release.continuation.yield(())
        #expect(await call.value == nil)
        #expect(writes == 0)
        #expect(reported == 0)
        #expect(await service.dispatch(AgentCall(tool: "status"), from: connection)?.code == .notAllowed)
        await service.stop()
    }

    @Test(arguments: AgentStage.allCases)
    func restoreRefusesSavedStateBeforeAnyHandlerWork(stage: AgentStage) async throws {
        let fixture = try AgentFixtureRoll.make()
        defer { try? fixture.remove() }
        let model = agentFixtureModel(fixture)
        await model.open(fixture.roll)
        await model.manualRestoreTask?.value
        let container = try agentTestContainer()
        defer { try? FileManager.default.removeItem(at: container) }
        let service = AgentService(container: container)
        service.start(for: model)
        try service.setEnabled(true)
        let connection = service.state.connect(hostName: "restore fixture")
        let status = AgentCall(tool: "status")
        #expect(await service.dispatch(status, from: connection)?.code == .waitingForPerson)
        let opening = try #require(service.state.openingID)
        try #require(service.allow(connection, opening: opening, changeEdits: true, seePreviews: true))

        let exceptions = ["status", "list_stocks", "list_presets"]
        let tools = AgentCatalogue.tools(at: stage).filter { $0.stage == stage && !exceptions.contains($0.name) }
        for tool in tools {
            let call = AgentCall(tool: tool.name)
            let fields = tool.example?.result ?? [:]
            var runs = 0
            let implemented = AgentToolHandler(tool.name) { _, _ in
                runs += 1
                return AgentToolResult(fields: fields)
            }
            model.isRestoringManual = true
            let refused = try #require(await service.dispatch(call, from: connection, stage: stage, handler: implemented))
            #expect(refused.code == .notReady, Comment(rawValue: tool.name))
            #expect(refused.fields == ["next": .string("The roll is still opening. Call status until busy clears, then send the same call again.")])
            #expect(refused.pictures.isEmpty)
            #expect(runs == 0)
            let stub = AgentToolHandler(tool.name)
            #expect(await service.dispatch(call, from: connection, stage: stage, handler: stub)?.code == .notBuilt)

            let retry = Task { await service.dispatch(call, from: connection, stage: stage, handler: implemented) }
            model.isRestoringManual = false
            let completed = try #require(await retry.value)
            #expect(completed.code == nil, Comment(rawValue: tool.name))
            #expect(completed.fields == fields)
            #expect(completed.pictures.isEmpty)
            #expect(runs == 1)
        }
        await service.stop()
    }

    @Test func restoreKeepsStatusAndLibraryHandlersAvailable() async throws {
        let fixture = try AgentFixtureRoll.make()
        defer { try? fixture.remove() }
        let model = agentFixtureModel(fixture)
        await model.open(fixture.roll)
        await model.manualRestoreTask?.value
        model.showFrame()
        let frame = try #require(model.shownFrame)
        let source = try SourceDigests.read(frame.url)
        let container = try agentTestContainer()
        defer { try? FileManager.default.removeItem(at: container) }
        let service = AgentService(container: container)
        service.start(for: model)
        try service.setEnabled(true)
        let connection = service.state.connect(hostName: "read-only fixture")
        let status = AgentCall(tool: "status")
        #expect(await service.dispatch(status, from: connection)?.code == .waitingForPerson)
        let opening = try #require(service.state.openingID)
        try #require(service.allow(connection, opening: opening, changeEdits: false, seePreviews: false))

        model.isRestoringManual = true
        let loading = try #require(await service.dispatch(status, from: connection))
        #expect(loading.code == nil)
        #expect(loading.fields["busy"] == .string("restoring"))
        #expect(try agentTestObject(loading.fields["open_frame"])["can_adjust"] == .bool(false))

        for declaration in [AgentToolHandler.listStocks, .listPresets] {
            let tool = try #require(AgentCatalogue.tools(at: .two).first { $0.name == declaration.name })
            let fields = tool.example?.result ?? [:]
            let library = AgentToolHandler(declaration.name, requiresRestoredRoll: declaration.requiresRestoredRoll) { _, _ in
                AgentToolResult(fields: fields)
            }
            let read = try #require(await service.dispatch(AgentCall(tool: tool.name), from: connection, stage: .two,
                                                           handler: library))
            #expect(read.code == nil)
            #expect(read.fields == fields)
        }

        let write = AgentToolHandler("adjust_frames") { _, _ in AgentToolResult() }
        #expect(await service.dispatch(AgentCall(tool: "adjust_frames"), from: connection, handler: write)?.code == .notAllowed)

        model.manualReadySources[frame.url] = source
        model.manualEdits[frame.url] = try agentTestEdit(source.sha256, exposure: 1.25)
        model.isRestoringManual = false
        let restored = try #require(await service.dispatch(status, from: connection))
        #expect(restored.code == nil)
        #expect(restored.fields["busy"] == .null)
        let openFrame = try agentTestObject(restored.fields["open_frame"])
        #expect(try agentTestObject(openFrame["light"])["exposure"] == .number(1.25))
        #expect(try agentTestObject(restored.fields["roll"])["opening_id"] == .string(opening.uuidString))
        await service.stop()
    }

    @Test func restoreStartingDuringPreparationRefusesTheWrite() async throws {
        let fixture = try await OpenFrameEditFixture.open()
        defer { fixture.remove() }
        let model = fixture.model
        let frame = fixture.frame
        let container = try agentTestContainer()
        defer { try? FileManager.default.removeItem(at: container) }
        let service = AgentService(container: container)
        service.start(for: model)
        try service.setEnabled(true)
        let connection = service.state.connect(hostName: "write fixture")
        let status = AgentCall(tool: "status")
        #expect(await service.dispatch(status, from: connection)?.code == .waitingForPerson)
        let opening = try #require(service.state.openingID)
        try #require(service.allow(connection, opening: opening, changeEdits: true, seePreviews: false))
        let reference = try #require(service.state.references.reference(for: frame, in: model))
        let count = model.agentEdits.changeCount(for: frame.url)
        let request = AgentCall(tool: "adjust_frames", arguments: [
            "reference": reference.value, "light": .object(["exposure": .integer(1)]),
        ])

        let preparation = EditOrderGate()
        let handler = AgentToolHandler("adjust_frames") { _, context in
            try await AgentEditTransaction(context: context).run(validate: {}, prepare: {
                await preparation.pause()
            }, commit: { _ in
                Issue.record("A write committed while the roll was restoring")
                return AgentToolResult()
            })
        }
        let pending = Task<AgentToolResult?, Error> {
            defer { preparation.finish() }
            return await service.dispatch(request, from: connection, handler: handler)
        }
        let duringPreparation = try await preparation.withPausedCall(pending) {
            model.isRestoringManual = true
        }
        #expect(duringPreparation?.code == .notReady)
        #expect(await service.dispatch(request, from: connection)?.code == .notReady)
        expectUnwritten(fixture)
        #expect(service.state.changes.isEmpty)
        #expect(model.agentEdits.changeCount(for: frame.url) == count)
        #expect(service.state.references.reference(for: frame, in: model) == reference)

        model.isRestoringManual = false
        let applied = try #require(await service.dispatch(request, from: connection))
        #expect(applied.code == nil)
        #expect(applied.fields["outcome"] == .string("applied"))
        #expect(model.manualAdjustments(for: frame).exposureEV == 1)
        #expect(model.agentEdits.changeCount(for: frame.url) == count + 1)
        await service.stop()
    }

    @Test func openingIsBusyBeforeTheScanCanBegin() async throws {
        let fixture = try AgentFixtureRoll.make()
        defer { try? fixture.remove() }
        let model = agentFixtureModel(fixture)
        await model.open(fixture.roll)
        await model.manualRestoreTask?.value
        let container = try agentTestContainer()
        defer { try? FileManager.default.removeItem(at: container) }
        let service = AgentService(container: container)
        service.start(for: model)
        try service.setEnabled(true)
        let connection = service.state.connect(hostName: nil)
        _ = await service.dispatch(AgentCall(tool: "status"), from: connection)
        let opening = try #require(service.state.openingID)
        #expect(service.allow(connection, opening: opening, changeEdits: true, seePreviews: false))

        let release = AsyncStream<Void>.makeStream()
        model.frameMoveTask = Task {
            for await _ in release.stream { break }
            model.frameMoveTask = nil
        }
        let reopen = Task { await model.open(fixture.roll) }
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while !model.isOpeningRoll, ContinuousClock.now < deadline { await Task.yield() }
        #expect(model.isOpeningRoll)
        #expect(!model.isScanning)
        let result = await service.dispatch(AgentCall(tool: "adjust_frames"), from: connection)
        #expect(result?.code == .appBusy)
        #expect(result?.fields["busy"] == .string("opening"))
        #expect(result?.fields["next"] != nil)
        #expect(result?.fields.keys.count == 2)
        #expect(await service.dispatch(AgentCall(tool: "status"), from: connection)?.fields["busy"] == .string("opening"))
        release.continuation.yield(())
        await reopen.value
        await service.stop()
    }

    @Test(.timeLimit(.minutes(1)))
    func listenerStartsAndStopsWithThePersistedSwitch() async throws {
        let fixture = try AgentFixtureRoll.make()
        defer { try? fixture.remove() }
        let container = try agentTestContainer()
        defer { try? FileManager.default.removeItem(at: container) }
        let model = agentFixtureModel(fixture)
        let service = AgentService(container: container)
        let switchFile = AgentSwitchFile(container: container)
        let socket = ChannelSocket.path(in: container)
        service.start(for: model)
        #expect(!FileManager.default.fileExists(atPath: socket))
        #expect(throws: ChannelSocketError.self) { try ChannelSocket.connect(to: socket) }

        try switchFile.setEnabled(true)
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while !service.state.isEnabled, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        try #require(service.state.isEnabled)
        #expect(FileManager.default.fileExists(atPath: socket))
        let peer = try ChannelSocket.connect(to: socket)
        defer { peer.close() }
        try await ChannelBootstrap.client(on: peer, hostName: "fixture peer")
        let emptyStatus = AgentCall(tool: "status")
        try await peer.send(.call(emptyStatus))
        #expect(try await peer.receive()?.message == .reply(id: emptyStatus.id, fields: AgentResultBuilder.error(.noRoll).fields,
                                                            code: .noRoll, pictureLengths: []))
        await model.open(fixture.roll)
        for _ in 0..<2 {
            let waitingStatus = AgentCall(tool: "status")
            try await peer.send(.call(waitingStatus))
            #expect(try await peer.receive()?.message == .reply(id: waitingStatus.id, fields: AgentResultBuilder.error(.waitingForPerson).fields,
                                                                code: .waitingForPerson, pictureLengths: []))
        }
        let client = try #require(service.state.connections.values.first)
        let opening = try #require(service.state.openingID)
        #expect(service.state.questions.map(\.id) == [client.id])
        #expect(service.allow(client.id, opening: opening, changeEdits: true, seePreviews: false))
        let status = AgentCall(tool: "status")
        try await peer.send(.call(status))
        let message = try await peer.receive()?.message
        guard case .reply(let replyID, let fields, nil, []) = message else {
            Issue.record("Expected an allowed status reply")
            await service.stop()
            return
        }
        #expect(replyID == status.id)
        #expect(try agentTestObject(fields["roll"])["opening_id"] == .string(opening.uuidString))

        #if DEBUG
        #expect(service.armDebugHold("status"))
        let held = AgentCall(tool: "status")
        try await peer.send(.call(held))
        #expect(try await peer.receive()?.message == .progress(id: held.id, completed: 0, total: nil))
        #expect(service.debugHeldTool == "status")
        service.disconnect(client.id)
        #expect(try await peer.receive()?.message == .accessEnded(code: .notAllowed))
        #expect(try await peer.receive() == nil)
        #endif

        let shutdownPeer = try ChannelSocket.connect(to: socket)
        defer { shutdownPeer.close() }
        try await ChannelBootstrap.client(on: shutdownPeer, hostName: "shutdown peer")
        try service.setEnabled(false)
        #expect(!switchFile.isEnabled)
        #expect(!FileManager.default.fileExists(atPath: socket))
        #expect(try await shutdownPeer.receive()?.message == .accessEnded(code: .agentsOff))
        #expect(try await shutdownPeer.receive() == nil)
        await service.stop()
    }

    @Test(.timeLimit(.minutes(1)), arguments: [AgentCode.rollChanged, .appUnreachable])
    func endingAnAdmittedPeerSendsItsReasonBeforeEOF(reason: AgentCode) async throws {
        let fixture = try AgentFixtureRoll.make()
        defer { try? fixture.remove() }
        let container = try agentTestContainer()
        defer { try? FileManager.default.removeItem(at: container) }
        let model = agentFixtureModel(fixture)
        await model.open(fixture.roll)
        let service = AgentService(container: container)
        service.start(for: model)
        try service.setEnabled(true)
        let client = try ChannelSocket.connect(to: ChannelSocket.path(in: container))
        defer { client.close() }
        try await ChannelBootstrap.client(on: client, hostName: "fixture granted peer")
        let call = AgentCall(tool: "status")
        try await client.send(.call(call))
        #expect(try await client.receive()?.message == .reply(id: call.id, fields: AgentResultBuilder.error(.waitingForPerson).fields,
                                                              code: .waitingForPerson, pictureLengths: []))
        let connection = try #require(service.state.connections.values.first?.id)
        let opening = try #require(service.state.openingID)
        #expect(service.allow(connection, opening: opening, changeEdits: false, seePreviews: false))
        if reason == .rollChanged {
            await model.open(fixture.roll)
            service.refreshOpening()
        } else {
            await service.stop()
        }
        #expect(try await client.receive()?.message == .accessEnded(code: reason))
        #expect(try await client.receive() == nil)
        await service.stop()
    }

    #if DEBUG
    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func stoppingClosesABlockedWriterWithinTheQuitDeadline(alreadyEnding: Bool) async throws {
        let fixture = try AgentFixtureRoll.make()
        defer { try? fixture.remove() }
        let container = try agentTestContainer()
        defer { try? FileManager.default.removeItem(at: container) }
        let model = agentFixtureModel(fixture)
        let service = AgentService(container: container)
        service.start(for: model)
        try service.setEnabled(true)

        let accepted = AsyncStream<ChannelConnection>.makeStream()
        let released = AsyncStream<Void>.makeStream()
        defer {
            accepted.continuation.finish()
            released.continuation.finish()
        }
        service.debugAfterPeerReady = { _, _, channel in
            accepted.continuation.yield(channel)
        }
        let client = try ChannelSocket.connect(to: ChannelSocket.path(in: container))
        defer { client.close() }
        try await ChannelBootstrap.client(on: client, hostName: "quit backpressure fixture")
        var channels = accepted.stream.makeAsyncIterator()
        let server = try #require(await channels.next())

        let completed = Mutex(false)
        let picture = Data(repeating: 0x51, count: ChannelFraming.maxPictureBytes)
        let packet = ChannelPacket(replyTo: UUID(),
                                   result: AgentToolResult(pictures: [picture, picture, picture]))
        let write = Task {
            defer { completed.withLock { $0 = true } }
            try await server.send(packet) {
                released.continuation.yield(())
                return true
            }
        }
        var release = released.stream.makeAsyncIterator()
        try #require(await release.next() != nil)
        try await Task.sleep(for: .milliseconds(100))
        try #require(!completed.withLock { $0 })
        if alreadyEnding { try service.setEnabled(false) }

        let started = ContinuousClock.now
        await service.stop()
        let elapsed = started.duration(to: .now)
        #expect(elapsed < .milliseconds(1500))
        await #expect(throws: ChannelSocketError.self) { try await write.value }
        // The client drains the bytes already in its socket and sees EOF inside the unfinished frame.
        await #expect(throws: ChannelFramingError.truncated) { try await client.receive() }
        #expect(try await client.receive() == nil)
    }

    @Test(.timeLimit(.minutes(1)))
    func theDeadlineClosesAPeerWhenTheTerminalWriterCannotProceed() async throws {
        let fixture = try AgentFixtureRoll.make()
        defer { try? fixture.remove() }
        let container = try agentTestContainer()
        defer { try? FileManager.default.removeItem(at: container) }
        let model = agentFixtureModel(fixture)
        let service = AgentService(container: container)
        service.start(for: model)
        try service.setEnabled(true)
        let hold = AsyncStream<Void>.makeStream()
        defer { hold.continuation.finish() }
        service.debugBeforePeerEnd = {
            for await _ in hold.stream {}
        }

        let client = try ChannelSocket.connect(to: ChannelSocket.path(in: container))
        defer { client.close() }
        try await ChannelBootstrap.client(on: client, hostName: "fixture blocked writer")
        try await client.send(.call(AgentCall(tool: "status")))
        try #require(try await client.receive() != nil)
        let started = ContinuousClock.now
        try service.setEnabled(false)
        // The ordinary ending still has its full deadline outside quit.
        #expect(try await client.receive() == nil)
        #expect(started.duration(to: .now) >= .seconds(4))
        await service.stop()
        #expect(service.state.connections.isEmpty)
    }

    @Test(.timeLimit(.minutes(1)), arguments: [AgentCode.agentsOff, .notAllowed])
    func terminalReasonSurvivesTheReaderLeavingAfterReady(reason: AgentCode) async throws {
        let fixture = try AgentFixtureRoll.make()
        defer { try? fixture.remove() }
        let container = try agentTestContainer()
        defer { try? FileManager.default.removeItem(at: container) }
        let model = agentFixtureModel(fixture)
        let service = AgentService(container: container)
        service.start(for: model)
        try service.setEnabled(true)

        let ready = AsyncStream<(UUID, Task<Void, Never>)>.makeStream()
        let resumeReader = AsyncStream<Void>.makeStream()
        let resumeSender = AsyncStream<Void>.makeStream()
        defer {
            ready.continuation.finish()
            resumeReader.continuation.finish()
            resumeSender.continuation.finish()
        }
        service.debugAfterPeerReady = { id, reader, _ in
            ready.continuation.yield((id, reader))
            for await _ in resumeReader.stream {}
        }
        service.debugBeforePeerEnd = {
            for await _ in resumeSender.stream {}
        }

        let client = try ChannelSocket.connect(to: ChannelSocket.path(in: container))
        defer { client.close() }
        try await ChannelBootstrap.client(on: client, hostName: "fixture shutdown")
        var readyEvents = ready.stream.makeAsyncIterator()
        let (id, reader) = try #require(await readyEvents.next())
        #expect(service.state.connections[id] == nil)
        if reason == .agentsOff {
            try service.setEnabled(false)
        } else {
            service.disconnect(id)
        }
        // Force the reader through its post-bootstrap cleanup before the terminal write runs.
        resumeReader.continuation.finish()
        await reader.value
        resumeSender.continuation.finish()

        let terminal = try await client.receive()?.message
        #expect(terminal == .accessEnded(code: reason))
        #expect(try await client.receive() == nil)
        await service.stop()
    }
    #endif
}

func agentTestContainer() throws -> URL {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("p08-\(UUID().uuidString.prefix(8))")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                                            attributes: [.posixPermissions: 0o700])
    return folder
}

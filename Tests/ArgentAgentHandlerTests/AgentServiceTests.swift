import ArgentAgent
@testable import ArgentApp
import ArgentTestSupport
import Foundation
import Testing

@MainActor
struct AgentServiceTests {
    @Test func noRollWaitDeclineAndAllowAreScopedToOneConnection() async throws {
        let fixture = try AgentFixtureRoll.make()
        defer { try? fixture.remove() }
        let model = agentFixtureModel(fixture)
        let service = AgentService()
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
        let service = AgentService()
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
            await service.dispatch(AgentCall(tool: tool), from: connection, handler: hold) { _, _ in reported += 1 }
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

    @Test func openingIsBusyBeforeTheScanCanBegin() async throws {
        let fixture = try AgentFixtureRoll.make()
        defer { try? fixture.remove() }
        let model = agentFixtureModel(fixture)
        await model.open(fixture.roll)
        let service = AgentService()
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
}

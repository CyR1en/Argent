import ArgentAgent
@testable import ArgentApp
import Foundation
import Testing

@MainActor
struct AgentRefusalTests {
    @Test(arguments: [
        (AgentCode.noRoll, "Ask the person to open the roll in Argent, then call status."),
        (.rollChanged, "Call status for the new opening. If access ended, it asks the person again. If status shows no roll, ask them to open it. Read again because earlier references are no longer valid."),
        (.bridgeOutdated, "Reconnect Argent in the host, or restart the host, then read again before repeating a write."),
        (.notAllowed, "Ask the person to reconnect Argent in the host, or restart the host, and grant the access needed."),
        (.frameNotOpen, "Ask the person to open the frame, or call status for the frame that is open."),
        (.busy, "Wait for the develop already under way to finish, then call status."),
        (.jobUnknown, "Call status to see whether this connection has a develop job."),
    ])
    func refusalGivesTheNextStep(_ code: AgentCode, _ next: String) {
        let result = AgentResultBuilder.build(AgentToolResult(code: code), for: AgentCatalogue.setRollLook, stage: .two)
        #expect(result.code == code)
        #expect(result.fields["next"] == .string(next))
    }

    @Test(arguments: [AgentCode.noFrameOpen, .frameNotOpen])
    func aFrameThatIsNotOpenNeedsThePersonOnlyAtStageOne(_ code: AgentCode) throws {
        func next(_ name: String, _ stage: AgentStage) throws -> String {
            let tool = try #require(AgentCatalogue.tools(at: stage).first { $0.name == name })
            return try agentTestString(AgentResultBuilder.build(AgentToolResult(code: code), for: tool, stage: stage).fields["next"])
        }
        for tool in ["adjust_frames", "view_frame"] {
            #expect(try next(tool, .one).hasPrefix("Ask the person to open the frame"))
        }
        for stage in [AgentStage.two, .three] {
            #expect(try next("view_frame", stage) == "Pass a reference from list_frames.")
        }
    }

    @Test(arguments: [false, true])
    func writeRefusalNamesTheNativeEditOrLateRestore(restoring: Bool) async throws {
        let fixture = try await OpenFrameEditFixture.open()
        defer { fixture.remove() }
        let model = fixture.model
        let container = try agentTestContainer()
        defer { try? FileManager.default.removeItem(at: container) }
        let service = AgentService(container: container)
        service.start(for: model)
        try service.setEnabled(true)
        let connection = service.state.connect(hostName: "Fixture")
        let initial = await service.dispatch(AgentCall(tool: "status"), from: connection)
        try #require(initial?.code == .waitingForPerson)
        let opening = try #require(service.state.openingID)
        try #require(service.allow(connection, opening: opening, changeEdits: true, seePreviews: false))
        let handler = AgentToolHandler("adjust_frames") { _, context in
            let transaction = AgentEditTransaction(context: context)
            if restoring {
                return try await transaction.run(validate: {}, prepare: {
                    model.isRestoringManual = true
                }, commit: { _ in
                    Issue.record("The write reached its commit during recipe restoration")
                    return AgentToolResult()
                })
            }
            return try transaction.withUndoGroup {
                Issue.record("The write reached its commit inside a native undo group")
                return AgentToolResult()
            }
        }
        if !restoring { fixture.manager.beginUndoGrouping() }
        let result = await service.dispatch(AgentCall(tool: "adjust_frames"), from: connection, handler: handler)
        if !restoring { fixture.manager.endUndoGrouping() }
        model.isRestoringManual = false
        await service.stop()

        #expect(result?.code == (restoring ? .notReady : .appBusy))
        let next = try agentTestString(result?.fields["next"])
        if restoring {
            #expect(next == "Argent is restoring the roll's recipes. Call status until busy clears, then try again.")
        } else {
            #expect(next == "The person is in the middle of an edit in Argent. Wait a moment, then try again.")
            #expect(result?.fields["busy"] == nil)
        }
        #expect(model.manualEdits[fixture.frame.url] == nil)
    }

    @Test func defringePairWidthRefusalKeepsItsBounds() async throws {
        let fixture = try await OpenFrameEditFixture.open()
        defer { fixture.remove() }
        let descriptor = try #require(AgentCatalogue.tools(at: .two).first { $0.name == "adjust_frames" })
        let inRangeScalars: AgentValue = .object(["low": .integer(20), "high": .integer(25)])
        let call = AgentCall(tool: "adjust_frames", arguments: [
            "references": .array([try fixture.reference().value]),
            "lens": .object(["defringe": .object(["purple_hue": inRangeScalars])]),
        ])
        let context = try AgentToolContext(model: fixture.model, state: fixture.state, connectionID: fixture.connection,
            openingID: fixture.reference().openingID, stage: .two, deadline: .now + .seconds(2),
            checkAccess: { _ in }, reportProgress: { _, _ in })
        let raw = try await AgentToolHandler.adjustFrames.run(call, context)
        let result = AgentResultBuilder.build(raw, for: descriptor, stage: .two)
        #expect(result.code == .outOfRange)
        #expect(result.fields["field"] == .string("arguments.lens.defringe.purple_hue"))
        #expect(result.fields["minimum"] == .number(10))
        #expect(result.fields["maximum"] == .integer(100))
        #expect(fixture.model.manualEdits[fixture.frame.url] == nil)
    }
}

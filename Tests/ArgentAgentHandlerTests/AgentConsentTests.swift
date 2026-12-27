import ArgentAgent
import ArgentCore
@testable import ArgentApp
import ArgentRoll
import ArgentTestSupport
import Foundation
import SwiftUI
import Testing

struct AgentConsentTests {
    @Test func setupShowsTheExecutableAndArgumentSeparately() throws {
        let path = "/Applications/Argent's Test.app/Contents/MacOS/Argent"
        let command = try #require(AgentLaunchCommand(executable: URL(fileURLWithPath: path), isDiskImage: false))
        #expect(command.executable == path)
        #expect(command.argument == "--mcp")
        #expect(command.shellCommand == "'/Applications/Argent'\\''s Test.app/Contents/MacOS/Argent' --mcp")
    }

    @Test func setupHidesTheCommandUntilInstalled() {
        let translocated = URL(fileURLWithPath: "/private/var/folders/ab/T/AppTranslocation/123/d/Argent.app/Contents/MacOS/Argent")
        let mounted = URL(fileURLWithPath: "/Volumes/Argent/Argent.app/Contents/MacOS/Argent")
        #expect(AgentLaunchCommand(executable: translocated, isDiskImage: false) == nil)
        #expect(AgentLaunchCommand(executable: mounted, isDiskImage: true) == nil)
    }
}

extension AgentConsentTests {
    enum Deferral: CaseIterable { case exposureDrag, quickDevelop }

    @MainActor @Test(arguments: Deferral.allCases)
    func consentTakesItsTurnAfterTheLocalInteractionEnds(_ deferral: Deferral) async throws {
        let fixture = try AgentFixtureRoll.make()
        defer { try? fixture.remove() }
        let model = agentFixtureModel(fixture)
        await model.open(fixture.roll)
        let frame = try #require(model.selectedFrame)
        let state = AgentState()
        state.isEnabled = true
        let opening = UUID()
        state.openingID = opening
        let connection = state.connect(hostName: "Lane Host")

        switch deferral {
        case .exposureDrag: model.beginLightAdjusting(for: frame)
        case .quickDevelop:
            model.quickDevelop = QuickDevelop(frames: [], output: model.output, folder: model.developFolder)
        }
        #expect(throws: AgentCode.waitingForPerson) { try state.admit(connection, opening: opening) }

        let updates = AsyncStream<Bool>.makeStream()
        let watcher = Task {
            await AgentQuestionLayer.watchPresentation(in: model) { updates.continuation.yield($0) }
            updates.continuation.finish()
        }
        let timeout = Task {
            try await Task.sleep(for: .seconds(5))
            updates.continuation.finish()
        }
        defer { watcher.cancel(); timeout.cancel() }
        var turns = updates.stream.makeAsyncIterator()
        let initial = await turns.next()
        let blocked = try #require(initial)
        #expect(AgentConsentRequest.next(in: state, canPresent: blocked) == nil)

        switch deferral {
        case .exposureDrag: model.endLightAdjusting(for: frame)
        case .quickDevelop: model.quickDevelop = nil
        }
        let afterRelease = await turns.next()
        let available = try #require(afterRelease)
        #expect(AgentConsentRequest.next(in: state, canPresent: available)
                    == AgentConsentRequest(connection: connection, opening: opening))
    }

    @MainActor @Test func aStatusReadLeavesTheConnectionActivityAsItWas() async throws {
        let fixture = try AgentFixtureRoll.make()
        defer { try? fixture.remove() }
        let model = agentFixtureModel(fixture)
        await model.open(fixture.roll)
        let container = try agentTestContainer()
        defer { try? FileManager.default.removeItem(at: container) }
        let service = AgentService(container: container)
        service.start(for: model)
        try service.setEnabled(true)
        let state = service.state
        let connection = state.connect(hostName: "Lane Host")
        let status = AgentCall(tool: "status")
        #expect(await service.dispatch(status, from: connection)?.code == .waitingForPerson)
        let opening = try #require(state.openingID)
        #expect(service.allow(connection, opening: opening, changeEdits: false, seePreviews: false))

        let first = try #require(await service.dispatch(status, from: connection))
        #expect(first.code == nil)
        #expect(state.connections[connection]?.lastAction == nil)
        #expect(state.connections[connection]?.activity == "Connected")

        state.connections[connection]?.lastAction = "view_frame"
        let before = state.connections[connection]?.activity
        #expect(before == "Viewed a frame")
        let next = try #require(await service.dispatch(status, from: connection))
        #expect(next.code == nil)
        #expect(state.connections[connection]?.activity == before)
        await service.stop()
    }

    @MainActor @Test func consentWaitsForTheLocalSheetAndKeepsItsPlaceInLine() throws {
        let state = AgentState()
        state.isEnabled = true
        let opening = UUID()
        state.openingID = opening
        let first = state.connect(hostName: "Lane Host")
        let second = state.connect(hostName: "Lane Host")
        let fixture = try AgentFixtureRoll.make()
        defer { try? fixture.remove() }
        let model = agentFixtureModel(fixture)
        model.quickDevelop = QuickDevelop(frames: [], output: model.output, folder: model.developFolder)

        #expect(throws: AgentCode.waitingForPerson) { try state.admit(first, opening: opening) }
        #expect(throws: AgentCode.waitingForPerson) { try state.admit(second, opening: opening) }
        #expect(AgentConsentRequest.next(in: state, canPresent: model.canPresentAgentDevelop) == nil)
        #expect(state.questions.map(\.id) == [first, second])

        model.quickDevelop = nil
        #expect(AgentConsentRequest.next(in: state, canPresent: model.canPresentAgentDevelop)
                    == AgentConsentRequest(connection: first, opening: opening))
        #expect(state.decline(first, opening: opening))
        #expect(throws: AgentCode.notAllowed) { try state.admit(first, opening: opening) }
        #expect(AgentConsentRequest.next(in: state, canPresent: model.canPresentAgentDevelop)
                    == AgentConsentRequest(connection: second, opening: opening))

        state.openingID = UUID()
        #expect(AgentConsentRequest.next(in: state, canPresent: model.canPresentAgentDevelop) == nil)
    }

    @MainActor @Test func questionsWaitForAnImportAndComeBackOnceItCloses() async throws {
        let fixture = try AgentFixtureRoll.make()
        defer { try? fixture.remove() }
        let model = agentFixtureModel(fixture)
        await model.open(fixture.roll)
        #expect(model.canPresentAgentDevelop && model.agentBusyReason != .importing)

        model.isImportSourceShown = true
        #expect(!model.canPresentAgentDevelop && model.agentBusyReason == .importing)
        model.startImport(folder: fixture.roll)
        #expect(!model.canPresentAgentDevelop && model.agentBusyReason == .importing)
        await model.importTask?.value
        #expect(!model.canPresentAgentDevelop && model.agentBusyReason == .importing)

        model.closeImport()
        #expect(model.canPresentAgentDevelop && model.agentBusyReason != .importing)
    }

    @MainActor @Test func consentLetsAnEarlierDevelopQuestionKeepItsTurn() {
        let state = AgentState()
        state.isEnabled = true
        let opening = UUID()
        state.openingID = opening
        let job = UUID()
        state.questions.append(.develop(job: job, content: { AnyView(EmptyView()) }))
        let connection = state.connect(hostName: "Lane Host")
        #expect(throws: AgentCode.waitingForPerson) { try state.admit(connection, opening: opening) }
        #expect(AgentConsentRequest.next(in: state, canPresent: true) == nil)

        state.questions.removeFirst()
        #expect(AgentConsentRequest.next(in: state, canPresent: true)
                    == AgentConsentRequest(connection: connection, opening: opening))

        #expect(!AgentTitleButton.isVisible(in: state))
        #expect(state.allow(connection, opening: opening, changeEdits: true, seePreviews: false))
        #expect(AgentTitleButton.isVisible(in: state))
        state.end(connection, because: .notAllowed)
        #expect(!AgentTitleButton.isVisible(in: state))
    }

    @MainActor @Test func showFrameWaitsForImportReviewEvenFromSettings() throws {
        let fixture = try AgentFixtureRoll.make()
        defer { try? fixture.remove() }
        let model = agentFixtureModel(fixture)
        let card = Card(volume: fixture.roll, name: "Fixture card", rawCount: 0)
        let review = ImportReview(card: card, frames: [], settings: CullSettings())
        #expect(AgentsPopover.canShowFrame(in: model))

        model.importSession = .reviewing(review)
        model.showWorkspacePage(.settings)
        #expect(!AgentsPopover.canShowFrame(in: model))

        model.importSession = .copying(review, folder: fixture.roll, done: 0, of: 1)
        #expect(AgentsPopover.canShowFrame(in: model))

        model.importSession = .idle
        #expect(AgentsPopover.canShowFrame(in: model))
    }

    @Test func oneKnockOfferWaitsForItsTurnAndCannotBeShownAgain() {
        var offer = AgentConnectionOffer.idle
        offer.receive(agentsEnabled: true)
        #expect(offer == .idle)

        offer.receive(agentsEnabled: false)
        offer.receive(agentsEnabled: false)
        let shownWhileBlocked = offer.showIfReady(false)
        #expect(!shownWhileBlocked)
        #expect(offer == .pending)
        let shownWhenReady = offer.showIfReady(true)
        #expect(shownWhenReady)
        let shownTwice = offer.showIfReady(true)
        #expect(!shownTwice)
        offer.dismiss()

        offer.receive(agentsEnabled: false)
        let shownAfterDismissal = offer.showIfReady(true)
        #expect(!shownAfterDismissal)
        #expect(offer == .finished)
    }
}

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
        let review = ImportReview(card: card, frames: [], headers: [], settings: CullSettings())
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

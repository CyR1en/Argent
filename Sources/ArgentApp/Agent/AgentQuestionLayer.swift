import AppKit
import SwiftUI

struct AgentQuestionLayer: View {
    @Environment(AgentState.self) private var state: AgentState?
    @Environment(RollModel.self) private var model
    @Environment(\.controlActiveState) private var activeState
    @State private var announced: AgentConsentRequest?
    @State private var attentionRequested: AgentConsentRequest?
    @State private var availabilityRevision = 0

    private let knock = AgentKnock.shared

    static func watchPresentation(in model: RollModel, changed: (Bool) -> Void) async {
        var previous: Bool?
        while !Task.isCancelled {
            let available = model.canPresentAgentDevelop
            if available != previous {
                previous = available
                changed(available)
            }
            do { try await Task.sleep(for: .milliseconds(100)) }
            catch { return }
        }
    }

    private struct Presentation: Equatable {
        let head: UUID?
        let consent: AgentConsentRequest?
        let windowIsKey: Bool
    }

    var body: some View {
        let _ = availabilityRevision
        let question = state?.questions.first
        let enabled = state?.isEnabled == true
        let waitingForConsent = if case .consent = question { true } else { false }
        let hasOffer = knock.offer == .pending || knock.offer == .shown
        let hasPresentation = waitingForConsent || hasOffer
        let ready = hasPresentation && model.canPresentAgentDevelop
        let waitingForTurn = hasPresentation && !ready
        let consent = AgentConsentRequest.next(in: state, canPresent: ready)
        let canOffer = ready && !enabled && question == nil

        ZStack(alignment: .top) {
            if canOffer, knock.offer == .shown {
                AgentKnockNotice(knock: knock)
                    .frame(maxWidth: 460)
                    .padding(.top, Graphite.Metric.titleStripHeight + Graphite.Metric.l)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            }
            if case .develop(_, let content) = question {
                content()
            } else if let consent, let host = state?.connections[consent.connection], let roll = model.roll {
                let rollName = AgentResultBuilder.singleLine(roll.name, maximum: 120)
                AgentConsentQuestion(host: host, rollName: rollName) { answer in
                    respond(answer, to: consent, host: host)
                }
                .id(consent.connection)
            }
        }
        .onAppear {
            if let state { knock.observe(state) }
        }
        .onChange(of: enabled) { _, enabled in
            if enabled { knock.agentsTurnedOn() }
        }
        .onChange(of: canOffer, initial: true) { _, ready in
            knock.showIfReady(ready, in: model)
        }
        .onChange(of: Presentation(head: question?.id, consent: consent, windowIsKey: activeState == .key),
                  initial: true) { _, presentation in
            if let announced, announced.connection != presentation.head {
                self.announced = nil
                model.announce("Agent connection request ended")
            }
            announce(presentation.consent, windowIsKey: presentation.windowIsKey)
        }
        // Native panels and some editing gestures can end without invalidating the view.
        .task(id: waitingForTurn) {
            guard waitingForTurn else { return }
            await Self.watchPresentation(in: model) { available in
                if available { availabilityRevision += 1 }
            }
        }
    }

    private func announce(_ consent: AgentConsentRequest?, windowIsKey: Bool) {
        guard let consent, consent != announced, let host = state?.connections[consent.connection],
              let roll = model.roll, let app = NSApp else { return }
        guard app.isActive, windowIsKey, let window = app.keyWindow else {
            if !app.isActive, attentionRequested != consent {
                attentionRequested = consent
                app.requestUserAttention(.informationalRequest)
            }
            return
        }
        announced = consent
        let name = AgentResultBuilder.singleLine(roll.name, maximum: 120)
        NSAccessibility.post(element: window, notification: .announcementRequested, userInfo: [
            .announcement: "\(host.displayName) asks to work on \(name)",
            .priority: NSAccessibilityPriorityLevel.medium.rawValue,
        ])
    }

    private func respond(_ answer: AgentConsentAnswer, to consent: AgentConsentRequest, host: AgentConnection) {
        guard AgentConsentRequest.next(in: state, canPresent: model.canPresentAgentDevelop) == consent,
              let service = AgentService.current(for: model) else { return }

        let outcome: String
        switch answer {
        case .allow(let changeEdits, let seePreviews):
            guard service.allow(consent.connection, opening: consent.opening, changeEdits: changeEdits,
                                seePreviews: seePreviews) else { return }
            outcome = "Allowed \(host.displayName)"
        case .decline:
            guard service.decline(consent.connection, opening: consent.opening) else { return }
            outcome = "Declined \(host.displayName)"
        }
        announced = nil
        model.announce(outcome)
    }
}

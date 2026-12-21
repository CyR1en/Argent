import AppKit
import Observation
import SwiftUI

enum AgentConnectionOffer {
    case idle, pending, shown, finished

    mutating func receive(agentsEnabled: Bool) {
        if self == .idle, !agentsEnabled { self = .pending }
    }

    mutating func showIfReady(_ ready: Bool) -> Bool {
        guard self == .pending, ready else { return false }
        self = .shown
        return true
    }

    mutating func dismiss() {
        if self == .shown { self = .finished }
    }

    mutating func agentsTurnedOn() {
        if self == .pending { self = .idle }
        dismiss()
    }
}

@MainActor @Observable
final class AgentKnock: NSObject {
    static let shared = AgentKnock()

    private(set) var offer = AgentConnectionOffer.idle
    @ObservationIgnored private weak var state: AgentState?
    @ObservationIgnored private var isObserving = false

    func observe(_ state: AgentState) {
        self.state = state
        guard !isObserving, let bundleID = Bundle.main.bundleIdentifier else { return }
        isObserving = true
        DistributedNotificationCenter.default().addObserver(
            self, selector: #selector(receive(_:)), name: Notification.Name(bundleID + ".agents-knock"),
            object: nil, suspensionBehavior: .deliverImmediately)
    }

    @objc private func receive(_ notification: Notification) {
        guard notification.object == nil, notification.userInfo == nil, let state, !state.isEnabled,
              offer == .idle else { return }
        offer.receive(agentsEnabled: state.isEnabled)
    }

    func showIfReady(_ ready: Bool, in model: RollModel) {
        if offer.showIfReady(ready) { model.announce(AgentKnockNotice.message) }
    }

    func dismiss() { offer.dismiss() }

    func agentsTurnedOn() { offer.agentsTurnedOn() }
}

struct AgentKnockNotice: View {
    static let message = "An app wants to connect to Argent."
    let knock: AgentKnock
    @Environment(RollModel.self) private var model

    var body: some View {
        Notice(symbol: "link", text: Self.message) {
            Button("Not now") { knock.dismiss() }
                .buttonStyle(.graphite(.quiet, size: .small))
                .help("Dismiss the connection offer")
            Button("Settings") {
                knock.dismiss()
                model.showSettings(section: .agents)
            }
            .buttonStyle(.graphite(.secondary, size: .small))
            .help("Open Agents in Settings")
            .accessibilityLabel("Open Agents in Settings")
        }
        .focusEffectDisabled()
    }
}

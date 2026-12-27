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

    var body: some View {
        Notice(symbol: "link", text: Self.message) { AgentKnockActions() }
            .focusEffectDisabled()
    }
}

/// The same offer at the foot of Rolls and Settings, whose top is a bar or a heading.
struct AgentKnockFootNotice: View {
    private let knock = AgentKnock.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Group {
            if knock.offer == .shown {
                HStack(spacing: Graphite.Metric.m) {
                    Image(systemName: "link")
                        .font(.system(size: 16, weight: .light))
                        .accessibilityHidden(true)
                    Text(verbatim: AgentKnockNotice.message)
                        .font(Graphite.Typeface.label)
                        .lineLimit(1)
                    HStack(spacing: Graphite.Metric.xs) { AgentKnockActions() }
                }
                .footNotice()
                .focusEffectDisabled()
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(reduceMotion ? nil : Graphite.Motion.panel, value: knock.offer)
    }
}

private struct AgentKnockActions: View {
    @Environment(RollModel.self) private var model

    var body: some View {
        Button("Not now") { AgentKnock.shared.dismiss() }
            .buttonStyle(.graphite(.quiet, size: .small))
            .help("Dismiss the connection offer")
        Button("Settings") {
            AgentKnock.shared.dismiss()
            model.showSettings(section: .agents)
        }
        .buttonStyle(.graphite(.secondary, size: .small))
        .help("Open Agents in Settings")
        .accessibilityLabel("Open Agents in Settings")
    }
}

import ArgentAgent
import Foundation
import Observation

@MainActor
final class AgentService {
    let state = AgentState()
    private static weak var running: AgentService?
    private(set) weak var model: RollModel?

    var isSwitchEnabled: Bool { state.isEnabled }

    static func current(for model: RollModel) -> AgentService? {
        guard running?.model === model else { return nil }
        return running
    }

    func start(for model: RollModel) {
        self.model = model
        Self.running = self
        state.build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "debug"
        observeRoll(model)
    }

    func stop() async {
        if Self.running === self { Self.running = nil }
        for connection in state.connections.keys { disconnect(connection, because: .appUnreachable) }
        model = nil
        state.openingID = nil
        state.isEnabled = false
    }

    func setEnabled(_ enabled: Bool) throws {
        state.isEnabled = enabled
        if !enabled {
            for connection in state.connections.keys { disconnect(connection, because: .agentsOff) }
        }
    }

    @discardableResult
    func allow(_ connection: UUID, opening: UUID, changeEdits: Bool, seePreviews: Bool) -> Bool {
        refreshOpening()
        guard isSwitchEnabled else { return false }
        return state.allow(connection, opening: opening, changeEdits: changeEdits, seePreviews: seePreviews)
    }

    @discardableResult
    func decline(_ connection: UUID, opening: UUID) -> Bool {
        refreshOpening()
        return state.decline(connection, opening: opening)
    }

    func disconnect(_ connection: UUID, because reason: AgentCode = .notAllowed) {
        state.end(connection, because: reason)
    }

    func refreshOpening() {
        let next = model.flatMap { state.references.synchronize(with: $0) }
        guard next != state.openingID else { return }
        state.openingID = next
        for client in state.connections.values where client.grant.openingID.map({ $0 != next }) == true {
            disconnect(client.id, because: .rollChanged)
        }
    }

    private func observeRoll(_ model: RollModel) {
        refreshOpening()
        withObservationTracking {
            _ = model.roll
        } onChange: { [weak self, weak model] in
            Task { @MainActor in
                guard let self, let model, self.model === model else { return }
                self.observeRoll(model)
            }
        }
    }
}

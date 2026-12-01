@MainActor
final class AgentService {
    let state = AgentState()
    private static weak var running: AgentService?
    private weak var model: RollModel?

    static func current(for model: RollModel) -> AgentService? {
        guard running?.model === model else { return nil }
        return running
    }

    func start(for model: RollModel) {
        self.model = model
        Self.running = self
    }

    func stop() async {
        if Self.running === self { Self.running = nil }
        model = nil
    }
}

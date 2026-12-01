import Foundation
import Observation

struct AgentConnection: Identifiable {
    let id: UUID
    let hostName: String
}

@MainActor @Observable
final class AgentState {
    var connections: [UUID: AgentConnection] = [:]
    var questions: [AgentQuestion] = []
    var jobs: [UUID: AgentDevelopJob] = [:]
    var changes: [AgentChange] = []
}

import ArgentAgent
import Foundation
import Observation

struct AgentConnection: Identifiable {
    let id: UUID
    let hostName: String
    var number: Int = 0
    var grant: AgentGrantState = .unasked
    var lastAction: String?
}

@MainActor @Observable
final class AgentState {
    var isEnabled = false
    var build = ""
    var openingID: UUID?
    var connections: [UUID: AgentConnection] = [:]
    var questions: [AgentQuestion] = []
    var jobs: [UUID: AgentDevelopJob] = [:] {
        didSet {
            jobOrder.removeAll { jobs[$0] == nil }
            jobOrder.append(contentsOf: jobs.keys.filter { oldValue[$0] == nil }.sorted { $0.uuidString < $1.uuidString })
        }
    }
    var changes: [AgentChange] = []

    @ObservationIgnored let references = AgentReferences()
    /// Two views and one sheet are the three pieces of work the previews take at once: one being made and two waiting.
    @ObservationIgnored let views = AgentLine(places: 2)
    @ObservationIgnored let sheets = AgentLine(places: 1)
    @ObservationIgnored let raws = AgentRawReads()
    @ObservationIgnored var nextConnectionNumber = 1
    private var jobOrder: [UUID] = []

    func newestJob(for connection: UUID, opening: UUID) -> AgentDevelopJob? {
        jobOrder.reversed().lazy.compactMap { self.jobs[$0] }.first {
            $0.connectionID == connection && $0.openingID == opening
        }
    }

    func newestStep(for connection: UUID, opening: UUID) -> AgentChange? {
        changes.last { $0.connectionID == connection && $0.openingID == opening }
    }
}

#if DEBUG
import ArgentAgent
import ArgentRoll
import Foundation

extension AgentAutomation {
    private static let debugDevelopConnection = UUID()
    private static let lastDebugDevelop = NSMapTable<AgentState, NSUUID>.weakToStrongObjects()

    static func handle(_ command: Develop, _ argument: String, model: RollModel, service: AgentService,
                       reply: @escaping Reply) {
        let state = service.state
        let opening = model.manualGeneration
        let lastID = lastDebugDevelop.object(forKey: state) as UUID?
        let words = argument.split(whereSeparator: \.isWhitespace).map(String.init)
        switch command {
        case .ask:
            let frames: [Frame]
            switch argument {
            case "", "shown": frames = model.shownFrames
            case "selected": frames = model.selectedFrames
            case "flagged": frames = model.roll?.frames.filter { model.isFlagged($0) } ?? []
            default:
                reply("agent ask-develop", AgentCode.invalidArguments.rawValue)
                return
            }
            do {
                let job = try model.askForDevelop(frames, in: state, connectionID: debugDevelopConnection,
                                                  openingID: opening, requester: "Debug drive", checkAccess: {})
                lastDebugDevelop.setObject(job.id as NSUUID, forKey: state)
                reply("agent ask-develop", debugDevelopStatus(job))
            } catch {
                let busy = model.busyDevelopJobID(connectionID: debugDevelopConnection, openingID: opening)
                reply("agent ask-develop", error.rawValue + (error == .busy ? busy.map { " \($0.uuidString)" } ?? "" : ""))
            }
        case .answer:
            let explicitID = words.first.flatMap(UUID.init(uuidString:))
            let answer = (explicitID == nil ? words[...] : words.dropFirst()).joined(separator: " ").lowercased()
            guard let question = model.agentDevelopQuestion, question.id == (explicitID ?? lastID), question.isAsked else {
                reply("agent answer", AgentCode.jobUnknown.rawValue)
                return
            }
            switch answer {
            case "develop", "approve": question.approve()
            case "not now", "not-now", "decline": question.decline()
            default:
                reply("agent answer", AgentCode.invalidArguments.rawValue)
                return
            }
            reply("agent answer", question.job.map(debugDevelopStatus) ?? AgentCode.jobUnknown.rawValue)
        case .job:
            let id = argument.isEmpty ? lastID : UUID(uuidString: argument)
            guard let id, let job = state.jobs[id], job.connectionID == debugDevelopConnection else {
                reply("agent job", AgentCode.jobUnknown.rawValue)
                return
            }
            reply("agent job", debugDevelopStatus(job))
        }
    }

    private static func debugDevelopStatus(_ job: AgentDevelopJob) -> String {
        let object: [String: Any] = [
            "id": job.id.uuidString,
            "state": job.phase.rawValue,
            "total": job.total,
            "completed": job.completed,
            "outcomes": job.outcomes.map { outcome -> [String: Any] in
                var fields: [String: Any] = ["state": outcome.state.rawValue]
                fields["fileName"] = outcome.fileName
                fields["reason"] = outcome.reason
                return fields
            },
        ]
        let bytes = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data()
        return String(decoding: bytes, as: UTF8.self)
    }
}
#endif

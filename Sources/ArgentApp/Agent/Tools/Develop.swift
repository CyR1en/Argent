import ArgentAgent
import ArgentRoll

extension AgentToolHandler {
    static let develop = AgentToolHandler("develop") { call, context in
        try Task.checkCancellation()
        try context.checkAccess(.edits)
        let model = context.model, state = context.state
        let connection = context.connectionID, opening = context.openingID
        guard let requester = state.connections[connection]?.hostName else { throw AgentCode.notAllowed }
        guard let roll = model.roll else { throw AgentCode.noRoll }
        guard state.references.synchronize(with: model) == opening else { throw AgentCode.rollChanged }

        guard model.isDevelopEntryAvailable() else {
            let id = model.busyDevelopJobID(connectionID: connection, openingID: opening)
            return AgentToolResult(fields: id.map { ["job_id": .string($0.uuidString)] } ?? [:], code: .busy)
        }

        guard call.arguments.count == 1, case .object(let target)? = call.arguments["target"],
              case .string(let scope)? = target["scope"] else { throw AgentCode.invalidArguments }
        let frames: [Frame]
        switch scope {
        case "shown" where target.count == 1:
            frames = model.shownFrames
        case "flagged" where target.count == 1:
            frames = roll.frames.filter { model.isFlagged($0) }
        case "named" where target.count == 2:
            guard case .array(let values)? = target["frames"] else { throw AgentCode.invalidArguments }
            if values.count > AgentCatalogue.developFrameLimit {
                return AgentToolResult(fields: ["field": .string("target")], code: .tooLarge)
            }
            var named: [Frame] = []
            for value in values {
                let reference = try AgentFrameReference(value)
                do throws(AgentCode) {
                    named.append(try state.references.resolve(reference, in: model, forWrite: reference.revision != nil))
                } catch {
                    return AgentToolResult(fields: ["reference": reference.value], code: error)
                }
            }
            frames = named
        default:
            throw AgentCode.invalidArguments
        }

        guard !frames.isEmpty else { return AgentToolResult(fields: ["field": .string("target")], code: .invalidArguments) }
        guard frames.count <= AgentCatalogue.developFrameLimit else {
            return AgentToolResult(fields: ["field": .string("target")], code: .tooLarge)
        }
        try Task.checkCancellation()
        guard .now < context.deadline else { throw AgentCode.timedOut }
        let checkAccess = context.checkAccess
        do {
            let job = try model.askForDevelop(frames, in: state, connectionID: connection, openingID: opening,
                                              requester: requester) { [weak state] () throws(AgentCode) in
                // Showing the question makes the app busy. Recheck the grant without the edit admission check.
                try checkAccess(.details)
                guard let state else { throw .notAllowed }
                try state.checkGrant(connection, opening: opening, access: .edits)
            }
            return AgentToolResult(fields: ["job_id": .string(job.id.uuidString), "state": .string(job.phase.rawValue)])
        } catch AgentCode.notReady {
            return AgentResultBuilder.RefusalAdvice.restoringRoll.result
        }
    }
}

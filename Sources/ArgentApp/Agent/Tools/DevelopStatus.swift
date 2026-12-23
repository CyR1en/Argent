import ArgentAgent
import Foundation

extension AgentToolHandler {
    static let developStatus = AgentToolHandler("develop_status") { call, context in
        guard call.arguments.count == 1, case .string(let value)? = call.arguments["job_id"],
              let id = UUID(uuidString: value) else { throw AgentCode.invalidArguments }
        try context.checkAccess(.details)

        let model = context.model, state = context.state
        let job = try state.developJob(id, connectionID: context.connectionID, openingID: context.openingID)
        let byFrame = Dictionary(job.outcomes.map { ($0.frame, $0) }, uniquingKeysWith: { _, latest in latest })
        let outcomes = try model.framesToDevelop(job.outcomes.map(\.frame)).map { frame -> AgentValue in
            guard let outcome = byFrame[frame.url], var reference = state.references.reference(for: frame, in: model),
                  reference.openingID == job.openingID else { throw AgentCode.internalError }
            reference.revision = nil
            var fields: AgentObject = ["reference": reference.value, "state": .string(outcome.state.rawValue)]
            switch outcome.state {
            case .written, .alreadyDeveloped:
                if let fileName = outcome.fileName {
                    fields["file_name"] = AgentResultBuilder.label(URL(fileURLWithPath: fileName).lastPathComponent)
                }
                if outcome.reason == AgentDevelopJob.Outcome.Reason.receiptSaveFailed.rawValue {
                    fields["reason"] = .string(AgentDevelopJob.Outcome.Reason.receiptSaveFailed.rawValue)
                }
            case .failed:
                let reason = outcome.reason.flatMap(AgentDevelopJob.Outcome.Reason.init(rawValue:)) ?? .developFailed
                fields["reason"] = .string(reason.rawValue)
            case .stopped:
                break
            }
            return .object(fields)
        }
        var fields: AgentObject = [
            "job_id": .string(job.id.uuidString),
            "state": .string(job.phase.rawValue),
            "completed": .integer(Int64(job.completed)),
            "total": .integer(Int64(job.total)),
            "outcomes": .array(outcomes),
        ]
        if job.outcomes.contains(where: { $0.fileName != nil }) { fields["folder_name"] = folderName(job.destination) }
        return AgentToolResult(fields: fields)
    }
}

/// The folder's own name, never the folders above it. The home folder's name is the person's account, so it is left out.
@MainActor
private func folderName(_ folder: URL?) -> AgentValue? {
    guard let folder, folder.standardizedFileURL.path != RollModel.userHome.standardizedFileURL.path,
          folder.lastPathComponent != "/" else { return nil }
    return AgentResultBuilder.label(folder.lastPathComponent)
}

import ArgentAgent
import Foundation

extension AgentToolHandler {
    static let undo = AgentToolHandler("undo", run: applyUndo)

    private static func applyUndo(_ call: AgentCall, _ context: AgentToolContext) async throws -> AgentToolResult {
        guard call.arguments.count == 1, case .string(let value)? = call.arguments["step_id"],
              let id = UUID(uuidString: value) else { throw AgentCode.invalidArguments }

        let model = context.model, state = context.state
        var pendingSave: AgentUndoSaves?
        var results: [AgentFrameReference] = []
        var urls: [URL] = []
        do {
            let reply = try await AgentEditTransaction(context: context).run(validate: {
                guard state.references.synchronize(with: model) == context.openingID else { throw AgentCode.rollChanged }
            }, prepare: {}, commit: { _ in
                guard AgentUndoHistory.eligibleManager(in: model) != nil, let step = AgentUndoHistory.top(in: model),
                      step.change.id == id, step.change.connectionID == context.connectionID,
                      step.change.openingID == context.openingID, !step.consumed else { throw AgentCode.undoUnavailable }
                let plan = try AgentUndoHistory.plan(from: step, includeEarlier: false, in: model,
                                                    state: state, opening: context.openingID)
                try plan.before.requireRenderableRestore(in: model)
                let oldDevelopPhase = model.developPhase
                let saves = AgentUndoSaves(plan.before)
                pendingSave = saves
                let (change, rollSave) = try AgentUndoHistory.apply(.init(before: plan.after, after: plan.before), title: "Agent: Undo Edit",
                                                        saves: saves, context: context)
                step.consumed = true
                urls = change.frames
                let changedFrames = plan.before.frames
                results = try urls.map { url in
                    guard let frame = changedFrames[url], let reference = state.references.reference(for: frame, in: model),
                          reference.revision != nil else { throw AgentCode.internalError }
                    return reference
                }
                var fields: AgentObject = [
                    "outcome": .string("applied"),
                    "step_id": .string(change.id.uuidString),
                    "undone_step_id": .string(id.uuidString),
                    "develop_mark_cleared": .bool(oldDevelopPhase == .done && model.developPhase != .done),
                ]
                if let rollSave {
                    guard let revision = change.rollLook?.revisions.after else { throw AgentCode.internalError }
                    fields["roll_revision"] = .string(revision)
                    fields["roll_save"] = .string(rollSave == .saved ? "saved" : "save_failed")
                }
                return AgentToolResult(fields: fields)
            })
            let saves = await pendingSave?.outcomes(until: context.deadline) ?? [:]
            try Task.checkCancellation()
            try context.checkAccess(.details)
            var fields = reply.fields
            fields["frames"] = .array(zip(results, urls).map { reference, url in
                var fields: AgentObject = ["reference": reference.value]
                if let save = saves[url] {
                    fields["save"] = .string(save.status)
                    fields["published"] = save.published
                }
                return .object(fields)
            })
            return AgentToolResult(fields: fields)
        } catch let code as AgentCode where code == .undoUnavailable || code == .selectionWouldMove || code == .frameBusy {
            var fields = AgentResultBuilder.error(code).fields
            fields["field"] = .string("step_id")
            return AgentToolResult(fields: fields, code: code)
        }
    }
}

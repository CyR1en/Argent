import ArgentAgent
import ArgentRoll
import Foundation

extension AgentToolHandler {
    static let setFlags = AgentToolHandler("set_flags", run: applyFlags)

    private static func applyFlags(_ call: AgentCall, _ context: AgentToolContext) async throws -> AgentToolResult {
        if let issue = AgentCatalogue.flagInputError(call.arguments, stage: context.stage) { return issue }
        guard call.arguments.count == 2, case .array(let values)? = call.arguments["references"],
              (1...AgentCatalogue.flagBatchLimit).contains(values.count),
              case .bool(let flagged)? = call.arguments["flagged"] else { throw AgentCode.invalidArguments }
        let references = try values.map { value in
            guard case .object(let fields) = value, fields.count == 3 else { throw AgentCode.invalidArguments }
            let reference = try AgentFrameReference(value)
            guard reference.revision != nil else { throw AgentCode.invalidArguments }
            return reference
        }
        guard Set(references.map(\.frameID)).count == references.count else { throw AgentCode.invalidArguments }

        let model = context.model, state = context.state
        var pendingSave: AgentUndoSaves?
        var rows: [FlagOutcome] = []
        var developMarkCleared = false
        let reply = try await AgentEditTransaction(context: context).run(validate: {
            guard references.allSatisfy({ $0.openingID == context.openingID }),
                  state.references.synchronize(with: model) == context.openingID else { throw AgentCode.rollChanged }
            guard model.canChangeFlags else { throw AgentCode.appBusy }
        }, prepare: {}, commit: { _ in
            var updating: [URL: FrameFlagUpdate] = [:]
            for reference in references {
                do {
                    let frame = try state.references.resolve(reference, in: model, forWrite: true)
                    guard !model.agentFrameHasGesture(frame) else { throw AgentCode.frameBusy }
                    guard let identity = model.flagIdentity(frame) else { throw AgentCode.sourceUnavailable }
                    if model.isFlagged(frame) != flagged {
                        updating[frame.url] = FrameFlagUpdate(frame: frame, identity: identity, isOn: flagged)
                    }
                    rows.append(.frame(reference, frame: frame))
                } catch let code as AgentCode {
                    if references.count == 1 {
                        var fields = AgentResultBuilder.error(code).fields
                        fields["reference"] = reference.value
                        return AgentToolResult(fields: fields, code: code)
                    }
                    rows.append(.leftOut(reference, reason: code))
                }
            }
            guard !updating.isEmpty else { return AgentToolResult(fields: [:]) }
            guard !model.flagChangesWouldMoveSelection(Array(updating.values)) else {
                return AgentToolResult(fields: ["field": .string("flagged")], code: .selectionWouldMove)
            }

            let oldDevelopPhase = model.developPhase
            let before = AgentUndoValues(flags: updating.mapValues(\.reversed))
            let after = AgentUndoValues(flags: updating)
            let saves = AgentUndoSaves(after)
            pendingSave = saves
            let action = flagged ? "Flag" : "Unflag"
            let title = "Agent: \(action) \(RollModel.framesTitle(updating.count))"
            let (change, _) = try AgentUndoHistory.apply(.init(before: before, after: after), title: title, saves: saves, context: context)
            developMarkCleared = oldDevelopPhase == .done && model.developPhase != .done
            for index in rows.indices {
                guard case .frame(_, let frame) = rows[index], updating[frame.url] != nil else { continue }
                guard let reference = state.references.reference(for: frame, in: model), reference.revision != nil
                else { throw AgentCode.internalError }
                rows[index] = .applied(reference, url: frame.url)
            }
            return AgentToolResult(fields: ["step_id": .string(change.id.uuidString)])
        })
        guard reply.code == nil else { return reply }
        let saves = await pendingSave?.outcomes(until: context.deadline) ?? [:]
        try Task.checkCancellation()
        try context.checkAccess(.details)
        var fields = reply.fields
        fields["frames"] = .array(rows.map { $0.value(flagged: flagged, saves: saves) })
        fields["develop_mark_cleared"] = .bool(developMarkCleared)
        return AgentToolResult(fields: fields)
    }
}

private enum FlagOutcome {
    case frame(AgentFrameReference, frame: Frame)
    case applied(AgentFrameReference, url: URL)
    case leftOut(AgentFrameReference, reason: AgentCode)

    func value(flagged: Bool, saves: [URL: AgentUndoSaves.Outcome]) -> AgentValue {
        switch self {
        case .frame(let reference, _):
            .object(["reference": reference.value, "outcome": .string("unchanged"), "flagged": .bool(flagged)])
        case .applied(let reference, let url):
            .object(["reference": reference.value, "outcome": .string("applied"), "flagged": .bool(flagged),
                     "save": .string(saves[url]?.status ?? "saving")])
        case .leftOut(let reference, let code):
            .object(["reference": reference.value, "outcome": .string("left_out"), "reason": .string(code.rawValue)])
        }
    }
}

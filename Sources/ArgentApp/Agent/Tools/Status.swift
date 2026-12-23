import ArgentAgent
import ArgentCore
import ArgentRoll

extension AgentToolHandler {
    static let status = AgentToolHandler("status", requiresRestoredRoll: false) { call, context in
        guard call.arguments.isEmpty else { throw AgentCode.invalidArguments }
        try context.checkAccess(.details)
        let model = context.model
        let state = context.state
        guard let roll = model.roll, state.references.synchronize(with: model) == context.openingID else {
            throw AgentCode.rollChanged
        }
        guard case .allowed(let grant)? = state.connections[context.connectionID]?.grant else {
            throw AgentCode.notAllowed
        }
        let (look, lookRevision) = state.references.rollLook(in: model)
        guard let revision = lookRevision else { throw AgentCode.internalError }
        let stockName = model.missingRollStockName ?? model.currentStock?.displayName
        let isMonochrome = model.currentStock?.monochrome != nil
        let busy = model.agentBusyReason
        let shown = context.openFrame
        let lead = shown?.reference ?? model.selectedFrame.flatMap { state.references.reference(for: $0, in: model) }
        let openFrame: AgentValue
        if let (frame, reference) = shown {
            let adjustments = AgentReferences.committedEdit(for: frame, in: model)?.adjustments ?? .identity
            let light = ManualAdjustments.Control.allCases.map { ($0.rawValue, AgentResultBuilder.decimal(adjustments.value(for: $0))) }
            let presence = Presence.Control.allCases.map { ($0.rawValue, AgentResultBuilder.decimal(adjustments.presence.value(for: $0))) }
            openFrame = .object([
                "reference": reference.value,
                "name": AgentResultBuilder.label(frame.name),
                "light": .object(AgentObject(uniqueKeysWithValues: light)),
                "presence": .object(AgentObject(uniqueKeysWithValues: presence)),
                "edited_parts": AgentResultBuilder.editedParts(of: frame, in: model),
                "can_adjust": .bool(busy == nil && !model.agentFrameHasGesture(frame) && model.canAdjust(frame)),
            ])
        } else {
            openFrame = .null
        }
        let job = state.newestJob(for: context.connectionID, opening: context.openingID).map {
            AgentValue.object(["id": .string($0.id.uuidString), "state": .string($0.phase.rawValue),
                               "completed": .integer(Int64($0.completed)), "total": .integer(Int64($0.total))])
        }
        let step = state.newestStep(for: context.connectionID, opening: context.openingID)
        var fields: AgentObject = [
            "build": .string(state.build),
            "roll": .object([
                "opening_id": .string(context.openingID.uuidString),
                "name": AgentResultBuilder.label(model.bookmarks.roll(atPath: roll.folder.path)?.name ?? roll.name),
                "frame_count": .integer(Int64(roll.frames.count)),
                "look": .object([
                    "revision": .string(revision),
                    "stock_id": look.stockID.map(AgentValue.string) ?? .null,
                    "stock_name": AgentResultBuilder.optionalLabel(stockName),
                    "rendered_stock_id": look.renderedStockID.map(AgentValue.string) ?? .null,
                    "rated_at_stops": .integer(Int64(look.controls.ratedAt.stops)),
                    "lab_balance": .string(look.controls.labBalance.agentValue.rawValue),
                    "grain": .string(look.grain.rawValue),
                    "halation": .integer(Int64(look.halation)),
                    "monochrome_filter": isMonochrome ? .string((look.controls.monochromeFilter ?? MonochromeFilter.none).rawValue) : .null,
                    "paper_grade": isMonochrome ? .integer(Int64((look.controls.paperGrade ?? .normal).rawValue)) : .null,
                ]),
            ]),
            "open_frame": openFrame,
            "selection": .object(["count": .integer(Int64(model.selected.count)), "lead": lead?.value ?? .null]),
            "filter": .string(model.flagFilter.rawValue),
            "permissions": .object(["change_edits": .bool(grant.changeEdits), "see_previews": .bool(grant.seePreviews)]),
            "busy": busy.map { .string($0.rawValue) } ?? .null,
            "newest_step": step.map { .string($0.id.uuidString) } ?? .null,
            "newest_job": job ?? .null,
        ]
        if context.stage >= .three { fields["smart_masks"] = model.agentSmartMaskAvailability() }
        return AgentToolResult(fields: fields)
    }
}

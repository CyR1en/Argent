import ArgentAgent
import ArgentCore
import ArgentRoll

extension AgentToolHandler {
    static let resetFrames = AgentToolHandler("reset_frames") { call, context in
        if let error = AgentEditTransaction.inputError(call, stage: context.stage) { return error }
        guard let targets = call.arguments["references"]?.array else { throw AgentCode.invalidArguments }
        let references = try targets.map(AgentFrameReference.init)
        let reset = try AgentFrameReset(call.arguments)
        let model = context.model
        do {
            return try await AgentEditTransaction(context: context).runBatch(
                references, actionName: { _ in reset.actionName }, needsSettledAuto: { _ in false },
                plan: { frame in try reset.write(for: frame, in: model) }
            )
        } catch let refusal as AgentFrameEditRefusal {
            return refusal.result
        }
    }
}

extension AgentEditTransaction {
    static func inputError(_ call: AgentCall, stage: AgentStage) -> AgentToolResult? {
        guard let tool = AgentCatalogue.tools(at: stage).first(where: { $0.name == call.tool }) else {
            return AgentResultBuilder.error(.invalidArguments)
        }
        return MCPValidation.validate(.object(call.arguments), against: tool.inputSchema.json(at: stage))?.result
    }
}

private enum AgentFrameReset {
    case currentAuto, original, sameAsRoll, masks
    case part(ManualAdjustments.Parts, title: String)

    init(_ arguments: AgentObject) throws(AgentCode) {
        switch arguments["mode"]?.string {
        case "current_auto": self = .currentAuto
        case "original": self = .original
        case "same_as_roll": self = .sameAsRoll
        case "part":
            switch arguments["part"]?.string {
            case "light": self = .part(.light, title: "Light")
            case "presence": self = .part(.presence, title: "Presence")
            case "curves": self = .part(.curves, title: "Curves")
            case "lens": self = .part(.lens, title: "Lens")
            case "masks": self = .masks
            default: throw .invalidArguments
            }
        default: throw .invalidArguments
        }
    }

    var actionName: String {
        switch self {
        case .currentAuto: "Agent: Reset to Current Auto"
        case .original: "Agent: Reset to Original"
        case .sameAsRoll: "Agent: Same as Roll"
        case .masks: "Agent: Reset Masks"
        case .part(_, let title): "Agent: Reset " + title
        }
    }

    @MainActor
    func write(for frame: Frame, in model: RollModel) throws -> FrameEditWrite {
        let old = model.manualEdits[frame.url], own = model.frameControls(frame)
        switch self {
        case .sameAsRoll:
            return FrameEditWrite(frame: frame, edit: old, own: FrameControls())
        case .masks:
            let values = (old?.adjustments ?? .identity).settingMasks(.empty)
            return try model.agentFrameEdit(for: frame, values: values, own: own)
        case .part(let part, _):
            let values = (old?.adjustments ?? .identity).clearing(part)
            return try model.agentFrameEdit(for: frame, values: values, own: own)
        case .currentAuto, .original:
            if let old, !old.adjustments.removals.isEmpty { throw AgentCode.removalsPresent }
        }
        if case .currentAuto = self { return FrameEditWrite(frame: frame, edit: nil, own: own) }
        if var edit = old, edit.baseline.origin == .original {
            edit.adjustments = .identity
            edit.curveVersion = ManualRenderSettings.currentVersion
            return FrameEditWrite(frame: frame, edit: edit, own: own)
        }
        guard let stock = model.stock(for: frame), let digest = model.stockDigests[safe: model.stockIndex(for: frame)] else {
            throw AgentCode.stockMissing
        }
        guard let verified = model.manualReadySources[frame.url] else { throw AgentCode.sourceUnavailable }
        let baseline = try model.freshManualBaseline(
            for: frame, verified: verified, stock: stock, stockDigest: digest, controls: model.controls(for: frame),
            aim: PrintAim(), grain: model.grain(for: frame), origin: .original
        )
        return FrameEditWrite(frame: frame, edit: ManualEdit(adjustments: .identity, baseline: baseline), own: own)
    }
}

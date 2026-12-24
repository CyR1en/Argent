import ArgentAgent
import ArgentCore
import ArgentRoll

extension AgentToolHandler {
    static let resetFrames = AgentToolHandler("reset_frames") { call, context in
        if let error = AgentCatalogue.pasteResetInputError(call, stage: context.stage) { return error }
        guard case .array(let targets)? = call.arguments["references"] else { throw AgentCode.invalidArguments }
        let references = try targets.map(AgentFrameReference.init)
        let reset = try AgentFrameReset(call.arguments)
        let model = context.model
        do {
            return try await AgentEditTransaction(context: context).runBatch(
                references, actionName: { _ in reset.actionName }, needsSettledAuto: { _ in false },
                requiresRenderableEdit: reset.requiresRenderableEdit,
                validateCurrentEdit: { frame throws(AgentCode) in try reset.checkRemovals(in: model.manualEdits[frame.url]) },
                plan: { frame in try reset.write(for: frame, in: model) }
            )
        } catch let refusal as AgentFrameEditRefusal {
            return refusal.result
        }
    }
}

private enum AgentFrameReset {
    case currentAuto, original, sameAsRoll, masks
    case part(ManualAdjustments.Parts, title: String)

    init(_ arguments: AgentObject) throws(AgentCode) {
        switch arguments["mode"] {
        case .string("current_auto")?: self = .currentAuto
        case .string("original")?: self = .original
        case .string("same_as_roll")?: self = .sameAsRoll
        case .string("part")?:
            switch arguments["part"] {
            case .string("light")?: self = .part(.light, title: "Light")
            case .string("balance")?: self = .part(.balance, title: "Balance")
            case .string("presence")?: self = .part(.presence, title: "Presence")
            case .string("curves")?: self = .part(.curves, title: "Curves")
            case .string("lens")?: self = .part(.lens, title: "Lens")
            case .string("geometry")?: self = .part(.geometry, title: "Geometry")
            case .string("masks")?: self = .masks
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

    var requiresRenderableEdit: Bool {
        if case .currentAuto = self { return false }
        return true
    }

    func checkRemovals(in edit: ManualEdit?) throws(AgentCode) {
        switch self {
        case .currentAuto, .original:
            if let edit, !edit.adjustments.removals.isEmpty { throw .removalsPresent }
        default: break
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
        case .currentAuto:
            return FrameEditWrite(frame: frame, edit: nil, own: own)
        case .original: break
        }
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

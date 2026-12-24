import ArgentAgent
import ArgentCore
import ArgentRoll

extension AgentToolHandler {
    static let getFrame = AgentToolHandler("get_frame") { call, context in
        try context.checkAccess(.details)
        guard call.arguments.count == 1, let value = call.arguments["reference"] else { throw AgentCode.invalidArguments }
        let supplied = try AgentFrameReference(value)
        let model = context.model
        let references = context.state.references
        let frame: Frame
        do throws(AgentCode) {
            guard supplied.openingID == context.openingID else { throw AgentCode.rollChanged }
            frame = try references.resolve(supplied, in: model)
        } catch {
            return AgentToolResult(fields: ["reference": supplied.value], code: error)
        }
        try await AgentFrameLook.fillRevisions(of: [frame], until: context.deadline.advanced(by: .seconds(-1)), in: context)
        guard let roll = model.roll, let reference = references.reference(for: frame, in: model) else {
            throw AgentCode.internalError
        }

        let edit = AgentReferences.committedEdit(for: frame, in: model)
        let adjustments = edit?.adjustments ?? .identity
        let rollPath = roll.folder.canonicalPath
        let outputDimensions = frame.baseURL.canonicalPath.hasPrefix(rollPath == "/" ? rollPath : rollPath + "/")
            ? AgentGeometryCodec.outputDimensions(for: frame, geometry: adjustments.geometry)
            : .null
        let auto = model.printAims[frame.url]
        let autoState: String
        if model.measurementFailures[frame.url] != nil { autoState = "unavailable" }
        else if model.decidedAims[frame.url] != nil { autoState = "settled" }
        else { autoState = auto == nil ? "pending" : "provisional" }
        return AgentToolResult(fields: [
            "reference": reference.value,
            "name": AgentResultBuilder.label(frame.name),
            "look": frameReadLook(frame, model: model),
            "auto": .object(["state": .string(autoState), "aim": frameReadAim(auto)]),
            "starting_point": .object([
                "kind": .string((edit?.baseline.origin ?? .auto).rawValue),
                "pinned": .bool(edit != nil),
                "aim": frameReadAim(edit?.baseline.aim ?? auto),
            ]),
            "light": .object(AgentObject(uniqueKeysWithValues: ManualAdjustments.Control.allCases.map {
                ($0.rawValue, AgentResultBuilder.decimal(adjustments.value(for: $0)))
            })),
            "presence": .object(AgentObject(uniqueKeysWithValues: Presence.Control.allCases.map {
                ($0.rawValue, AgentResultBuilder.decimal(adjustments.presence.value(for: $0)))
            })),
            "balance": AgentResultBuilder.balance(adjustments.balance),
            "curves": .object(AgentObject(uniqueKeysWithValues: ToneCurves.Channel.allCases.map { channel in
                let curve = adjustments.curves.curve(for: channel)
                return (channel.rawValue, .object([
                    "points": .array(curve.points.map {
                        .object(["input": .integer(Int64($0.input)), "output": .integer(Int64($0.output))])
                    }),
                    "regions": .object(AgentObject(uniqueKeysWithValues: CurveRegion.allCases.map {
                        ($0.rawValue, AgentResultBuilder.decimal(curve.regions.value(for: $0)))
                    })),
                ]))
            })),
            "lens": frameReadLens(adjustments.lens),
            "geometry": AgentGeometryCodec.encode(adjustments.geometry),
            "output_dimensions": outputDimensions,
            "masks": .array(adjustments.masks.masks.map { mask in
                model.agentMaskRecord(mask, name: edit?.maskNotes.names[mask.id.uuidString] ?? "Mask",
                                      for: frame, stage: context.stage)
            }),
            "can_adjust": .bool(model.agentBusyReason == nil && !model.agentFrameHasGesture(frame) && model.canAdjust(frame)),
            "merged_from": .array((frame.merge.map { merge in zip(merge.members, merge.document.members).filter(\.1.isIncluded).map(\.0) } ?? [])
                .map { AgentResultBuilder.label($0.url.deletingPathExtension().lastPathComponent) }),
        ])
    }
}

@MainActor
private func frameReadLook(_ frame: Frame, model: RollModel) -> AgentValue {
    let own = model.frameControls(frame)
    let controls = model.controls(for: frame)
    let rendered = model.stock(for: frame)
    let requestedID = own.stock ?? model.missingRollStockID ?? model.currentStock?.id
    let matchesRendered = requestedID != nil && requestedID == rendered?.id
    let stockID = requestedID.flatMap { agentReadStockID($0, installed: matchesRendered) }
    let renderedID = rendered.flatMap { agentReadStockID($0.id, installed: true) }
    let installed = matchesRendered && stockID != nil
    let recorded = model.manualRecipes[frame.url]?.stock
    let name: String?
    if stockID == nil { name = nil }
    else if installed { name = rendered?.displayName }
    else if own.stock == nil { name = model.missingRollStockName }
    else { name = recorded?.id == stockID ? recorded?.displayName : nil }
    let mono = rendered?.monochrome != nil
    return .object([
        "stock": .object([
            "source": .string(own.stock == nil ? "roll" : "frame"),
            "id": stockID.map(AgentValue.string) ?? .null,
            "name": AgentResultBuilder.optionalLabel(name),
            "rendered_id": renderedID.map(AgentValue.string) ?? .null,
            "installed": .bool(installed),
        ]),
        "rated_at_stops": frameReadControl(.integer(Int64(controls.ratedAt.stops)), own: own.ratedAt != nil),
        "lab_balance": frameReadControl(.string(controls.labBalance.agentValue.rawValue), own: own.labBalance != nil),
        "grain": frameReadControl(.string(model.grain(for: frame).rawValue), own: own.grain != nil),
        "halation": frameReadControl(.integer(Int64(model.halation(for: frame))), own: own.halation != nil),
        "monochrome_filter": frameReadControl(mono ? .string((controls.monochromeFilter ?? .none).rawValue) : .null,
                                             own: own.monochromeFilter != nil),
        "paper_grade": frameReadControl(mono ? .integer(Int64((controls.paperGrade ?? .normal).rawValue)) : .null,
                                        own: own.paperGrade != nil),
    ])
}

func agentReadStockID(_ id: String, installed: Bool) -> String? {
    let candidate = installed && !id.hasPrefix(Stock.userIDPrefix) ? Stock.userIDPrefix + id : id
    return UserStockStore.isValidUserStockID(candidate) ? id : nil
}

private func frameReadControl(_ value: AgentValue, own: Bool) -> AgentValue {
    .object(["source": .string(own ? "frame" : "roll"), "value": value])
}

private func frameReadAim(_ aim: PrintAim?) -> AgentValue {
    guard let aim else { return .null }
    return .object([
        "level_stops": AgentResultBuilder.decimal(aim.level),
        "cast_stops": .object(["red": AgentResultBuilder.decimal(aim.cast.x), "green": AgentResultBuilder.decimal(aim.cast.y),
                               "blue": AgentResultBuilder.decimal(aim.cast.z)]),
        "burn_stops": AgentResultBuilder.decimal(aim.burn),
        "dodge_stops": AgentResultBuilder.decimal(aim.dodge),
    ])
}

private func frameReadLens(_ lens: LensSettings) -> AgentValue {
    var fields = AgentObject(uniqueKeysWithValues: LensSettings.Control.allCases.map {
        ($0.rawValue, AgentResultBuilder.decimal(lens.value(for: $0)))
    })
    fields["distortion_enabled"] = .bool(lens.distortion.isOn)
    fields["has_removals"] = .bool(!lens.removals.isEmpty)
    return .object(fields)
}

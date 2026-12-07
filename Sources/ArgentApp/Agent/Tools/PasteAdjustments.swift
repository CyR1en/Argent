import ArgentAgent
import ArgentCore
import ArgentRoll
import Foundation

extension AgentToolHandler {
    static let pasteAdjustments = AgentToolHandler("paste_adjustments") { call, context in
        if let error = AgentCatalogue.pasteResetInputError(call, stage: context.stage) { return error }
        let request = try AgentPasteRequest(call.arguments)
        do {
            return try await request.apply(in: context)
        } catch let refusal as AgentFrameEditRefusal {
            return refusal.result
        }
    }
}

private struct AgentPasteRequest {
    enum Source {
        case frame(AgentFrameReference)
        case preset(id: UUID, revision: String)
    }

    private static let frameParts: [String: AdjustmentParts] = [
        "light": [.light, .balance], "presence": .presence, "curves": .curve, "masks": .masks, "lens": .lens,
        "geometry": .geometry, "frame_controls": .frameControls, "film": .film,
    ]

    private static let presetParts: [String: (saved: PresetParts, paste: AdjustmentParts)] = [
        "light": (.light, [.light, .balance]), "presence": (.presence, .presence), "curves": (.curves, .curve),
        "stock": (.stock, .stock), "film_controls": (.filmControls, [.frameControls, .filmSettings]),
    ]

    let references: [AgentFrameReference]
    let source: Source
    let parts: [String]?

    init(_ arguments: AgentObject) throws(AgentCode) {
        guard case .array(let targets)? = arguments["references"],
              case .object(let object)? = arguments["source"] else {
            throw .invalidArguments
        }
        references = try targets.map { value throws(AgentCode) in try AgentFrameReference(value) }
        if let reference = object["frame"] {
            source = .frame(try AgentFrameReference(reference))
        } else if case .object(let preset)? = object["preset"],
                  case .string(let rawID)? = preset["id"], let id = UUID(uuidString: rawID),
                  case .string(let revision)? = preset["revision"] {
            source = .preset(id: id, revision: revision)
        } else {
            throw .invalidArguments
        }
        if case .array(let values)? = arguments["parts"] {
            parts = try values.map { value throws(AgentCode) in
                guard case .string(let name) = value else { throw .invalidArguments }
                return name
            }
        } else {
            parts = nil
        }
    }

    @MainActor
    func apply(in context: AgentToolContext) async throws -> AgentToolResult {
        try Task.checkCancellation()
        try context.checkAccess(.edits)
        let model = context.model
        let carried: AdjustmentParts
        var clipboard: AdjustmentsClipboard
        let stockID: String?
        let sourceFrame: Frame?
        switch source {
        case .frame(let reference):
            guard !references.contains(where: { $0.frameID == reference.frameID && $0.openingID == reference.openingID }) else {
                throw AgentFrameEditRefusal(code: .invalidArguments, fields: [
                    "field": .string("references"), "reference": reference.value,
                ])
            }
            let frame = try resolveSource(reference, in: context)
            sourceFrame = frame
            clipboard = model.clipboard(of: frame)
            if let parts {
                carried = try requestedParts(parts, available: Self.frameParts).intersection(clipboard.parts)
            } else {
                carried = .all
            }
            stockID = carried.contains(.film) ? clipboard.frameControls.stock ?? model.missingRollStockID : nil
        case .preset(let id, let revision):
            let preset = try resolvePreset(id: id, revision: revision, in: model)
            sourceFrame = nil
            let available = Self.presetParts.filter { preset.includedParts.contains($0.value.saved) }.mapValues(\.paste)
            // A preset's saved empty values also replace the destination's values.
            if let parts {
                carried = try requestedParts(parts, available: Self.presetParts.mapValues(\.paste))
                    .intersection(available.values.reduce([]) { $0.union($1) })
            } else {
                carried = available.values.reduce([]) { $0.union($1) }
            }
            clipboard = AdjustmentsClipboard(
                source: URL(fileURLWithPath: "/"), sourceName: preset.name, origin: preset.origin ?? .auto,
                adjustments: preset.adjustments, maskNotes: .none,
                frameControls: FrameControls(
                    ratedAt: preset.ratedAt, labBalance: preset.labBalance, stock: preset.baseStockID, grain: preset.grain,
                    halation: preset.halation, monochromeFilter: preset.monochromeFilter, paperGrade: preset.paperGrade
                )
            )
            stockID = carried.contains(.stock) ? preset.baseStockID : nil
        }
        let stockRevision = try stockID.map { try revision(ofStock: $0, in: model) }
        let isWholePaste = parts == nil && carried == .all
        let copiesMasks = carried.contains(.masks) && !clipboard.adjustments.masks.isEmpty
        var masks: PastedMasks?
        var aims: [URL: PrintAim]?
        var pendingByFrame: [UUID: [UUID]] = [:]
        func needsSettledAuto(_ frame: Frame) -> Bool {
            let edit = model.manualEdits[frame.url]
            let origin = carried.contains(.light) ? clipboard.origin : edit?.baseline.origin ?? .auto
            guard !carried.isEmpty, origin == .auto,
                  isWholePaste || edit == nil || edit?.baseline.origin == .original else { return false }
            let values = (edit?.adjustments ?? .identity).setting(carried.values, from: clipboard.adjustments)
            let hasMasks = carried.contains(.masks) ? copiesMasks : !values.masks.isEmpty
            return !values.settingMasks(.empty).isIdentity || hasMasks
        }

        func validateSource() throws {
            if let stockID, try revision(ofStock: stockID, in: model) != stockRevision {
                throw sourceRefusal(.stockChanged)
            }
            switch source {
            case .frame(let reference): _ = try resolveSource(reference, in: context)
            case .preset(let id, let revision): _ = try resolvePreset(id: id, revision: revision, in: model)
            }
        }

        @MainActor func prepareMasks() async throws {
            try Task.checkCancellation()
            if copiesMasks, let sourceFrame, case .frame(let reference) = source {
                _ = await model.films?.lensFile(for: sourceFrame)
                try Task.checkCancellation()
                clipboard = model.clipboard(of: try resolveSource(reference, in: context))
            }
            do {
                let prepared = try await model.pastedMasks(of: clipboard)
                try Task.checkCancellation()
                masks = prepared
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw sourceRefusal(.notReady)
            }
        }

        func write(for frame: Frame) throws -> FrameEditWrite {
            guard !carried.isEmpty else {
                return FrameEditWrite(frame: frame, edit: model.manualEdits[frame.url], own: model.frameControls(frame))
            }
            if aims == nil {
                let targets = references.compactMap { reference -> Frame? in
                    guard let target = try? context.state.references.resolve(reference, in: model, forWrite: true),
                          !model.agentFrameHasGesture(target)
                    else { return nil }
                    return target
                }
                let draft = model.preflightPaste(clipboard, carried: carried, masks: masks,
                                                 isWholePaste: isWholePaste, on: targets) { frame, edit, own in
                    model.canCommitAgentOwnChange(for: frame, edit: edit, own: own)
                }
                aims = draft.pinningTargets.isEmpty
                    ? [:]
                    : model.autoAims(applying: draft.proposedControls, pinning: draft.pinningTargets)
            }
            let pasted: (edit: ManualEdit?, own: FrameControls)
            switch model.pasted(
                clipboard, carried: carried, masks: masks, autoAims: aims ?? [:], isWholePaste: isWholePaste, on: frame
            ) {
            case .success(let plan): pasted = plan
            case .failure(let refusal):
                if case .maskCompilerNeedsBaselineUpdate? = refusal.cause {
                    throw AgentResultBuilder.FrameReadiness.baselineUpdateNeeded.refusal
                }
                throw AgentCode.notReady
            }
            if copiesMasks, let reference = context.state.references.reference(for: frame, in: model),
               let edit = pasted.edit {
                pendingByFrame[reference.frameID] = edit.adjustments.masks.masks
                    .filter { !$0.pendingSmart.isEmpty }.map(\.id)
            }
            return FrameEditWrite(frame: frame, edit: pasted.edit, own: pasted.own)
        }

        let prepare: (@MainActor () async throws -> Void)? = carried.contains(.masks) ? prepareMasks : nil
        let result = try await AgentEditTransaction(context: context).runBatch(
            references, actionName: { count in "Agent: Paste Adjustments to \(count) \(count == 1 ? "Frame" : "Frames")" },
            needsMaskGeometry: copiesMasks, needsAutoDescriptors: !carried.intersection([.film, .frameControls, .stock]).isEmpty,
            needsSettledAuto: needsSettledAuto, validate: validateSource, prepare: prepare, plan: write
        )
        return reportingPendingMasks(in: result, copied: pendingByFrame, context: context)
    }

    private func requestedParts(_ names: [String], available: [String: AdjustmentParts]) throws -> AdjustmentParts {
        var parts: AdjustmentParts = []
        for name in names {
            guard let part = available[name] else {
                throw AgentFrameEditRefusal(code: .invalidArguments, fields: ["field": .string("parts")])
            }
            parts.formUnion(part)
        }
        return parts
    }

    @MainActor
    private func resolveSource(_ reference: AgentFrameReference, in context: AgentToolContext) throws -> Frame {
        let model = context.model
        let frame: Frame
        do throws(AgentCode) {
            guard reference.openingID == context.openingID else { throw .rollChanged }
            frame = try context.state.references.resolve(reference, in: model, forWrite: true)
            guard !model.agentFrameHasGesture(frame) else { throw .frameBusy }
        } catch {
            throw sourceRefusal(error)
        }
        if model.manualPreparationErrors[frame.url] != nil
            || (model.manualLoaded.contains(frame.url) && model.adjustmentIssue(for: frame) != nil) {
            var refusal = model.agentAdjustmentRefusal(for: frame)
            refusal.fields["field"] = .string("source")
            refusal.fields["reference"] = reference.value
            throw refusal
        }
        guard model.manualLoaded.contains(frame.url) else { throw sourceRefusal(.notReady) }
        return frame
    }

    @MainActor
    private func resolvePreset(id: UUID, revision: String, in model: RollModel) throws -> UserPreset {
        guard let preset = model.lookPresets.first(where: { $0.id == id }) else { throw sourceRefusal(.presetMissing) }
        guard let current = AgentReferences.presetRevision(preset) else { throw sourceRefusal(.internalError) }
        guard current == revision else { throw sourceRefusal(.presetChanged) }
        return preset
    }

    @MainActor
    private func revision(ofStock id: String, in model: RollModel) throws -> String {
        guard let index = model.installedStocks.firstIndex(where: { $0.id == id }) else {
            throw sourceRefusal(.stockMissing)
        }
        guard let revision = AgentReferences.stockRevision(model.installedStocks[index], renderDigest: model.stockDigests[safe: index])
        else { throw sourceRefusal(.internalError) }
        return revision
    }

    private func sourceRefusal(_ code: AgentCode) -> AgentFrameEditRefusal {
        if code == .internalError { return AgentFrameEditRefusal(code: code) }
        var fields: AgentObject = ["field": .string("source")]
        if case .frame(let reference) = source { fields["reference"] = reference.value }
        return AgentFrameEditRefusal(code: code, fields: fields)
    }

    @MainActor
    private func reportingPendingMasks(in result: AgentToolResult, copied: [UUID: [UUID]],
                                       context: AgentToolContext) -> AgentToolResult {
        guard !copied.isEmpty, case .array(let outcomes)? = result.fields["outcomes"] else { return result }
        var fields = result.fields
        fields["outcomes"] = .array(outcomes.map { outcome in
            guard case .object(var values) = outcome, values["outcome"] == .string("applied"),
                  let value = values["reference"], let reference = try? AgentFrameReference(value),
                  let ids = copied[reference.frameID],
                  let frame = try? context.state.references.resolve(reference, in: context.model)
            else { return outcome }
            let pending = context.model.masks(for: frame).filter { ids.contains($0.id) }.flatMap { mask in
                mask.pendingSmart.map { kind in
                    AgentValue.object([
                        "id": .string(mask.id.uuidString), "kind": .string(kind.rawValue), "state": .string("pending"),
                    ])
                }
            }
            if !pending.isEmpty { values["pending_masks"] = .array(pending) }
            return .object(values)
        })
        return AgentToolResult(fields: fields)
    }
}

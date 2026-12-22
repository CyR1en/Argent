import ArgentAgent
import ArgentCore
import ArgentRoll
import Foundation

extension AgentToolHandler {
    static func maskHandler(_ name: String, operation: AgentMaskEdit.Operation) -> AgentToolHandler {
        AgentToolHandler(name) { call, context in
            guard context.stage >= .three else { throw AgentCode.invalidArguments }
            if let error = AgentCatalogue.maskInputError(call.arguments, tool: name) { return error }
            do {
                let request = try AgentMaskEdit(operation, arguments: call.arguments)
                return try await request.run(in: context)
            } catch let refusal as AgentFrameEditRefusal {
                return refusal.result
            }
        }
    }
}

struct AgentMaskEdit {
    enum Operation { case add, update, delete }

    private enum Placement {
        case linear(MaskShape.LinearGradient)
        case radial(MaskShape.RadialGradient)
        case smart(SmartKind)

        init(_ arguments: AgentObject) throws {
            switch arguments["kind"]?.maskString {
            case "linear":
                self = .linear(.init(full: try Self.point(arguments["full"]), zero: try Self.point(arguments["zero"])))
            case "radial":
                guard let a = arguments["semi_axis_a"]?.maskNumber, let b = arguments["semi_axis_b"]?.maskNumber else {
                    throw AgentCode.invalidArguments
                }
                self = .radial(.init(center: try Self.point(arguments["center"]), semiAxisA: a, semiAxisB: b,
                    angle: (arguments["angle_degrees"]?.maskNumber ?? 0) * .pi / 180,
                    feather: arguments["feather"]?.maskNumber ?? 50))
            case let kind?:
                guard let smart = SmartKind(rawValue: kind) else { throw AgentCode.invalidArguments }
                self = .smart(smart)
            default: throw AgentCode.invalidArguments
            }
        }

        var title: String {
            switch self {
            case .linear: MaskEditor.Tool.linear.title
            case .radial: MaskEditor.Tool.radial.title
            case .smart(let kind): kind.title
            }
        }

        var smartKind: SmartKind? {
            if case .smart(let kind) = self { return kind }
            return nil
        }

        func shape(extent: MaskPoint?, geometry: LensGeometry?) throws -> MaskShape {
            if case .smart(let kind) = self { return .smart(SmartSelection(kind: kind)) }
            guard let extent, let geometry else { throw AgentCode.notReady }
            func scale(_ point: MaskPoint) -> MaskPoint { .init(x: point.x * extent.x, y: point.y * extent.y) }
            switch self {
            case .linear(var gradient):
                gradient.full = scale(gradient.full)
                gradient.zero = scale(gradient.zero)
                gradient.geometry = geometry
                let span = hypot(Double(gradient.full.x) - Double(gradient.zero.x),
                                 Double(gradient.full.y) - Double(gradient.zero.y))
                guard span >= Double(MaskSpace.minimumExtent) else {
                    throw AgentFrameEditRefusal(code: .invalidArguments, fields: ["field": .string("zero")])
                }
                return .linear(gradient)
            case .radial(var gradient):
                gradient.center = scale(gradient.center)
                gradient.geometry = geometry
                return .radial(gradient)
            case .smart(let kind): return .smart(SmartSelection(kind: kind))
            }
        }

        private static func point(_ value: AgentValue?) throws -> MaskPoint {
            guard let point = value?.maskObject, let x = point["x"]?.maskNumber, let y = point["y"]?.maskNumber else {
                throw AgentCode.invalidArguments
            }
            return MaskPoint(x: x, y: y)
        }
    }

    private let operation: Operation
    private let reference: AgentFrameReference
    private let id: UUID
    private let placement: Placement?
    private let arguments: AgentObject
    private let name: String?

    init(_ operation: Operation, arguments: AgentObject) throws {
        self.operation = operation
        self.arguments = arguments
        guard let target = arguments["reference"] else { throw AgentCode.invalidArguments }
        reference = try AgentFrameReference(target)
        switch operation {
        case .add:
            placement = try Placement(arguments)
            id = UUID()
        case .update, .delete:
            placement = nil
            guard let string = arguments["mask_id"]?.maskString, let id = UUID(uuidString: string) else {
                throw AgentCode.invalidArguments
            }
            self.id = id
        }
        name = arguments["name"]?.maskString?.trimmingCharacters(in: .whitespacesAndNewlines)
        if name?.isEmpty == true {
            throw AgentFrameEditRefusal(code: .invalidArguments, fields: ["field": .string("name")])
        }
    }

    @MainActor
    func run(in context: AgentToolContext) async throws -> AgentToolResult {
        let model = context.model
        let jobs = placement?.smartKind == nil ? nil : model.agentMaskJobs
        jobs?.placed.insert(id)
        var target: Frame?
        defer {
            if target.flatMap({ model.mask(id, for: $0) }) == nil { jobs?.placed.remove(id) }
        }
        var extent: MaskPoint?
        var record: AgentValue?
        let needsGeometry = placement != nil && placement?.smartKind == nil
        let captureGeometry: (@MainActor () async throws -> Void)?
        if needsGeometry {
            captureGeometry = {
                try Task.checkCancellation()
                guard let frame = target, let picture = await model.films?.lensFile(for: frame)?.picture else {
                    throw AgentCode.notReady
                }
                try Task.checkCancellation()
                let native = picture.extent
                extent = frame.info.isPortrait ? MaskPoint(x: native.y, y: native.x) : native
            }
        } else { captureGeometry = nil }

        do {
            let batch = try await AgentEditTransaction(context: context).runBatch([reference], actionName: { _ in actionName },
                waitForSave: placement?.smartKind == nil,
                needsSettledAuto: { model.manualEdits[$0.url] == nil },
                validate: {
                    guard reference.openingID == context.openingID else { throw AgentCode.rollChanged }
                    let frame = try context.state.references.resolve(reference, in: model, forWrite: true)
                    guard !model.agentFrameHasGesture(frame) else { throw AgentCode.frameBusy }
                    try validateTarget(frame, in: model)
                    target = frame
                }, prepare: captureGeometry,
                onRegistered: { step in
                    guard let frame = target, let kind = placement?.smartKind else { return }
                    let key = SmartMasks.RunKey(frame: frame.url, mask: id)
                    AgentUndoHistory.registerDeferredCompletion(for: frame, step: step, in: context) { model, complete in
                        guard model.mask(key.mask, for: frame)?.pendingSmart.contains(kind) == true else { return }
                        model.agentMaskJobs.completions[key] = complete
                    }
                }, plan: { frame in
                    try plan(for: frame, in: model, extent: extent, record: &record)
                })
            return try result(from: batch, mask: record)
        } catch let refusal as AgentFrameEditRefusal {
            return AgentFrameEditRefusal(code: refusal.code,
                fields: refusal.fields.merging(["reference": reference.value]) { original, _ in original }).result
        } catch let code as AgentCode {
            let busy = code == .appBusy || code == .developing ? model.agentBusyReason : nil
            var fields = AgentResultBuilder.error(code, busy: busy).fields
            fields["reference"] = reference.value
            return AgentToolResult(fields: fields, code: code)
        }
    }

    private var actionName: String {
        switch operation {
        case .add: return "Agent: Add \(placement?.title ?? "Mask") Mask"
        case .delete: return "Agent: Delete Mask"
        case .update:
            if arguments.count == 3 {
                if name != nil { return "Agent: Rename Mask" }
                if arguments["invert"] != nil { return "Agent: Invert Mask" }
                if let enabled = arguments["enabled"]?.maskBool { return enabled ? "Agent: Turn Mask On" : "Agent: Turn Mask Off" }
            }
            return "Agent: Update Mask"
        }
    }

    @MainActor
    private func validateTarget(_ frame: Frame, in model: RollModel) throws {
        if let placement {
            guard model.masks(for: frame).count < MaskSet.maximumMasks else { throw AgentCode.maskLimit }
            guard model.maskCompilerGate(for: frame) != .needsUpdate else {
                throw model.agentAdjustmentRefusal(for: frame)
            }
            if let smart = placement.smartKind {
                switch model.smartAvailability(smart) {
                case .available: break
                case .needsModels: throw AgentFrameEditRefusal(code: .modelsMissing, fields: ["field": .string("kind")])
                case .unavailable: throw AgentFrameEditRefusal(code: .notReady, fields: ["field": .string("kind")])
                }
            }
        } else {
            guard let mask = model.mask(id, for: frame) else {
                throw AgentFrameEditRefusal(code: .unknownReference, fields: ["field": .string("mask_id")])
            }
            if arguments["invert"] != nil, mask.components.count != 1 {
                throw AgentFrameEditRefusal(code: .invalidArguments, fields: ["field": .string("invert")])
            }
        }
    }

    @MainActor
    private func plan(for frame: Frame, in model: RollModel, extent: MaskPoint?, record: inout AgentValue?) throws -> FrameEditWrite {
        let current = model.manualAdjustments(for: frame)
        var values: ManualAdjustments
        var nameToSave: String?
        switch operation {
        case .add:
            guard let placement else { throw AgentCode.internalError }
            let geometry = extent.flatMap { _ in model.maskLens(for: frame, settings: current.lens)?.picture }
            let shape = try placement.shape(extent: extent, geometry: geometry)
            let mask = try patch(Mask(id: id, components: [MaskComponent(shape: shape)]))
            let label = name ?? model.nextMaskName(placement.title, for: frame)
            values = try model.adjustmentsAddingMask(mask, for: frame)
            record = model.agentMaskRecord(mask, name: label, for: frame)
            nameToSave = label
        case .update:
            guard let existing = model.mask(id, for: frame) else { throw AgentCode.unknownReference }
            let mask = try patch(existing)
            let beforeName = model.maskName(id, for: frame)
            if let name, name != beforeName { nameToSave = name }
            values = try current.settingMasks(current.masks.replacing(mask))
            record = model.agentMaskRecord(mask, name: name ?? beforeName, for: frame)
        case .delete:
            values = try current.settingMasks(current.masks.removing(id))
        }
        let write = try model.agentFrameEdit(for: frame, values: values, own: model.frameControls(frame))
        var edit = write.edit
        if operation == .add { edit?.curveVersion = model.curveVersionAddingMask(for: frame) }
        if let nameToSave { edit?.maskNotes.names[id.uuidString] = nameToSave }
        return FrameEditWrite(frame: frame, edit: edit, own: write.own)
    }

    private func patch(_ existing: Mask) throws -> Mask {
        var mask = existing
        if let enabled = arguments["enabled"]?.maskBool { mask.isEnabled = enabled }
        if let invert = arguments["invert"]?.maskBool { mask.components[0].invert = invert }
        if let amount = arguments["amount"]?.maskNumber { mask.amount = amount / 100 }
        if let light = arguments["light"]?.maskObject {
            for control in ManualAdjustments.Control.allCases {
                if let value = light[control.rawValue]?.maskNumber {
                    mask.adjustments = try mask.adjustments.setting(control, to: value)
                }
            }
        }
        if let balance = arguments["balance"]?.maskObject {
            if let warmth = balance["warmth"]?.maskNumber { mask.balance.warmth = warmth }
            if let magenta = balance["magenta"]?.maskNumber { mask.balance.magenta = magenta }
        }
        return mask
    }

    private func result(from batch: AgentToolResult, mask: AgentValue?) throws -> AgentToolResult {
        if batch.code != nil { return batch }
        guard case .array(let outcomes) = batch.fields["outcomes"], let outcome = outcomes.first?.maskObject else {
            throw AgentCode.internalError
        }
        if let code = outcome["code"]?.maskString.flatMap(AgentCode.init(rawValue:)) {
            var fields = outcome
            fields["outcome"] = nil
            return AgentToolResult(fields: fields, code: code)
        }
        var fields = outcome
        fields["mask_id"] = .string(id.uuidString)
        fields["mask"] = mask
        fields["step_id"] = batch.fields["step_id"]
        if placement?.smartKind != nil, mask?.maskObject?["state"] == .string("pending") {
            fields["next"] = .string("Argent is still making the mask. Call get_frame to see when it is ready. Edit › Undo removes it now. If this is still the latest edit, the undo tool can take it back once it is filled.")
        }
        return AgentToolResult(fields: fields)
    }
}

@MainActor
final class AgentMaskJobs {
    var placed: Set<UUID> = []
    var completions: [SmartMasks.RunKey: AgentUndoHistory.DeferredFrameCompletion] = [:]
}

extension RollModel {
    var agentMaskJobs: AgentMaskJobs { agentEdits.part(AgentMaskJobs.self, make: AgentMaskJobs.init) }

    func agentSmartMaskAvailability() -> AgentValue {
        .object(AgentObject(uniqueKeysWithValues: SmartKind.allCases.map { kind in
            let status: String
            switch smartAvailability(kind) {
            case .available: status = "available"
            case .needsModels: status = maskModels.isRunning ? "downloading" : "models_missing"
            case .unavailable: status = "unavailable"
            }
            return (kind.rawValue, .string(status))
        }))
    }

    func agentMaskRecord(_ mask: Mask, name: String, for frame: Frame, stage: AgentStage = .three) -> AgentValue {
        let run = smartMasks.run(.init(frame: frame.url, mask: mask.id))
        let damaged = maskSeedDamage[frame.url] ?? []
        func missing(_ raster: RasterRef) -> Bool { damaged.contains(raster.id) || !maskSeedStore.contains(raster.id) }
        var states: [String] = []
        let components: [AgentValue] = mask.components.map { component in
            let kind: String, state: String
            switch component.shape {
            case .linear: kind = "linear"; state = "ready"
            case .radial: kind = "radial"; state = "ready"
            case .brush(let brush):
                kind = "brush"
                state = brush.strokes.contains { $0.measured.map { missing($0.raster) } ?? false } ? "unavailable" : "ready"
            case .smart(let smart):
                kind = smart.kind.rawValue
                switch run?.kind == smart.kind ? run?.state : nil {
                case .working: state = "pending"
                case .empty: state = "empty"
                case .failed: state = "failed"
                case .updateFoundNothing, nil:
                    state = smart.raster.map { missing($0) ? "unavailable" : "ready" } ?? "pending"
                }
            }
            states.append(state)
            return .object(["kind": .string(kind), "operation": .string(component.operation.rawValue),
                            "invert": .bool(component.invert), "state": .string(state)])
        }
        let state = ["pending", "failed", "empty", "unavailable"].first(where: states.contains) ?? "ready"
        let summary: AgentObject = [
            "id": .string(mask.id.uuidString), "name": AgentResultBuilder.label(name), "enabled": .bool(mask.isEnabled),
            "state": .string(state),
        ]
        guard stage >= .three else { return .object(summary) }
        return .object(summary.merging([
            "amount": .number(min((AgentResultBuilder.double(mask.amount) * 1e8).rounded() / 1e6, 200)),
            "light": .object(AgentObject(uniqueKeysWithValues: ManualAdjustments.Control.allCases.map {
                ($0.rawValue, AgentResultBuilder.decimal(mask.adjustments.value(for: $0)))
            })),
            "balance": .object(["warmth": AgentResultBuilder.decimal(mask.balance.warmth), "magenta": AgentResultBuilder.decimal(mask.balance.magenta)]),
            "components": .array(components),
        ]) { _, detail in detail })
    }
}

private extension AgentValue {
    var maskObject: AgentObject? {
        if case .object(let fields) = self { return fields }
        return nil
    }

    var maskString: String? {
        if case .string(let string) = self { return string }
        return nil
    }

    var maskBool: Bool? {
        if case .bool(let value) = self { return value }
        return nil
    }

    var maskNumber: Float? {
        switch self {
        case .integer(let number): Float(number)
        case .number(let number): Float(number)
        default: nil
        }
    }
}

import ArgentAgent
import ArgentCore
import ArgentRoll
import Foundation

extension AgentToolHandler {
    static let adjustFrames = AgentToolHandler("adjust_frames", run: adjustOpenFrame)

    private static func adjustOpenFrame(_ call: AgentCall, _ context: AgentToolContext) async throws -> AgentToolResult {
        let request: OpenFrameAdjustment
        do {
            request = try OpenFrameAdjustment(call.arguments)
        } catch let violation as OpenFrameAdjustment.RangeViolation {
            var fields = AgentResultBuilder.error(.outOfRange).fields
            fields["field"] = .string(violation.field)
            return AgentToolResult(fields: fields, code: .outOfRange)
        }

        do {
            return try await applyOpenFrameAdjustment(request, context: context)
        } catch let code as AgentCode {
            switch code {
            case .rollChanged, .unknownReference, .editChanged, .notReady, .timedOut,
                 .sourceUnavailable, .frameBusy, .noFrameOpen, .frameNotOpen:
                var fields = AgentResultBuilder.error(code).fields
                fields["reference"] = request.reference.value
                return AgentToolResult(fields: fields, code: code)
            default:
                throw code
            }
        }
    }

    private static func applyOpenFrameAdjustment(_ request: OpenFrameAdjustment,
                                                 context: AgentToolContext) async throws -> AgentToolResult {
        let model = context.model
        let transaction = AgentEditTransaction(context: context)
        var admitted = false
        let receipt = AsyncStream<ManualSaveOutcome>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let reply = try await transaction.run(validate: {
            _ = try transaction.openFrame(request.reference, afterAdmission: admitted)
            admitted = true
        }, prepare: {
            try await transaction.waitForOpenFrame(request.reference)
        }, commit: { frame in
            guard !model.isRestoringManual, model.canAdjust(frame) else { throw AgentCode.notReady }
            let before = model.manualAdjustments(for: frame)
            let after = try request.applying(to: before)
            guard before != after else { return request.result(values: before, reference: request.reference, step: nil) }

            let id = UUID(), actionName = request.actionName
            try transaction.withUndoGroup {
                model.commitAgentManualEdit(after, for: frame, actionName: actionName) { outcome in
                    receipt.continuation.yield(outcome)
                    receipt.continuation.finish()
                }
            }
            guard let reference = context.state.references.reference(for: frame, in: model),
                  let beforeRevision = request.reference.revision, let afterRevision = reference.revision
            else { throw AgentCode.internalError }
            let revisions = AgentChange.Revisions(before: beforeRevision, after: afterRevision)
            context.state.changes.append(AgentChange(id: id, connectionID: context.connectionID,
                openingID: context.openingID, title: actionName, frames: [frame.url], revisions: [frame.url: revisions]))
            return request.result(values: model.manualAdjustments(for: frame), reference: reference, step: id)
        })
        guard reply.fields["step_id"] != nil else { return reply }

        try context.checkAccess(.details)
        let deadline = context.deadline, outcomes = receipt.stream
        let save = await withTaskGroup(of: ManualSaveOutcome?.self) { group in
            group.addTask {
                var iterator = outcomes.makeAsyncIterator()
                return await iterator.next()
            }
            group.addTask {
                try? await ContinuousClock().sleep(until: deadline)
                return nil
            }
            let first = await group.next()
            group.cancelAll()
            return first ?? nil
        }
        try Task.checkCancellation()
        try context.checkAccess(.details)
        var fields = reply.fields
        switch save {
        case .saved(let published):
            fields["save"] = .string("saved")
            fields["published"] = .bool(published)
        case .failed:
            fields["save"] = .string("save_failed")
            fields["published"] = .bool(false)
        case nil:
            fields["save"] = .string("saving")
            fields["published"] = .null
        }
        return AgentToolResult(fields: fields)
    }
}

private struct OpenFrameAdjustment {
    struct RangeViolation: Error {
        let field: String
    }

    let reference: AgentFrameReference
    let light: [String: Float]
    let presence: [String: Float]

    init(_ arguments: AgentObject) throws {
        guard arguments.keys.allSatisfy({ ["reference", "light", "presence"].contains($0) }),
              let value = arguments["reference"], case .object(let fields) = value, fields.count == 3
        else { throw AgentCode.invalidArguments }
        reference = try AgentFrameReference(value)
        guard reference.revision != nil else { throw AgentCode.invalidArguments }
        light = try Self.values(in: arguments, group: "light", limits: AgentCatalogue.lightLimits)
        presence = try Self.values(in: arguments, group: "presence", limits: AgentCatalogue.presenceLimits)
        guard !light.isEmpty || !presence.isEmpty else { throw AgentCode.invalidArguments }
    }

    private static func values(in arguments: AgentObject, group: String, limits: [String: Int64]) throws -> [String: Float] {
        guard let value = arguments[group] else { return [:] }
        guard case .object(let fields) = value, !fields.isEmpty else { throw AgentCode.invalidArguments }
        var values: [String: Float] = [:]
        for key in fields.keys.sorted() {
            guard let limit = limits[key] else { throw AgentCode.invalidArguments }
            let number: Double
            switch fields[key] {
            case .integer(let value): number = Double(value)
            case .number(let value): number = value
            default: throw AgentCode.invalidArguments
            }
            guard (-Double(limit)...Double(limit)).contains(number) else {
                throw RangeViolation(field: "arguments.\(group).\(key)")
            }
            values[key] = Float(number)
        }
        return values
    }

    func applying(to current: ManualAdjustments) throws -> ManualAdjustments {
        var values = current
        for control in ManualAdjustments.Control.allCases {
            if let value = light[control.rawValue] { values = try values.setting(control, to: value) }
        }
        for control in Presence.Control.allCases {
            if let value = presence[control.rawValue] {
                values = values.settingPresence(try values.presence.setting(control, to: value))
            }
        }
        return values
    }

    var actionName: String {
        let lightControl = ManualAdjustments.Control.allCases.first { light[$0.rawValue] != nil }
        let presenceControl = Presence.Control.allCases.first { presence[$0.rawValue] != nil }
        let group: String
        switch (light.count, presence.count) {
        case (1, 0): group = lightControl?.title ?? "Light"
        case (0, 1): group = presenceControl?.title ?? "Presence"
        case (_, 0): group = "Light"
        case (0, _): group = "Presence"
        default: group = "Light and Presence"
        }
        return "Agent: \(group) on 1 Frame"
    }

    func result(values: ManualAdjustments, reference: AgentFrameReference, step: UUID?) -> AgentToolResult {
        let light = ManualAdjustments.Control.allCases.map { ($0.rawValue, AgentValue.number(Double(values.value(for: $0)))) }
        let presence = Presence.Control.allCases.map { ($0.rawValue, AgentValue.number(Double(values.presence.value(for: $0)))) }
        var fields: AgentObject = [
            "reference": reference.value,
            "outcome": .string(step == nil ? "unchanged" : "applied"),
            "light": .object(AgentObject(uniqueKeysWithValues: light)),
            "presence": .object(AgentObject(uniqueKeysWithValues: presence)),
        ]
        fields["step_id"] = step.map { .string($0.uuidString) }
        return AgentToolResult(fields: fields)
    }
}

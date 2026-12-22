import ArgentAgent
import ArgentCore
import ArgentRoll
import Foundation
import os

enum AgentResultBuilder {
    private static let log = Logger(subsystem: "camera.argent.Argent", category: "agents")

    static func label(_ value: String, maximum: Int = AgentCatalogue.resultLabelMaximum) -> AgentValue {
        .string(singleLine(value, maximum: maximum))
    }

    static func singleLine(_ value: String, maximum: Int) -> String {
        var line = ""
        for scalar in value.unicodeScalars.prefix(max(0, maximum)) {
            switch scalar.properties.generalCategory {
            case .control, .lineSeparator, .paragraphSeparator:
                line.append(" ")
            case .format:
                continue
            default:
                line.unicodeScalars.append(scalar)
            }
        }
        return line
    }

    /// A setting as the decimal it was set to: 0.1, where its Float widens to 0.10000000149011612.
    static func decimal(_ value: Float) -> AgentValue { .number(double(value)) }

    static func double(_ value: Float) -> Double { Double(value.description) ?? Double(value) }

    static func balance(_ balance: PrintBalance) -> AgentValue {
        .object(AgentObject(uniqueKeysWithValues: PrintBalance.Control.allCases.map { ($0.rawValue, decimal(balance.value(for: $0))) }))
    }

    /// The parts of a frame's committed edit and its own look, named without their values.
    @MainActor
    static func editedParts(of frame: Frame, in model: RollModel) -> AgentValue {
        var parts: Set<AgentEditedPart> = []
        if let edit = AgentReferences.committedEdit(for: frame, in: model) {
            if edit.baseline.origin == .original { parts.insert(.startingPoint) }
            let held = edit.adjustments.heldParts
            let named: [(ManualAdjustments.Parts, AgentEditedPart)] = [
                (.light, .light), (.presence, .presence), (.balance, .balance), (.curves, .curves), (.lens, .lens), (.geometry, .geometry),
            ]
            for (part, name) in named where held.contains(part) { parts.insert(name) }
            if !edit.adjustments.lens.removals.isEmpty { parts.insert(.removals) }
            if !edit.adjustments.masks.masks.isEmpty { parts.insert(.masks) }
        }
        if !model.frameControls(frame).isEmpty { parts.insert(.look) }
        return .array(AgentEditedPart.allCases.filter(parts.contains).map { .string($0.rawValue) })
    }

    static func optionalLabel(_ value: String?) -> AgentValue { value.map { label($0) } ?? .null }

    enum RefusalAdvice: String {
        case restoringRoll = "Argent is restoring the roll's recipes. Call status until busy clears, then try again."
        case nativeEdit = "The person is in the middle of an edit in Argent. Wait a moment, then try again."
        case undoUnavailable = "Argent's edit history is unavailable. Ask the person to return to the roll, then try again."
        case composingPreviews = "Argent is composing another contact sheet or comparison. Wait for it to finish, then send the call again."
        case renderingPreviews = "Argent is preparing other previews. Wait for them to finish, then try again."
        case preparingDevelop = "Argent is preparing the roll for develop. Wait a moment, then try again."
        case retryAdjustmentPreparation = "Ask the person to use Retry in this frame’s Adjust inspector. Read the frame again if preparation succeeds."
        case balanceOnMonochrome = "This frame's stock is black-and-white, where Warmth and Magenta have no effect. Leave balance out for this frame."
        case cropShapeDoesNotFit = "No crop of that shape fits this frame. Use a shape nearer the frame's own, or less straighten or warp."
        case groupGivenTwice = "Give this group beside edits for every frame, or in each entry that needs it."
        case valueAndOffset = "Send a value or an offset for this control, not both."
        case entryWithoutEdit = "Give this entry an edit group, or send one beside edits for every frame."
        case frameGivenTwice = "Give each frame one entry."
        case subfolderName = "Use one folder name, without slashes, colons or a leading period."
        case formatHasNoQuality = "TIFF has no quality setting. Leave quality out."
        case cropLeavesPicture = "Keep crop inside the transformed image, omit crop to auto-constrain, or set constrain_to_image to false."

        var code: AgentCode {
            switch self {
            case .restoringRoll: .notReady
            case .retryAdjustmentPreparation: .sourceUnavailable
            case .balanceOnMonochrome, .cropShapeDoesNotFit, .groupGivenTwice, .valueAndOffset, .entryWithoutEdit, .frameGivenTwice,
                 .subfolderName, .formatHasNoQuality: .invalidArguments
            case .cropLeavesPicture: .outOfRange
            default: .appBusy
            }
        }
        var fields: AgentObject { ["next": .string(rawValue)] }
        var result: AgentToolResult { AgentToolResult(fields: fields, code: code) }
    }

    enum FrameReadiness: String, CaseIterable {
        case rawSettling = "raw_settling"
        case framePreparation = "frame_preparation"
        case baselineOutdated = "baseline_outdated"
        case proposedBaseline = "proposed_baseline"
        case baselineUpdateNeeded = "baseline_update_needed"
        case adjustmentUnavailable = "adjustment_unavailable"
        case savedAdjustmentsUnreadable = "saved_adjustments_unreadable"
        case adjustmentsHeld = "adjustments_held"

        var reason: String { self == .proposedBaseline ? Self.baselineOutdated.rawValue : rawValue }
        var next: String {
            switch self {
            case .rawSettling: "Wait for this frame's RAW to finish changing, then read this frame again."
            case .framePreparation: "Wait for Argent to prepare this frame's RAW, then read this frame again."
            case .baselineOutdated: "Ask the person to update this frame's Automatic baseline in Argent, then read this frame again."
            case .proposedBaseline: "Ask the person to make this frame's stock change in Argent. Ask them to follow the warning in Light to update its Automatic baseline, then read this frame again."
            case .baselineUpdateNeeded: "Ask the person to follow the warning in Light or Masks for this frame, then read this frame again."
            case .adjustmentUnavailable: "Argent could not use this frame’s adjustments. Leave the frame out and tell the person which frame it is."
            case .savedAdjustmentsUnreadable: "This frame’s saved adjustments could not be read. An agent cannot repair them. Leave this frame out and tell the person which frame it is."
            case .adjustmentsHeld: "Argent is holding this frame’s saved adjustments aside. Ask the person to review Reapply Adjustments in the Adjust inspector. Read the frame again if they reapply them."
            }
        }

        var refusal: AgentFrameEditRefusal {
            AgentFrameEditRefusal(code: .notReady, fields: ["reason": .string(reason), "next": .string(next)])
        }
    }

    static func error(_ code: AgentCode, busy: AgentBusyReason? = nil) -> AgentToolResult {
        var fields: AgentObject = ["next": .string(nextStep(for: code, busy: busy))]
        if let busy { fields["busy"] = .string(busy.rawValue) }
        return AgentToolResult(fields: fields, code: code)
    }

    static func build(_ result: AgentToolResult, for tool: ToolDescriptor, stage: AgentStage) -> AgentToolResult {
        if let code = result.code {
            let busy: AgentBusyReason?
            if case .string(let value)? = result.fields["busy"] { busy = AgentBusyReason(rawValue: value) }
            else { busy = nil }
            var fields = error(code, busy: busy).fields
            if case .string(let next)? = result.fields["next"], let advice = RefusalAdvice(rawValue: next), advice.code == code {
                fields["next"] = .string(next)
            }
            if code == .editChanged, tool.name == "view_frame" {
                fields["next"] = .string("View the frame again, then repeat the closer look.")
            }
            if stage >= .two, code == .noFrameOpen || code == .frameNotOpen {
                switch tool.name {
                case "adjust_frames": fields["next"] = .string("Send the frame in references. reference edits only the open frame.")
                case "view_frame": fields["next"] = .string("Pass a reference from list_frames.")
                default: break
                }
            }
            if case .string(let field)? = result.fields["field"],
               let schema = inputField(field, tool: tool, stage: stage) {
                fields["field"] = .string(field)
                if code == .tooLarge, case .integer(let limit)? = result.fields["limit"], limit > 0 {
                    fields["limit"] = .integer(limit)
                }
                if code == .outOfRange {
                    fields["minimum"] = schema.keywords["minimum"] ?? schema.keywords["exclusiveMinimum"]
                    fields["maximum"] = schema.keywords["maximum"] ?? schema.keywords["exclusiveMaximum"]
                    if fields["minimum"] == nil, fields["maximum"] == nil,
                       schema.properties?["low"] != nil, schema.properties?["high"] != nil,
                       case .number(let minimum)? = result.fields["minimum"], minimum.isFinite,
                       case .integer(let maximum)? = result.fields["maximum"], minimum <= Double(maximum) {
                        fields["minimum"] = .number(minimum)
                        fields["maximum"] = .integer(maximum)
                        fields["next"] = .string("Adjust the pair so the difference between high and low fits the bounds given.")
                    }
                }
            }
            if let value = result.fields["reference"], let reference = try? AgentFrameReference(value) {
                fields["reference"] = reference.value
            }
            if case .string(let job)? = result.fields["job_id"], let id = UUID(uuidString: job) {
                fields["job_id"] = .string(id.uuidString)
            }
            if code == .tooLarge, case .string(let field)? = result.fields["field"],
               field == "picture_bytes" || field == "text_bytes",
               case .integer(let limit)? = result.fields["limit"], limit > 0 {
                fields["field"] = .string(field)
                fields["limit"] = .integer(limit)
            }
            if code == .notReady, tool.name == "set_roll_look", case .string(let reason)? = result.fields["reason"],
               let readiness = FrameReadiness(rawValue: reason), readiness == .baselineOutdated || readiness == .adjustmentUnavailable {
                fields["reason"] = .string(reason)
                fields["frame_count"] = result.fields["frame_count"]
                fields["references"] = result.fields["references"]
                if readiness == .baselineOutdated {
                    fields["next"] = .string("Ask the person to make this stock change in Argent themselves. Each frame whose edit cannot use the new stock then shows a warning with a button, usually Update Automatic Baseline. Ask them to follow those warnings until those frames show none, and to leave other frames as they are. references lists the first frames that block this change, and frame_count says how many there are. Then call status and send any other parts of this change again.")
                } else {
                    fields["next"] = .string("Argent could not use the proposed stock with these frames’ adjustments. Tell the person which frames blocked the roll change. references lists the first frames that block the change, and frame_count says how many there are.")
                }
            } else if code == .notReady, case .string(let reason)? = result.fields["reason"],
                      let readiness = FrameReadiness(rawValue: reason), readiness != .proposedBaseline {
                fields["reason"] = .string(reason)
                if readiness == .baselineOutdated, result.fields["next"] == .string(FrameReadiness.proposedBaseline.next) {
                    fields["next"] = .string(FrameReadiness.proposedBaseline.next)
                } else {
                    fields["next"] = .string(readiness.next)
                }
            }
            return AgentToolResult(fields: fields, code: code)
        }
        do throws(ProjectionFailure) {
            let value = try project(.object(result.fields), schema: tool.outputSchema.json(at: stage), path: "result")
            guard case .object(let fields) = value else {
                throw ProjectionFailure(detail: "result must be an object")
            }
            return AgentToolResult(fields: fields, pictures: result.pictures)
        } catch {
            log.error("Agent tool \(tool.name, privacy: .public) rejected its output. \(error.detail, privacy: .public)")
            return Self.error(.internalError)
        }
    }

    private static func inputField(_ path: String, tool: ToolDescriptor, stage: AgentStage) -> ToolSchema? {
        var names = path.split(separator: ".", omittingEmptySubsequences: false)[...]
        if names.count > 1, names.first == "arguments" { names.removeFirst() }
        var schema = tool.inputSchema
        for name in names {
            let parts = name.split(separator: "[", omittingEmptySubsequences: false)
            guard let field = schema.properties?[String(parts[0])], field.stage <= stage else { return nil }
            schema = field.schema
            for index in parts.dropFirst() {
                guard index.last == "]", Int(index.dropLast()) != nil, let item = schema.subschemas["items"] else { return nil }
                schema = item
            }
        }
        return schema
    }

    private static func nextStep(for code: AgentCode, busy: AgentBusyReason?) -> String {
        switch code {
        case .notBuilt: "Use a tool available in this build of Argent."
        case .agentsOff: "Ask the person to turn on Allow agents in Argent Settings."
        case .waitingForPerson: "Ask the person to answer the connection question in Argent."
        case .notAllowed: "Ask the person to reconnect Argent in the host and grant the access needed."
        case .noRoll: "Ask the person to open the roll in Argent, then call status."
        case .rollChanged: "Call status for the new opening. Reconnect and call status again if access ended. If status shows no roll, ask the person to open it. Read again because earlier references are no longer valid."
        case .bridgeOutdated: "Reconnect Argent in the host, then read again before repeating a write."
        case .appUnreachable: "Ask the person to open Argent. Read the frame again before repeating an edit."
        case .internalError: "Tell the person Argent encountered a fault. Do not repeat the call. After a write, read before deciding what to do next."
        case .invalidArguments: "Use the fields and types in the tool's input schema."
        case .outOfRange: "Use a value within the range in the tool's input schema."
        case .tooLarge: "Send fewer or smaller values."
        case .unknownReference, .editChanged: "Call status or read the frame again before deciding on an edit."
        case .notReady, .timedOut: "Wait for Argent to finish preparing the frame, then read it again."
        case .sourceUnavailable: "Ask the person to check that the source is available in Argent."
        case .frameBusy: "Wait for the person to finish their gesture, then read the frame again."
        case .appBusy: appBusyNextStep(busy)
        case .developing: "Wait for the develop to finish, then try again."
        case .noFrameOpen: "Ask the person to open the frame, then call status."
        case .frameNotOpen: "Ask the person to open the frame, or call status for the frame that is open."
        case .previewsNotAllowed: "Ask for measurements alone or ask the person to allow previews."
        case .previewUnavailable: "Ask for measurements alone or try the preview again later."
        case .stockMissing, .stockChanged: "Call list_stocks for the installed stocks."
        case .presetMissing, .presetChanged: "Call list_presets for the installed presets."
        case .removalsPresent: "Offer a reset of one part that preserves the frame's removals."
        case .selectionWouldMove: "Leave the person's selection as it is and ask them how to proceed."
        case .undoUnavailable: "Leave the undo step to the person."
        case .modelsMissing: "Ask the person to check Settings › Mask models."
        case .maskLimit: "Read the frame and ask the person before replacing an existing mask."
        case .maskPending: "Read the frame again for the mask's state."
        case .busy: "Wait for the develop already under way to finish, then call status."
        case .jobUnknown: "Call status to see whether this connection has a develop job."
        case .saveFailed: "Tell the person the edit was applied and could not be saved. Do not repeat it."
        }
    }

    private static func appBusyNextStep(_ work: AgentBusyReason?) -> String {
        switch work {
        case .opening: "Argent is opening or scanning the roll. Wait for it to finish, then try again."
        case .movingFrames: "Argent is moving frames. Wait for it to finish, then try again."
        case .importing: "Argent is importing. Wait for it to finish, then try again."
        case .developing: "Wait for the develop to finish, then try again."
        case .stockBuilder: "Argent's Stock Builder is open. Wait for the person to finish, then try again."
        case .dialog: "Argent is showing a dialog. Wait for the person to close it, then try again."
        case .restoring: "Argent is restoring the roll's recipes. Wait for it to finish, then try again."
        case .settings: "Argent is showing Settings. Wait for the person to return to the roll, then try again."
        case .quitting: "Argent is quitting. Wait for it to finish, then try again."
        case nil: "Argent is occupied by another operation. Wait a moment, then try again."
        }
    }

    private struct ProjectionFailure: Error {
        let detail: String
    }

    private static func project(_ value: AgentValue, schema: AgentObject, path: String) throws(ProjectionFailure) -> AgentValue {
        func failure(_ reason: String) -> ProjectionFailure {
            ProjectionFailure(detail: "\(path) \(reason)")
        }
        for keyword in ["oneOf", "anyOf"] {
            if case .array(let alternatives)? = schema[keyword] {
                let accepted = alternatives.compactMap { alternative -> AgentValue? in
                    guard case .object(let shape) = alternative else { return nil }
                    return try? project(value, schema: shape, path: path)
                }
                guard let match = accepted.first, keyword != "oneOf" || accepted.count == 1 else {
                    throw failure("does not satisfy \(keyword)")
                }
                return match
            }
        }
        if let constant = schema["const"], constant != value { throw failure("does not match the required value") }
        if case .array(let choices)? = schema["enum"], !choices.contains(value) { throw failure("is outside the allowed values") }

        switch (schema["type"], value) {
        case (.string("object"), .object(let fields)):
            let properties: AgentObject
            if case .object(let allowed)? = schema["properties"] { properties = allowed } else { properties = [:] }
            var kept: AgentObject = [:]
            for (name, property) in properties {
                guard let field = fields[name] else { continue }
                guard case .object(let shape) = property else { throw failure("has an invalid schema for \(name)") }
                kept[name] = try project(field, schema: shape, path: "\(path).\(name)")
            }
            if case .array(let required)? = schema["required"] {
                for key in required {
                    guard case .string(let name) = key else { throw failure("has an invalid required field declaration") }
                    guard kept[name] != nil else { throw failure("is missing required field \(name)") }
                }
            }
            return .object(kept)
        case (.string("array"), .array(let items)):
            if items.isEmpty { return value }
            guard case .object(let shape)? = schema["items"] else { throw failure("has no item schema") }
            var kept: [AgentValue] = []
            for (index, item) in items.enumerated() {
                kept.append(try project(item, schema: shape, path: "\(path)[\(index)]"))
            }
            return .array(kept)
        case (.string("string"), .string(let string)):
            if schema["format"] == .string("uuid") {
                guard let id = UUID(uuidString: string) else { throw failure("is not a UUID") }
                return .string(id.uuidString)
            }
            if case .string(let pattern)? = schema["pattern"], string.range(of: pattern, options: .regularExpression) == nil {
                throw failure("does not match the required pattern")
            }
            let text: String
            if case .integer(let maximum)? = schema["maxLength"] {
                text = singleLine(string, maximum: min(AgentCatalogue.resultLabelMaximum, Int(clamping: maximum)))
            } else {
                text = string
            }
            if case .integer(let minimum)? = schema["minLength"], text.unicodeScalars.count < Int(clamping: minimum) {
                throw failure("is shorter than its minimum length")
            }
            return .string(text)
        case (.string("number"), .number(let number)):
            guard number.isFinite else { throw failure("is not finite") }
            guard withinNumericBounds(value, schema: schema) else { throw failure("is outside its numeric bounds") }
            return value
        case (.string("integer"), .integer), (.string("number"), .integer):
            guard withinNumericBounds(value, schema: schema) else { throw failure("is outside its numeric bounds") }
            return value
        case (.string("boolean"), .bool), (.string("null"), .null):
            return value
        default:
            throw failure("has the wrong type")
        }
    }

    private static func withinNumericBounds(_ value: AgentValue, schema: AgentObject) -> Bool {
        if let minimum = schema["minimum"], numberIsLess(value, than: minimum) { return false }
        if let maximum = schema["maximum"], numberIsLess(maximum, than: value) { return false }
        return true
    }

    private static func numberIsLess(_ lhs: AgentValue, than rhs: AgentValue) -> Bool {
        switch (lhs, rhs) {
        case (.integer(let a), .integer(let b)): a < b
        case (.number(let a), .number(let b)): a < b
        case (.integer(let a), .number(let b)): Int64(exactly: b.rounded(.up)).map { a < $0 } ?? (b > 0)
        case (.number(let a), .integer(let b)): Int64(exactly: a.rounded(.down)).map { $0 < b } ?? (a < 0)
        default: false
        }
    }
}

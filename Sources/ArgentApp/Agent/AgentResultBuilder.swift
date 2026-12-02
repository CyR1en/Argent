import ArgentAgent
import Foundation

enum AgentResultBuilder {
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

    static func optionalLabel(_ value: String?) -> AgentValue { value.map { label($0) } ?? .null }

    static func error(_ code: AgentCode, busy: AgentBusyReason? = nil) -> AgentToolResult {
        var fields: AgentObject = ["next": .string(nextStep(for: code))]
        if let busy { fields["busy"] = .string(busy.rawValue) }
        return AgentToolResult(fields: fields, code: code)
    }

    static func build(_ result: AgentToolResult, for tool: ToolDescriptor, stage: AgentStage) -> AgentToolResult {
        if let code = result.code {
            var fields = error(code).fields
            if case .string(let busy)? = result.fields["busy"], AgentBusyReason(rawValue: busy) != nil {
                fields["busy"] = .string(busy)
            }
            if case .string(let field)? = result.fields["field"], tool.inputSchema.properties?[field] != nil {
                fields["field"] = .string(field)
            }
            if let value = result.fields["reference"], let reference = try? AgentFrameReference(value) {
                fields["reference"] = reference.value
            }
            if case .string(let job)? = result.fields["job_id"], let id = UUID(uuidString: job) {
                fields["job_id"] = .string(id.uuidString)
            }
            return AgentToolResult(fields: fields, code: code)
        }
        guard let value = project(.object(result.fields), schema: tool.outputSchema.json(at: stage)),
              case .object(let fields) = value
        else { return error(.appUnreachable) }
        return AgentToolResult(fields: fields, pictures: result.pictures)
    }

    private static func nextStep(for code: AgentCode) -> String {
        switch code {
        case .notBuilt: "Use a tool available in this build of Argent."
        case .agentsOff: "Ask the person to turn on Allow agents in Argent Settings."
        case .waitingForPerson: "Ask the person to answer the connection question in Argent."
        case .notAllowed: "Ask the person to reconnect Argent in the host and grant the access needed."
        case .noRoll: "Ask the person to open a roll in Argent."
        case .rollChanged: "Reconnect Argent in the host if access ended, then call status for the open roll."
        case .bridgeOutdated: "Reconnect Argent in the host to use its current bridge."
        case .appUnreachable: "Ask the person to open Argent. Read the frame again before repeating an edit."
        case .invalidArguments: "Use the fields and types in the tool's input schema."
        case .outOfRange: "Use a value within the range in the tool's input schema."
        case .tooLarge: "Send fewer or smaller values."
        case .unknownReference, .editChanged: "Call status or read the frame again before deciding on an edit."
        case .notReady, .timedOut: "Wait for Argent to finish preparing the frame, then read it again."
        case .sourceUnavailable: "Ask the person to check that the source is available in Argent."
        case .frameBusy: "Wait for the person to finish their gesture, then read the frame again."
        case .appBusy: "Wait for the work named in status to finish, then try again."
        case .developing: "Wait for the develop to finish, then try again."
        case .noFrameOpen, .frameNotOpen: "Ask the person to open the frame, then call status."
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
        case .busy: "Wait for the work that is already underway and call status."
        case .jobUnknown: "Call status for the connection's newest develop job."
        case .saveFailed: "Tell the person the edit was applied and could not be saved. Do not repeat it."
        }
    }

    private static func project(_ value: AgentValue, schema: AgentObject) -> AgentValue? {
        for keyword in ["oneOf", "anyOf"] {
            if case .array(let alternatives)? = schema[keyword] {
                let accepted = alternatives.compactMap { alternative -> AgentValue? in
                    guard case .object(let shape) = alternative else { return nil }
                    return project(value, schema: shape)
                }
                return keyword == "oneOf" && accepted.count != 1 ? nil : accepted.first
            }
        }
        if let constant = schema["const"], constant != value { return nil }
        if case .array(let choices)? = schema["enum"], !choices.contains(value) { return nil }

        switch (schema["type"], value) {
        case (.string("object"), .object(let fields)):
            let properties: AgentObject
            if case .object(let allowed)? = schema["properties"] { properties = allowed } else { properties = [:] }
            var kept: AgentObject = [:]
            for (name, property) in properties {
                guard let field = fields[name] else { continue }
                guard case .object(let shape) = property, let safe = project(field, schema: shape) else { return nil }
                kept[name] = safe
            }
            if case .array(let required)? = schema["required"] {
                for key in required {
                    guard case .string(let name) = key, kept[name] != nil else { return nil }
                }
            }
            return .object(kept)
        case (.string("array"), .array(let items)):
            guard case .object(let shape)? = schema["items"] else { return items.isEmpty ? value : nil }
            let kept = items.compactMap { project($0, schema: shape) }
            return kept.count == items.count ? .array(kept) : nil
        case (.string("string"), .string(let string)):
            if schema["format"] == .string("uuid") { return UUID(uuidString: string).map { .string($0.uuidString) } }
            if case .string(let pattern)? = schema["pattern"], string.range(of: pattern, options: .regularExpression) == nil {
                return nil
            }
            if case .integer(let maximum)? = schema["maxLength"] {
                return label(string, maximum: min(AgentCatalogue.resultLabelMaximum, Int(clamping: maximum)))
            }
            if schema["enum"] != nil || schema["const"] != nil || schema["pattern"] != nil { return value }
            return label(string)
        case (.string("number"), .number(let number)):
            return number.isFinite && withinNumericBounds(value, schema: schema) ? value : nil
        case (.string("integer"), .integer), (.string("number"), .integer):
            return withinNumericBounds(value, schema: schema) ? value : nil
        case (.string("boolean"), .bool), (.string("null"), .null):
            return value
        default:
            return nil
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

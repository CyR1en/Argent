import ArgentAgent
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

    static func optionalLabel(_ value: String?) -> AgentValue { value.map { label($0) } ?? .null }

    static func error(_ code: AgentCode, busy: AgentBusyReason? = nil) -> AgentToolResult {
        var fields: AgentObject = ["next": .string(nextStep(for: code))]
        if let busy { fields["busy"] = .string(busy.rawValue) }
        return AgentToolResult(fields: fields, code: code)
    }

    static func build(_ result: AgentToolResult, for tool: ToolDescriptor, stage: AgentStage) -> AgentToolResult {
        if let code = result.code {
            var fields = error(code).fields
            if code == .editChanged, tool.name == "view_frame" {
                fields["next"] = .string("View the frame again, then repeat the closer look.")
            }
            if case .string(let busy)? = result.fields["busy"], AgentBusyReason(rawValue: busy) != nil {
                fields["busy"] = .string(busy)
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
            if code == .notReady, result.fields["reason"] == .string("raw_settling") {
                fields["reason"] = .string("raw_settling")
            }
            if code == .notReady, result.fields["reason"] == .string("baseline_outdated") {
                fields["reason"] = .string("baseline_outdated")
                fields["next"] = .string("Ask the person to make this stock change in Argent themselves. Each frame whose edit cannot use the new stock then shows a warning with a button, usually Update Automatic Baseline. Ask them to follow those warnings until those frames show none, and to leave other frames as they are. Any reference given is the first frame that blocked this change. Then call status and send any other parts of this change again.")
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
            guard let field = schema.properties?[String(name)], field.stage <= stage else { return nil }
            schema = field.schema
        }
        return schema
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
        case .internalError: "Tell the person Argent encountered a fault. Do not repeat the call. After a write, read before deciding what to do next."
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

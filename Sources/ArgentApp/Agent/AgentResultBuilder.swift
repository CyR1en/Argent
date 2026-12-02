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
        var fields: AgentObject = [:]
        if let busy { fields["busy"] = .string(busy.rawValue) }
        return AgentToolResult(fields: fields, code: code)
    }

    static func build(_ result: AgentToolResult, for tool: ToolDescriptor, stage: AgentStage) -> AgentToolResult {
        if let code = result.code {
            var fields: AgentObject = [:]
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
            return number.isFinite ? value : nil
        case (.string("integer"), .integer), (.string("number"), .integer),
             (.string("boolean"), .bool), (.string("null"), .null):
            return value
        default:
            return nil
        }
    }
}

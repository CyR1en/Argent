import Foundation

package struct MCPValidation {
    struct Violation: Error {
        let code: AgentCode
        let field: String

        var minimum: AgentValue? = nil
        var maximum: AgentValue? = nil
        var limit: AgentValue? = nil
        var namesForbiddenProperty = false
        /// A frame's reference without the revision a write needs, as a read gives it while Argent has no digest of the raw.
        var lacksFrameRevision = false
        /// The tool's own rule, where the call as a whole is at fault.
        var rule: String? = nil

        var result: AgentToolResult {
            let next: String = switch code {
            case .invalidArguments where lacksFrameRevision:
                "This reference has no revision. Read the frame again, then send the reference that read returns."
            case .invalidArguments where rule != nil: rule ?? ""
            case .outOfRange: "Use a value within the range in the tool's input schema."
            case .tooLarge: "Send fewer or smaller values."
            default: "Use the fields and types in the tool's input schema."
            }
            var fields: AgentObject = ["field": .string(field), "next": .string(next)]
            fields["minimum"] = minimum
            fields["maximum"] = maximum
            fields["limit"] = limit
            return AgentToolResult(fields: fields, code: code)
        }
    }

    private enum Failure: Error { case limit, schema }

    private let root: AgentObject
    /// The longest call the catalogue allows, 36 of adjust_frames' edits with four full curves each, takes about 38,000.
    private var remaining = 65_536
    private let maximumDepth: Int

    static func validate(_ value: AgentValue, against schema: AgentObject, root: AgentObject? = nil,
                         field: String = "arguments") -> Violation? {
        var validation = Self(root: root ?? schema, maximumDepth: 64)
        do {
            try validation.check(value, .object(schema), field: field, depth: 0)
            return nil
        } catch let violation as Violation {
            return violation
        } catch Failure.limit {
            return Violation(code: .tooLarge, field: field)
        } catch {
            return Violation(code: .invalidArguments, field: field)
        }
    }

    package static func validatesToolOutput(_ fields: AgentObject, against schema: AgentObject) -> Bool {
        validate(.object(fields), against: schema, field: "structuredContent") == nil
    }

    package static func fixtureExample(for descriptor: ToolDescriptor, at stage: AgentStage) throws -> ToolExample {
        let tool = descriptor.form(at: stage)
        let example = tool.example ?? ToolExample()
        let violation = validate(.object(example.arguments), against: tool.inputSchema.json(at: stage))
            ?? validate(.object(example.result), against: tool.outputSchema.json(at: stage), field: "result")
        if let violation {
            let problem = tool.example == nil ? "missing G1 example" : "invalid G1 example"
            throw FixtureExampleError(errorDescription: "\(tool.name): \(problem) at \(violation.field)")
        }
        return example
    }

    private struct FixtureExampleError: LocalizedError {
        let errorDescription: String?
    }

    static func validatesClientCapabilities(_ value: AgentValue, against schema: AgentObject) -> Bool {
        var validation = Self(root: schema, remaining: 2 * 1_024 * 1_024, maximumDepth: 4_096)
        return (try? validation.check(value, .object(schema), field: "capabilities", depth: 0)) != nil
    }

    private mutating func spend(_ work: Int = 1) throws {
        remaining -= work
        if remaining < 0 { throw Failure.limit }
    }

    private mutating func check(_ value: AgentValue, _ rule: AgentValue, field: String, depth: Int) throws {
        try spend()
        guard depth <= maximumDepth else { throw Failure.limit }
        let invalid = Violation(code: .invalidArguments, field: field)

        if rule == .bool(true) { return }
        if rule == .bool(false) { throw invalid }
        guard let schema = rule.object else { throw Failure.schema }
        let childDepth = depth + 1

        if let reference = schema["$ref"]?.string {
            try check(value, resolve(reference), field: field, depth: childDepth)
        }
        if let type = schema["type"] {
            let types = type.array ?? [type]
            guard types.contains(where: { Self.matches(value, type: $0.string) }) else { throw invalid }
        }
        if let constant = schema["const"], value != constant { throw invalid }
        if let choices = schema["enum"]?.array {
            try spend(choices.count)
            guard choices.contains(value) else { throw invalid }
        }

        for rule in schema["allOf"]?.array ?? [] {
            try check(value, rule, field: field, depth: childDepth)
        }
        for keyword in ["anyOf", "oneOf"] {
            if let rules = schema[keyword]?.array {
                try checkAlternatives(value, rules, one: keyword == "oneOf", field: field, depth: childDepth)
            }
        }
        if let rule = schema["not"], try matches(value, rule, field: field, depth: childDepth) { throw invalid }
        if let condition = schema["if"] {
            let branch = try matches(value, condition, field: field, depth: childDepth) ? "then" : "else"
            if let rule = schema[branch] { try check(value, rule, field: field, depth: childDepth) }
        }

        switch value {
        case .object(let object): try checkObject(object, schema, field: field, depth: childDepth)
        case .array(let array): try checkArray(array, schema, field: field, depth: childDepth)
        case .string(let string): try checkString(string, schema, field: field)
        case .integer, .number: try Self.checkNumber(value, schema, field: field)
        case .null, .bool: break
        }
    }

    private func resolve(_ reference: String) throws -> AgentValue {
        if reference == "#" { return .object(root) }
        guard reference.hasPrefix("#/"), let pointer = reference.dropFirst(2).removingPercentEncoding else {
            throw Failure.schema
        }
        var value = AgentValue.object(root)
        for part in pointer.split(separator: "/", omittingEmptySubsequences: false) {
            let key = part.replacingOccurrences(of: "~1", with: "/").replacingOccurrences(of: "~0", with: "~")
            if let child = value.object?[key] {
                value = child
            } else if let children = value.array, let index = Int(key), children.indices.contains(index) {
                value = children[index]
            } else {
                throw Failure.schema
            }
        }
        return value
    }

    private static func matches(_ value: AgentValue, type: String?) -> Bool {
        switch (value, type) {
        case (.null, "null"), (.bool, "boolean"), (.integer, "integer"), (.integer, "number"),
             (.string, "string"), (.array, "array"), (.object, "object"): true
        case (.number(let number), "integer"): number.isFinite && number.rounded(.towardZero) == number
        case (.number(let number), "number"): number.isFinite
        default: false
        }
    }

    private mutating func matches(_ value: AgentValue, _ rule: AgentValue, field: String, depth: Int) throws -> Bool {
        do {
            try check(value, rule, field: field, depth: depth)
            return true
        } catch is Violation {
            return false
        }
    }

    private mutating func checkAlternatives(_ value: AgentValue, _ rules: [AgentValue],
                                           one: Bool, field: String, depth: Int) throws {
        var matching = 0
        var argumentFailure: Violation?
        var revisionFailure: Violation?
        var propertyFailure: Violation?
        for rule in rules {
            do {
                try check(value, rule, field: field, depth: depth)
                if !one { return }
                matching += 1
                if matching > 1 { break }
            } catch let violation as Violation {
                if violation.code == .outOfRange || violation.code == .tooLarge {
                    argumentFailure = violation
                } else if violation.lacksFrameRevision {
                    revisionFailure = violation
                } else if violation.namesForbiddenProperty,
                          propertyFailure.map({ violation.field < $0.field }) ?? true {
                    propertyFailure = violation
                }
            }
        }
        if matching != 1 {
            throw (matching == 0 ? argumentFailure ?? revisionFailure ?? propertyFailure : nil)
                ?? Violation(code: .invalidArguments, field: field)
        }
    }

    private mutating func checkObject(_ object: AgentObject, _ schema: AgentObject,
                                       field: String, depth: Int) throws {
        try spend(object.count)
        for name in schema["required"]?.array ?? [] {
            if let name = name.string, object[name] == nil {
                throw Violation(code: .invalidArguments, field: field + "." + name,
                                lacksFrameRevision: name == "revision" && object["frame_id"] != nil)
            }
        }
        try Self.checkCount(object.count, min: schema["minProperties"], max: schema["maxProperties"], field: field)
        for (name, rule) in schema["dependentSchemas"]?.object ?? [:] where object[name] != nil {
            try check(.object(object), rule, field: field, depth: depth)
        }
        let properties = schema["properties"]?.object ?? [:]
        let additionalProperties = schema["additionalProperties"]
        for name in object.keys.sorted() {
            guard let value = object[name] else { continue }
            if let rule = properties[name] {
                try check(value, rule, field: field + "." + name, depth: depth)
            } else if let rule = additionalProperties, rule != .bool(false) {
                try check(value, rule, field: field, depth: depth)
            }
        }

        guard additionalProperties == .bool(false) else { return }
        let forbidden = object.keys.lazy.filter { properties[$0] == nil }
        if let name = forbidden.filter(Self.isPlainPropertyName).min() {
            throw Violation(code: .invalidArguments, field: field + "." + name, namesForbiddenProperty: true)
        }
        if !forbidden.isEmpty {
            throw Violation(code: .invalidArguments, field: field)
        }
    }

    private static func isPlainPropertyName(_ name: String) -> Bool {
        let bytes = name.utf8.prefix(65)
        return !bytes.isEmpty && bytes.count <= 64 && bytes.allSatisfy { byte in
            switch byte {
            case UInt8(ascii: "0")...UInt8(ascii: "9"),
                 UInt8(ascii: "A")...UInt8(ascii: "Z"),
                 UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "_"):
                true
            default: false
            }
        }
    }

    private mutating func checkArray(_ array: [AgentValue], _ schema: AgentObject, field: String, depth: Int) throws {
        if let limit = schema["maxItems"], let maximum = limit.numericValue, Double(array.count) > maximum {
            throw Violation(code: .tooLarge, field: field, limit: limit)
        }
        try spend(array.count)
        try Self.checkCount(array.count, min: schema["minItems"], max: nil, field: field)
        let prefix = schema["prefixItems"]?.array ?? []
        for (index, value) in array.enumerated() {
            let item = "\(field)[\(index)]"
            if let rule = index < prefix.count ? prefix[index] : schema["items"] {
                try check(value, rule, field: item, depth: depth)
            }
            if schema["uniqueItems"] == .bool(true) {
                try spend(index)
                if array[..<index].contains(value) {
                    throw Violation(code: .invalidArguments, field: item)
                }
            }
        }
        if let rule = schema["contains"] {
            var count = 0
            for value in array where try matches(value, rule, field: field, depth: depth) { count += 1 }
            try Self.checkCount(count, min: schema["minContains"] ?? .integer(1),
                                max: schema["maxContains"], field: field)
        }
    }

    private mutating func checkString(_ string: String, _ schema: AgentObject, field: String) throws {
        if schema["minLength"] != nil || schema["maxLength"] != nil {
            try Self.checkCount(string.unicodeScalars.count, min: schema["minLength"],
                                max: schema["maxLength"], field: field)
        }
        if let pattern = schema["pattern"]?.string {
            try spend(string.utf16.count)
            let expression = try NSRegularExpression(pattern: pattern)
            let range = NSRange(string.startIndex..<string.endIndex, in: string)
            if expression.firstMatch(in: string, range: range) == nil {
                throw Violation(code: .invalidArguments, field: field)
            }
        }
    }

    private static func checkCount(_ count: Int, min: AgentValue?, max: AgentValue?, field: String) throws {
        let value = Double(count)
        if min?.numericValue.map({ value < $0 }) == true || max?.numericValue.map({ value > $0 }) == true {
            throw Violation(code: .invalidArguments, field: field)
        }
    }

    private static func checkNumber(_ value: AgentValue, _ schema: AgentObject, field: String) throws {
        for (key, minimum, exclusive) in [("minimum", true, false), ("exclusiveMinimum", true, true),
                                          ("maximum", false, false), ("exclusiveMaximum", false, true)] {
            guard let bound = schema[key] else { continue }
            let order = compare(value, bound)
            if order == (minimum ? .orderedAscending : .orderedDescending) || (exclusive && order == .orderedSame) {
                throw Violation(code: .outOfRange, field: field,
                                minimum: schema["minimum"] ?? schema["exclusiveMinimum"],
                                maximum: schema["maximum"] ?? schema["exclusiveMaximum"])
            }
        }
    }

    private static func compare(_ lhs: AgentValue, _ rhs: AgentValue) -> ComparisonResult {
        switch (lhs, rhs) {
        case (.integer(let a), .integer(let b)):
            return a < b ? .orderedAscending : a == b ? .orderedSame : .orderedDescending
        case (.integer(let integer), .number(let number)):
            let whole = number.rounded(.towardZero)
            if let other = Int64(exactly: whole) {
                if integer < other || (integer == other && number > whole) { return .orderedAscending }
                if integer > other || (integer == other && number < whole) { return .orderedDescending }
                return .orderedSame
            }
            return number < 0 ? .orderedDescending : .orderedAscending
        case (.number, .integer):
            return switch compare(rhs, lhs) {
            case .orderedAscending: .orderedDescending
            case .orderedDescending: .orderedAscending
            case .orderedSame: .orderedSame
            }
        default:
            guard let a = lhs.numericValue, let b = rhs.numericValue else { return .orderedSame }
            return a < b ? .orderedAscending : a == b ? .orderedSame : .orderedDescending
        }
    }
}

import Foundation

public enum AgentStage: Int, CaseIterable, Comparable, Sendable {
    case one = 1
    case two
    case three

    public static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
}

public struct ToolField: Sendable {
    public let stage: AgentStage
    public let schema: ToolSchema
    public let required: Bool

    public init(_ schema: ToolSchema, stage: AgentStage, required: Bool = false) {
        self.stage = stage
        self.schema = schema
        self.required = required
    }
}

public struct ToolSchema: Sendable {
    public let keywords: AgentObject
    public let properties: [String: ToolField]?
    public let subschemas: [String: ToolSchema]
    public let alternatives: [String: [ToolSchema]]
    private var listing: [ToolSchema] = []

    public init(_ keywords: AgentObject = [:], properties: [String: ToolField]? = nil,
                subschemas: [String: ToolSchema] = [:], alternatives: [String: [ToolSchema]] = [:]) {
        self.keywords = keywords
        self.properties = properties
        self.subschemas = subschemas
        self.alternatives = alternatives
    }

    public static func object(_ properties: [String: ToolField] = [:]) -> Self {
        Self(["type": .string("object"), "additionalProperties": .bool(false)], properties: properties)
    }

    /// This schema, shown in tools/list as an object the description explains. For a shape the list spells out elsewhere, so that
    /// repeating it does not use up the list's budget. A call is still checked against the whole of it.
    public func listed(as description: String? = nil) -> Self {
        var keywords: AgentObject = ["type": .string("object")]
        keywords["description"] = description.map(AgentValue.string)
        return listed(as: ToolSchema(keywords))
    }

    /// This schema, shown in tools/list as `short`.
    public func listed(as short: ToolSchema) -> Self {
        var copy = self
        copy.listing = [short]
        return copy
    }

    /// This schema, shown in tools/list as a pointer to where the tool's input spells out the same shape.
    public func listed(like pointer: String) -> Self {
        var copy = self
        copy.listing = [ToolSchema(["$ref": .string(pointer)])]
        return copy
    }

    /// What tools/list shows of this schema, without the 29 bytes it takes each object to say that other fields are refused. A host can
    /// cut a long schema short: Codex 0.180.0 drops the descriptions of one over 5,000 bytes, then empties what lies three deep.
    var listedOpen: Self {
        if let short = listing.first { return short.listedOpen }
        var keywords = keywords
        keywords["additionalProperties"] = nil
        return Self(keywords, properties: properties?.mapValues { ToolField($0.schema.listedOpen, stage: $0.stage, required: $0.required) },
                    subschemas: subschemas.mapValues(\.listedOpen), alternatives: alternatives.mapValues { $0.map(\.listedOpen) })
    }

    public func json(at stage: AgentStage) -> AgentObject { json(at: stage, listed: false) }

    /// The schema as tools/list shows it.
    public func listedJSON(at stage: AgentStage) -> AgentObject { json(at: stage, listed: true) }

    private func json(at stage: AgentStage, listed: Bool) -> AgentObject {
        if listed, let short = listing.first { return short.json(at: stage, listed: true) }
        var fields = keywords
        for (name, schema) in subschemas { fields[name] = .object(schema.json(at: stage, listed: listed)) }
        for (name, schemas) in alternatives { fields[name] = .array(schemas.map { .object($0.json(at: stage, listed: listed)) }) }
        if let properties {
            let visible = properties.filter { $0.value.stage <= stage }
            fields["properties"] = .object(visible.mapValues { .object($0.schema.json(at: stage, listed: listed)) })
            let required = visible.keys.filter { visible[$0]?.required == true }.sorted()
            fields["required"] = required.isEmpty ? nil : .array(required.map(AgentValue.string))
        }
        return fields
    }
}

public struct ToolExample: Codable, Sendable {
    public let arguments: AgentObject
    public let result: AgentObject

    public init(arguments: AgentObject = [:], result: AgentObject = [:]) {
        self.arguments = arguments
        self.result = result
    }
}

public struct ToolDescriptor: Sendable {
    public let name: String
    public let stage: AgentStage
    public let description: String
    public let readOnly: Bool
    public let inputSchema: ToolSchema
    public let outputSchema: ToolSchema
    public let example: ToolExample?
    public let laterForms: [ToolDescriptor]
    /// Which fields go together, for a call that breaks a rule the list leaves out of the schema.
    public let rule: String?

    public init(_ name: String, stage: AgentStage, description: String, readOnly: Bool,
                inputSchema: ToolSchema = .object(), outputSchema: ToolSchema = .object(),
                example: ToolExample? = nil, laterForms: [ToolDescriptor] = [], rule: String? = nil) {
        self.name = name
        self.stage = stage
        self.description = description
        self.readOnly = readOnly
        self.inputSchema = inputSchema
        self.outputSchema = outputSchema
        self.example = example
        self.laterForms = laterForms
        self.rule = rule
    }

    package func form(at stage: AgentStage) -> ToolDescriptor {
        guard let later = laterForms.filter({ $0.stage <= stage }).max(by: { $0.stage < $1.stage }) else { return self }
        return later.form(at: stage)
    }

    public var annotations: AgentObject {
        ["readOnlyHint": .bool(readOnly), "openWorldHint": .bool(false)]
    }
}

public enum AgentCatalogue {
    public static let shippedStage: AgentStage = .three

    public static var activeStage: AgentStage { stage(environment: ProcessInfo.processInfo.environment) }

    static func stage(environment: [String: String]) -> AgentStage {
        #if DEBUG
        if let value = environment["ARGENT_AGENT_STAGE"], let number = Int(value),
           let stage = AgentStage(rawValue: number) {
            return max(shippedStage, stage)
        }
        #endif
        return shippedStage
    }

    public static let all: [ToolDescriptor] = [
        status, viewFrame, adjustFrames, listFrames, getFrame, viewRoll, compareFrames, reviewFrames, listStocks, listPresets,
        setRollLook, pasteAdjustments, resetFrames, setFlags, undo, addMask, updateMask, deleteMask, develop, developStatus,
    ].map { addingMaskFields(to: $0) }

    public static func tools(at stage: AgentStage = activeStage) -> [ToolDescriptor] {
        all.filter { $0.stage <= stage }.map { $0.form(at: stage) }
    }
}

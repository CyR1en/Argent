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

    public func json(at stage: AgentStage) -> AgentObject {
        var fields = keywords
        for (name, schema) in subschemas { fields[name] = .object(schema.json(at: stage)) }
        for (name, schemas) in alternatives { fields[name] = .array(schemas.map { .object($0.json(at: stage)) }) }
        if let properties {
            let visible = properties.filter { $0.value.stage <= stage }
            fields["properties"] = .object(visible.mapValues { .object($0.schema.json(at: stage)) })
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
    /// Synthetic arguments and a result for G1. Use made-up values for every path, name, and ID.
    /// Only the standalone fixture uses this data. Shipped replies come from the tool handlers.
    public let example: ToolExample?
    public let laterForms: [ToolDescriptor]

    public init(_ name: String, stage: AgentStage, description: String, readOnly: Bool,
                inputSchema: ToolSchema = .object(), outputSchema: ToolSchema = .object(),
                example: ToolExample? = nil, laterForms: [ToolDescriptor] = []) {
        self.name = name
        self.stage = stage
        self.description = description
        self.readOnly = readOnly
        self.inputSchema = inputSchema
        self.outputSchema = outputSchema
        self.example = example
        self.laterForms = laterForms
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
    public static let shippedStage: AgentStage = .one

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
        status, viewFrame, adjustFrames, listFrames, getFrame, viewRoll, compareFrames, listStocks, listPresets,
        setRollLook, pasteAdjustments, resetFrames, setFlags, undo, addMask, updateMask, deleteMask, develop, developStatus,
    ].map { addingMaskFields(to: $0) }

    public static func tools(at stage: AgentStage = activeStage) -> [ToolDescriptor] {
        all.filter { $0.stage <= stage }.map { $0.form(at: stage) }
    }

    // The guide's own file supplies the overload without the fallback parameter.
    public static func instructions(for stage: AgentStage, fallback: Void = ()) -> String? { nil }

    // The mask tools add stage-three fields to status and get_frame from their own catalogue file.
    static func addingMaskFields(to tool: ToolDescriptor, fallback: Void = ()) -> ToolDescriptor { tool }
}

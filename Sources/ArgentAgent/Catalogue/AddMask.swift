extension AgentCatalogue {
    static let addMask = ToolDescriptor(
        "add_mask", stage: .three,
        description: "Add one mask to a frame using the current reference from get_frame. A linear mask takes full and zero, the points it fades between, and a radial one center, semi_axis_a and semi_axis_b, with angle_degrees and feather if wanted. Points are fractions of the upright picture after Lens, measured from the top left. Smart masks (sky, subject, person or background) take no points and return pending; read get_frame for the fill. For model availability, call status. The limit is 16 masks per frame.",
        readOnly: false,
        inputSchema: maskAddInput,
        outputSchema: maskEditResult(includesMask: true, changed: true, pendingAdvice: true),
        example: ToolExample(arguments: [
            "reference": maskExampleReference, "kind": .string("linear"),
            "full": .object(["x": .number(0.5), "y": .number(0.2)]),
            "zero": .object(["x": .number(0.5), "y": .number(0.6)]),
        ], result: maskExampleResult(includesMask: true)),
        rule: "Send kind. A linear mask takes full and zero, a radial one center, semi_axis_a and semi_axis_b, with angle_degrees and feather if wanted, and a smart mask none of them."
    )

    private static let maskAddInput: ToolSchema = {
        let linear = ["full": maskPoint, "zero": maskPoint.listed(like: "#/properties/full")]
        let radial = ["center": maskPoint.listed(like: "#/properties/full"), "semi_axis_a": maskAxis, "semi_axis_b": maskAxis.listed(like: "#/properties/semi_axis_a")]
        let radialOptions = ["angle_degrees": maskAngle, "feather": maskNumber(0, 100)]
        let smartKinds = ["sky", "subject", "person", "background"]
        var fields = maskPatchFields
        fields["reference"] = maskField(maskReference)
        fields["kind"] = maskField(maskChoice(["linear", "radial"] + smartKinds))
        for group in [linear, radial, radialOptions] {
            for (name, schema) in group { fields[name] = maskField(schema, required: false) }
        }
        // Listed without oneOf, as adjust_frames is. The description says what each kind takes.
        let listed = ToolSchema(["type": .string("object"), "additionalProperties": .bool(false)], properties: fields)
        return ToolSchema(listed.keywords, properties: fields,
            alternatives: ["oneOf": [maskAddSchema(["linear"], fields: Array(linear.keys)),
                                     maskAddSchema(["radial"], fields: Array(radial.keys), optional: Array(radialOptions.keys)),
                                     maskAddSchema(smartKinds)]]).listed(as: listed)
    }()

    package static func maskInputError(_ arguments: AgentObject, tool: String) -> AgentToolResult? {
        guard let descriptor = all.first(where: { $0.name == tool }) else { return AgentToolResult(code: .internalError) }
        return MCPValidation.validate(.object(arguments), against: descriptor.inputSchema.json(at: .three))?.result
    }

    private static func maskAddSchema(_ kinds: [String], fields: [String] = [],
                                      optional: [String] = []) -> ToolSchema {
        func ref(_ name: String) -> ToolSchema { ToolSchema(["$ref": .string("#/properties/\(name)")]) }
        var properties = Dictionary(uniqueKeysWithValues: maskPatchFields.keys.map { ($0, maskField(ref($0), required: false)) })
        properties["reference"] = maskField(ref("reference"))
        properties["kind"] = maskField(maskChoice(kinds))
        for name in fields { properties[name] = maskField(ref(name)) }
        for name in optional { properties[name] = maskField(ref(name), required: false) }
        return .object(properties)
    }

    private static let maskPoint = ToolSchema.object(["x": maskField(maskNumber(0, 1)), "y": maskField(maskNumber(0, 1))])
    private static let maskAxis = ToolSchema([
        "type": .string("number"), "minimum": .number(1.0 / 65_536), "maximum": .integer(16),
        "description": .string("Length of this semi-axis as a fraction of the picture's long side."),
    ])
    private static let maskAngle = ToolSchema([
        "type": .string("number"), "minimum": .integer(-360), "maximum": .integer(360),
        "description": .string("Clockwise degrees from the positive x-axis. Defaults to 0."),
    ])

    static let maskID = ToolSchema(["type": .string("string"), "format": .string("uuid")])
    static let maskBoolean = ToolSchema(["type": .string("boolean")])
    static let maskName = ToolSchema(["type": .string("string"), "maxLength": .integer(120)])
    static let maskReference = ToolSchema.object([
        "opening_id": maskField(maskID), "frame_id": maskField(maskID),
        "revision": maskField(ToolSchema(["type": .string("string"), "pattern": .string("^[0-9a-f]{64}$")])),
    ])

    static let maskPatchFields: [String: ToolField] = [
        "name": maskField(maskName, required: false),
        "enabled": maskField(maskBoolean, required: false),
        "invert": maskField(maskBoolean, required: false),
        "amount": maskField(maskNumber(0, 200), required: false),
        "light": maskField(maskControls(lightLimits, required: false), required: false),
        "balance": maskField(maskControls(["warmth": 100, "magenta": 100], required: false), required: false),
    ]

    static let maskState = maskChoice(["pending", "ready", "empty", "failed", "unavailable"])
    static let maskRecord = ToolSchema.object([
        "id": maskField(maskID), "name": maskField(maskName), "enabled": maskField(maskBoolean),
        "state": maskField(maskState), "amount": maskField(maskNumber(0, 200)),
        "light": maskField(maskControls(lightLimits, required: true)),
        "balance": maskField(maskControls(["warmth": 100, "magenta": 100], required: true)),
        "components": maskField(ToolSchema([
            "type": .string("array"), "minItems": .integer(1), "maxItems": .integer(16),
        ], subschemas: ["items": .object([
            "kind": maskField(maskChoice(["linear", "radial", "brush", "sky", "subject", "person", "background"])),
            "operation": maskField(maskChoice(["add", "subtract", "intersect"])),
            "invert": maskField(maskBoolean), "state": maskField(maskState),
        ])])),
    ])

    static func maskEditResult(includesMask: Bool, changed: Bool, pendingAdvice: Bool = false) -> ToolSchema {
        var fields = ["reference": maskField(maskReference), "mask_id": maskField(maskID),
                      "outcome": maskField(maskChoice([changed ? "applied" : "unchanged"]))]
        if includesMask { fields["mask"] = maskField(maskRecord) }
        if pendingAdvice { fields["next"] = maskField(ToolSchema(["type": .string("string")]), required: false) }
        if changed {
            fields["step_id"] = maskField(maskID)
            fields["save"] = maskField(maskChoice(["saving", "saved", "save_failed"]))
            fields["published"] = maskField(ToolSchema(alternatives: ["anyOf": [maskBoolean, ToolSchema(["type": .string("null")])]]))
        }
        return .object(fields)
    }

    static func maskField(_ schema: ToolSchema, required: Bool = true) -> ToolField {
        ToolField(schema, stage: .three, required: required)
    }

    static func maskChoice(_ values: [String]) -> ToolSchema {
        ToolSchema(["type": .string("string"), "enum": .array(values.map(AgentValue.string))])
    }

    private static func maskNumber(_ low: Int64, _ high: Int64) -> ToolSchema {
        ToolSchema(["type": .string("number"), "minimum": .integer(low), "maximum": .integer(high)])
    }

    private static func maskControls(_ limits: [String: Int64], required: Bool) -> ToolSchema {
        .object(limits.mapValues { maskField(maskNumber(-$0, $0), required: required) })
    }

    static let maskExampleID = AgentValue.string("33333333-3333-4333-8333-333333333333")
    static let maskExampleReference: AgentValue = .object([
        "opening_id": .string("11111111-1111-4111-8111-111111111111"),
        "frame_id": .string("22222222-2222-4222-8222-222222222222"),
        "revision": .string(String(repeating: "a", count: 64)),
    ])

    static func maskExampleResult(includesMask: Bool, name: String = "Linear 1") -> AgentObject {
        var reference = maskExampleReference.object ?? [:]
        reference["revision"] = .string(String(repeating: "b", count: 64))
        var result: AgentObject = [
            "outcome": .string("applied"), "reference": .object(reference), "mask_id": maskExampleID,
            "step_id": .string("44444444-4444-4444-8444-444444444444"), "save": .string("saving"), "published": .null,
        ]
        if includesMask {
            result["mask"] = .object([
                "id": maskExampleID, "name": .string(name), "enabled": .bool(true), "state": .string("ready"),
                "amount": .integer(100), "light": .object(lightLimits.mapValues { _ in .integer(0) }),
                "balance": .object(["warmth": .integer(0), "magenta": .integer(0)]),
                "components": .array([.object([
                    "kind": .string("linear"), "operation": .string("add"), "invert": .bool(false), "state": .string("ready"),
                ])]),
            ])
        }
        return result
    }
}

extension AgentCatalogue {
    static func addingMaskFields(to tool: ToolDescriptor) -> ToolDescriptor {
        let previous = tool.form(at: .two)
        let output = previous.outputSchema
        guard var fields = output.properties else { return tool }
        var example = previous.example
        var description = previous.description
        switch tool.name {
        case "status":
            let availability = maskField(maskChoice(["available", "models_missing", "downloading", "unavailable"]))
            let kinds = ["sky", "subject", "person", "background"]
            fields["smart_masks"] = maskField(.object(Dictionary(uniqueKeysWithValues: kinds.map { ($0, availability) })))
            description += " Reports which smart masks can run. Person uses Vision."
            if let original = example {
                var result = original.result
                result["smart_masks"] = .object(Dictionary(uniqueKeysWithValues: kinds.map { kind in
                    (kind, .string(kind == "person" ? "available" : "models_missing"))
                }))
                example = ToolExample(arguments: original.arguments, result: result)
            }
        case "get_frame":
            guard let masks = fields["masks"], let item = masks.schema.subschemas["items"], var properties = item.properties,
                  let maskFields = maskRecord.properties else { return tool }
            for (name, field) in maskFields where properties[name] == nil { properties[name] = field }
            var subschemas = masks.schema.subschemas
            subschemas["items"] = .object(properties)
            fields["masks"] = ToolField(ToolSchema(masks.schema.keywords, subschemas: subschemas), stage: masks.stage, required: masks.required)
        default: return tool
        }
        let withMasks = ToolDescriptor(previous.name, stage: .three, description: description, readOnly: previous.readOnly,
            inputSchema: previous.inputSchema,
            outputSchema: ToolSchema(output.keywords, properties: fields, subschemas: output.subschemas, alternatives: output.alternatives),
            example: example)
        return ToolDescriptor(tool.name, stage: tool.stage, description: tool.description, readOnly: tool.readOnly,
            inputSchema: tool.inputSchema, outputSchema: tool.outputSchema, example: tool.example,
            laterForms: tool.laterForms + [withMasks])
    }
}

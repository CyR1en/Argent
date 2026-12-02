extension AgentCatalogue {
    static let addMask = ToolDescriptor(
        "add_mask", stage: .three,
        description: "Add one mask to a frame using the current reference from get_frame. Points are fractions of the upright picture after Lens, measured from the top left. Smart masks return pending; read get_frame for the fill. For model availability, call status. The limit is 16 masks per frame.",
        readOnly: false,
        inputSchema: ToolSchema(alternatives: ["oneOf": [
            maskAddSchema("linear", fields: ["full": maskPoint, "zero": maskPoint]),
            maskAddSchema("radial", fields: ["center": maskPoint, "semi_axis_a": maskAxis, "semi_axis_b": maskAxis],
                          optional: ["angle_degrees": maskAngle, "feather": maskNumber(0, 100)]),
            maskAddSchema("sky"), maskAddSchema("subject"), maskAddSchema("person"), maskAddSchema("background"),
        ]]),
        outputSchema: maskEditResult(includesMask: true, changed: true),
        example: ToolExample(arguments: [
            "reference": maskExampleReference, "kind": .string("linear"),
            "full": .object(["x": .number(0.5), "y": .number(0.2)]),
            "zero": .object(["x": .number(0.5), "y": .number(0.6)]),
        ], result: maskExampleResult(includesMask: true))
    )

    private static func maskAddSchema(_ kind: String, fields: [String: ToolSchema] = [:],
                                      optional: [String: ToolSchema] = [:]) -> ToolSchema {
        var properties = maskPatchFields
        properties["reference"] = maskField(maskReference)
        properties["kind"] = maskField(maskChoice([kind]))
        for (name, schema) in fields { properties[name] = maskField(schema) }
        for (name, schema) in optional { properties[name] = maskField(schema, required: false) }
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

    static func maskEditResult(includesMask: Bool, changed: Bool) -> ToolSchema {
        var fields = ["reference": maskField(maskReference), "mask_id": maskField(maskID),
                      "outcome": maskField(maskChoice([changed ? "applied" : "unchanged"]))]
        if includesMask { fields["mask"] = maskField(maskRecord) }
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

    static func maskExampleResult(includesMask: Bool, name: String = "Linear Gradient 1") -> AgentObject {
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

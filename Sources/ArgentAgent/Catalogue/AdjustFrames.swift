extension AgentCatalogue {
    static let adjustFrames = ToolDescriptor(
        "adjust_frames", stage: .one,
        description: "Set Light and Presence on the frame open on the roll page. Take its reference and revision from status. Send only the values to change. Exposure is in EV. Other values use the inspector's scale. Changes form one Undo step in Argent.",
        readOnly: false,
        inputSchema: ToolSchema(
            ["type": .string("object"), "additionalProperties": .bool(false), "minProperties": .integer(2)],
            properties: [
                "reference": adjustmentField(adjustmentReference),
                "light": adjustmentField(adjustmentControls(lightLimits, required: false), required: false),
                "presence": adjustmentField(adjustmentControls(presenceLimits, required: false), required: false),
            ]
        ),
        outputSchema: ToolSchema(alternatives: ["oneOf": [adjustmentResult(applied: false), adjustmentResult(applied: true)]]),
        example: adjustmentExample
    )

    private static func adjustmentResult(applied: Bool) -> ToolSchema {
        var fields: [String: ToolField] = [
            "outcome": adjustmentField(adjustmentChoice([applied ? "applied" : "unchanged"])),
            "reference": adjustmentField(adjustmentReference),
            "light": adjustmentField(adjustmentControls(lightLimits, required: true)),
            "presence": adjustmentField(adjustmentControls(presenceLimits, required: true)),
        ]
        if applied {
            fields["step_id"] = adjustmentField(adjustmentID)
            fields["save"] = adjustmentField(adjustmentChoice(["saving", "saved", "save_failed"]))
            fields["published"] = adjustmentField(ToolSchema(alternatives: ["anyOf": [
                ToolSchema(["type": .string("boolean")]),
                ToolSchema(["type": .string("null")]),
            ]]))
        }
        return .object(fields)
    }

    private static let adjustmentExample: ToolExample = {
        let opening = AgentValue.string("11111111-1111-4111-8111-111111111111")
        let frame = AgentValue.string("22222222-2222-4222-8222-222222222222")
        let before: AgentValue = .object([
            "opening_id": opening, "frame_id": frame, "revision": .string(String(repeating: "a", count: 64)),
        ])
        let after: AgentValue = .object([
            "opening_id": opening, "frame_id": frame, "revision": .string(String(repeating: "b", count: 64)),
        ])
        var light = lightLimits.mapValues { _ in AgentValue.integer(0) }
        light["exposure"] = .number(0.75)
        return ToolExample(
            arguments: ["reference": before, "light": .object(["exposure": .number(0.75)])],
            result: [
                "outcome": .string("applied"), "reference": after, "light": .object(light),
                "presence": .object(presenceLimits.mapValues { _ in .integer(0) }),
                "step_id": .string("33333333-3333-4333-8333-333333333333"),
                "save": .string("saved"), "published": .bool(true),
            ]
        )
    }()

    private static let adjustmentID = ToolSchema(["type": .string("string"), "format": .string("uuid")])
    private static let adjustmentReference = ToolSchema.object([
        "opening_id": adjustmentField(adjustmentID),
        "frame_id": adjustmentField(adjustmentID),
        "revision": adjustmentField(ToolSchema(["type": .string("string"), "pattern": .string("^[0-9a-f]{64}$")])),
    ])

    package static let lightLimits: [String: Int64] = [
        "exposure": 5, "contrast": 100, "highlights": 100, "shadows": 100, "whites": 100, "blacks": 100,
    ]
    package static let presenceLimits: [String: Int64] = [
        "texture": 100, "clarity": 100, "dehaze": 100, "vibrance": 100, "saturation": 100,
    ]

    private static func adjustmentControls(_ limits: [String: Int64], required: Bool) -> ToolSchema {
        ToolSchema(
            ["type": .string("object"), "additionalProperties": .bool(false), "minProperties": .integer(1)],
            properties: limits.mapValues { limit in
                adjustmentField(ToolSchema(["type": .string("number"), "minimum": .integer(-limit),
                                            "maximum": .integer(limit)]), required: required)
            }
        )
    }

    private static func adjustmentField(_ schema: ToolSchema, required: Bool = true) -> ToolField {
        ToolField(schema, stage: .one, required: required)
    }

    private static func adjustmentChoice(_ values: [String]) -> ToolSchema {
        ToolSchema(["type": .string("string"), "enum": .array(values.map(AgentValue.string))])
    }
}

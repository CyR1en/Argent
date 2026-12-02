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
        outputSchema: .object([
            "outcome": adjustmentField(adjustmentChoice(["applied", "unchanged"])),
            "reference": adjustmentField(adjustmentReference),
            "light": adjustmentField(adjustmentControls(lightLimits, required: true)),
            "presence": adjustmentField(adjustmentControls(presenceLimits, required: true)),
            "step_id": adjustmentField(adjustmentID, required: false),
            "save": adjustmentField(adjustmentChoice(["saving", "saved", "save_failed"]), required: false),
            "published": adjustmentField(ToolSchema(alternatives: ["anyOf": [
                ToolSchema(["type": .string("boolean")]),
                ToolSchema(["type": .string("null")]),
            ]]), required: false),
        ])
    )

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

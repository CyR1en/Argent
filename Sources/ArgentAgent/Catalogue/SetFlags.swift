extension AgentCatalogue {
    package static let flagBatchLimit = 48

    static let setFlags = ToolDescriptor(
        "set_flags", stage: .two,
        description: "Set the flag to the same value on up to 48 named frames as one undo step. Use current frame references with revisions from list_frames, get_frame, or status. A change that would move Argent's selection is refused.",
        readOnly: false,
        inputSchema: .object([
            "references": flagField(ToolSchema(
                ["type": .string("array"), "minItems": .integer(1), "maxItems": .integer(Int64(flagBatchLimit)),
                 "uniqueItems": .bool(true)],
                subschemas: ["items": flagReference])),
            "flagged": flagField(flagBoolean),
        ]),
        outputSchema: .object([
            "frames": flagField(ToolSchema(["type": .string("array")], subschemas: ["items": .object([
                "reference": flagField(flagReference),
                "outcome": flagField(flagChoice(["applied", "unchanged", "left_out"])),
                "flagged": flagField(flagBoolean, required: false),
                "reason": flagField(flagChoice(["edit_changed", "unknown_reference", "frame_busy", "not_ready", "source_unavailable"]),
                                    required: false),
                "save": flagField(flagSave, required: false),
            ])])),
            "step_id": flagField(flagStepID, required: false),
            "develop_mark_cleared": flagField(flagBoolean),
        ]),
        example: ToolExample(
            arguments: ["references": .array([flagExampleReference("a")]), "flagged": .bool(true)],
            result: [
                "frames": .array([.object([
                    "reference": flagExampleReference("b"), "outcome": .string("applied"),
                    "flagged": .bool(true), "save": .string("saved"),
                ])]),
                "step_id": .string("33333333-3333-4333-8333-333333333333"),
                "develop_mark_cleared": .bool(false),
            ]
        )
    )

    package static func flagInputError(_ arguments: AgentObject, stage: AgentStage) -> AgentToolResult? {
        MCPValidation.validate(.object(arguments), against: setFlags.inputSchema.json(at: stage))?.result
    }

    static let flagStepID = ToolSchema(["type": .string("string"), "format": .string("uuid")])
    static let flagRevision = ToolSchema(["type": .string("string"), "pattern": .string("^[0-9a-f]{64}$")])
    static let flagBoolean = ToolSchema(["type": .string("boolean")])
    static let flagSave = flagChoice(["saving", "saved", "save_failed"])
    static let flagReference = ToolSchema.object([
        "opening_id": flagField(flagStepID),
        "frame_id": flagField(flagStepID),
        "revision": flagField(flagRevision),
    ])

    static func flagField(_ schema: ToolSchema, required: Bool = true) -> ToolField {
        ToolField(schema, stage: .two, required: required)
    }

    static func flagChoice(_ choices: [String]) -> ToolSchema {
        ToolSchema(["type": .string("string"), "enum": .array(choices.map(AgentValue.string))])
    }

    static func flagExampleReference(_ digit: Character) -> AgentValue {
        .object([
            "opening_id": .string("11111111-1111-4111-8111-111111111111"),
            "frame_id": .string("22222222-2222-4222-8222-222222222222"),
            "revision": .string(String(repeating: digit, count: 64)),
        ])
    }
}

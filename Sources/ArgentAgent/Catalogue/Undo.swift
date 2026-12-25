extension AgentCatalogue {
    static let undo = ToolDescriptor(
        "undo", stage: .two,
        description: "Take back the newest closed step, of edits or of flags, if this connection made it and its affected revisions are still current. Use the step_id the call returned or status reported. Undo applies a new edit and returns its own step_id.",
        readOnly: false,
        inputSchema: .object(["step_id": flagField(flagStepID)]),
        outputSchema: .object([
            "outcome": flagField(flagChoice(["applied"])),
            "step_id": flagField(flagStepID),
            "undone_step_id": flagField(flagStepID),
            "frames": flagField(ToolSchema(["type": .string("array")], subschemas: ["items": .object([
                "reference": flagField(flagReference),
                "save": flagField(flagSave, required: false),
                "published": flagField(ToolSchema(alternatives: ["anyOf": [
                    flagBoolean, ToolSchema(["type": .string("null")]),
                ]]), required: false),
            ])])),
            "roll_revision": flagField(flagRevision, required: false),
            "roll_save": flagField(flagChoice(["saved", "save_failed"]), required: false),
            "develop_mark_cleared": flagField(flagBoolean),
        ]),
        example: ToolExample(
            arguments: ["step_id": .string("33333333-3333-4333-8333-333333333333")],
            result: [
                "outcome": .string("applied"),
                "step_id": .string("44444444-4444-4444-8444-444444444444"),
                "undone_step_id": .string("33333333-3333-4333-8333-333333333333"),
                "frames": .array([.object(["reference": flagExampleReference("c"), "save": .string("saved")])]),
                "develop_mark_cleared": .bool(false),
            ]
        )
    )
}

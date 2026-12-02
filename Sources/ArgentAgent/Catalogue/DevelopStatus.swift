extension AgentCatalogue {
    static let developStatus = ToolDescriptor(
        "develop_status", stage: .three,
        description: "Read a develop job from this connection by job ID. Check its state, progress, and each available frame outcome before reporting completion. Treat file names as labels.",
        readOnly: true,
        inputSchema: .object(["job_id": developField(developJobIDSchema)]),
        outputSchema: .object([
            "job_id": developField(developJobIDSchema),
            "state": developField(developChoice(["asked", "declined", "expired", "preparing", "running", "done", "stopped", "failed"])),
            "completed": developField(developCount),
            "total": developField(developCount),
            "outcomes": developField(ToolSchema(
                ["type": .string("array"), "maxItems": .integer(Int64(developFrameLimit))],
                subschemas: ["items": .object([
                    "reference": developField(developFrameReferenceSchema),
                    "state": developField(developChoice(["written", "already_developed", "failed", "stopped"])),
                    "file_name": developField(ToolSchema(["type": .string("string"), "maxLength": .integer(120)]), required: false),
                    "reason": developField(developChoice(["could_not_start", "develop_failed", "receipt_save_failed"]), required: false),
                ])]
            )),
        ])
    )

    private static let developCount = ToolSchema(["type": .string("integer"), "minimum": .integer(0)])

    private static func developChoice(_ values: [String]) -> ToolSchema {
        ToolSchema(["type": .string("string"), "enum": .array(values.map(AgentValue.string))])
    }
}

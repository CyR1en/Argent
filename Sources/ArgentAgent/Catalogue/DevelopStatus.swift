extension AgentCatalogue {
    static let developStatus = ToolDescriptor(
        "develop_status", stage: .three,
        description: "Read a develop job from this connection by job ID. Check its state, progress, and each available frame outcome before reporting completion. folder_name is the folder that holds the files; its path stays in Argent. Treat names as labels.",
        readOnly: true,
        inputSchema: .object(["job_id": developField(developJobIDSchema)]),
        outputSchema: .object([
            "job_id": developField(developJobIDSchema),
            "state": developField(developChoice(["asked", "declined", "expired", "preparing", "running", "done", "stopped", "failed"])),
            "completed": developField(developCount),
            "total": developField(developCount),
            "folder_name": developField(resultLabelSchema, required: false),
            "outcomes": developField(ToolSchema(
                ["type": .string("array"), "maxItems": .integer(Int64(developFrameLimit))],
                subschemas: ["items": .object([
                    "reference": developField(frameReferenceSchema),
                    "state": developField(developChoice(["written", "already_developed", "failed", "stopped"])),
                    "file_name": developField(resultLabelSchema, required: false),
                    "reason": developField(developChoice(["could_not_start", "develop_failed", "receipt_save_failed"]), required: false),
                ])]
            )),
        ]),
        example: ToolExample(
            arguments: ["job_id": .string(developExampleJobID)],
            result: [
                "job_id": .string(developExampleJobID), "state": .string("done"), "completed": .integer(1), "total": .integer(1),
                "folder_name": .string("Fixture"),
                "outcomes": .array([.object([
                    "reference": .object([
                        "opening_id": .string("00000000-0000-4000-8000-000000000002"),
                        "frame_id": .string("00000000-0000-4000-8000-000000000003"),
                    ]),
                    "state": .string("written"), "file_name": .string("Fixture.jpg"),
                ])]),
            ]
        )
    )

    private static let developCount = ToolSchema(["type": .string("integer"), "minimum": .integer(0)])

    private static func developChoice(_ values: [String]) -> ToolSchema {
        ToolSchema(["type": .string("string"), "enum": .array(values.map(AgentValue.string))])
    }
}

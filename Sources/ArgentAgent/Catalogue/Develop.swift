extension AgentCatalogue {
    // One poll must fit every outcome in a single channel header.
    package static let developFrameLimit = 256
    static let developExampleJobID = "00000000-0000-4000-8000-000000000001"
    static let developJobIDSchema = ToolSchema(["type": .string("string"), "format": .string("uuid")])

    static let develop = ToolDescriptor(
        "develop", stage: .three,
        description: "Ask the person in Argent to develop up to \(developFrameLimit) named, shown, or flagged frames. Argent fixes the frames in capture order. The person chooses the output settings and folder and approves any replacements. Requires Change edits. Use develop_status with the returned job ID.",
        readOnly: false,
        inputSchema: .object([
            "target": developField(ToolSchema(alternatives: ["oneOf": [
                .object([
                    "scope": developField(developScope("named")),
                    "frames": developField(ToolSchema([
                        "type": .string("array"), "minItems": .integer(1),
                        "maxItems": .integer(Int64(developFrameLimit)),
                    ], subschemas: ["items": frameReferenceSchema])),
                ]),
                .object(["scope": developField(developScope("shown"))]),
                .object(["scope": developField(developScope("flagged"))]),
            ]])),
        ]),
        outputSchema: .object([
            "job_id": developField(developJobIDSchema),
            "state": developField(ToolSchema(["type": .string("string"), "const": .string("asked")])),
        ]),
        example: ToolExample(
            arguments: ["target": .object(["scope": .string("shown")])],
            result: ["job_id": .string(developExampleJobID), "state": .string("asked")]
        )
    )

    static func developField(_ schema: ToolSchema, required: Bool = true) -> ToolField {
        ToolField(schema, stage: .three, required: required)
    }

    private static func developScope(_ value: String) -> ToolSchema {
        ToolSchema(["type": .string("string"), "const": .string(value)])
    }
}

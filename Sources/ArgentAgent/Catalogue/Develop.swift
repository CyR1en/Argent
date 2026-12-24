extension AgentCatalogue {
    package static let developFrameLimit = 256
    static let developExampleJobID = "00000000-0000-4000-8000-000000000001"
    static let developJobIDSchema = ToolSchema(["type": .string("string"), "format": .string("uuid")])

    static let develop = ToolDescriptor(
        "develop", stage: .three,
        description: "Ask the person in Argent to develop up to \(developFrameLimit) named, shown, or flagged frames, which writes picture files of them as they are now. Being asked to develop frames is not being asked to edit them. Argent fixes the frames in capture order. output suggests settings for the question. Send only what the person asked for. They can change it, choose the folder and approve any replacements. Requires Change edits. Use develop_status with the returned job ID.",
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
            "output": developField(developOutputSchema, required: false),
        ]),
        outputSchema: .object([
            "job_id": developField(developJobIDSchema),
            "state": developField(ToolSchema(["type": .string("string"), "const": .string("asked")])),
        ]),
        example: ToolExample(
            arguments: ["target": .object(["scope": .string("shown")]), "output": .object(["format": .string("jpeg"), "long_edge_px": .integer(1440)])],
            result: ["job_id": .string(developExampleJobID), "state": .string("asked")]
        )
    )

    private static let developOutputSchema = ToolSchema(
        ["type": .string("object"), "additionalProperties": .bool(false), "minProperties": .integer(1)],
        properties: [
            "format": developChoice(["jpeg", "heic", "tiff16"]),
            "quality": developField(ToolSchema(["type": .string("integer"), "minimum": .integer(0), "maximum": .integer(100)]), required: false),
            "long_edge_px": developField(ToolSchema([
                "type": .array([.string("integer"), .string("null")]), "minimum": .integer(1), "maximum": .integer(16_384),
                "description": .string("null is full size."),
            ]), required: false),
            "color_space": developChoice(["sRGB", "displayP3", "adobeRGB"]),
            "subfolder": developField(ToolSchema(["type": .string("string"), "minLength": .integer(1), "maxLength": .integer(Int64(resultLabelMaximum))]), required: false),
        ])

    private static func developChoice(_ values: [String]) -> ToolField {
        developField(ToolSchema(["enum": .array(values.map(AgentValue.string))]), required: false)
    }

    static func developField(_ schema: ToolSchema, required: Bool = true) -> ToolField {
        ToolField(schema, stage: .three, required: required)
    }

    private static func developScope(_ value: String) -> ToolSchema {
        ToolSchema(["type": .string("string"), "const": .string(value)])
    }
}

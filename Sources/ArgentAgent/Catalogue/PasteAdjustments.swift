extension AgentCatalogue {
    static let pasteAdjustments = ToolDescriptor(
        "paste_adjustments", stage: .two,
        description: "Paste one frame or preset to up to \(adjustmentBatchLimit) other named frames in one Undo step. Use references with revisions from list_frames, get_frame or list_presets. All from a frame clears absent parts and pins the edit anew. Only carries the named parts the source holds and retains the pin when the starting point matches. A preset replaces just its saved parts, including saved empty values. For a frame use light, balance, presence, curves, masks, lens, geometry, frame_controls (Rated at and Lab balance), or film (stock, grain, halation and monochrome controls). For a preset use its listed parts, including stock and film_controls. Light carries the starting point, and a preset's light its balance too. Copied smart masks fill again on each frame. The source frame cannot be a target.",
        readOnly: false,
        inputSchema: ToolSchema(
            ["type": .string("object"), "additionalProperties": .bool(false)],
            properties: [
                "references": .init(PasteResetSchema.references, stage: .two, required: true),
                "source": .init(pasteSource, stage: .two, required: true),
                "mode": .init(PasteResetSchema.choice(["all", "only"]), stage: .two, required: true),
                "parts": .init(ToolSchema([
                    "type": .string("array"), "minItems": .integer(1), "uniqueItems": .bool(true),
                ], subschemas: ["items": PasteResetSchema.choice(pastePartNames)]), stage: .two),
            ],
            subschemas: [
                "if": PasteResetSchema.whenMode("only"),
                "then": PasteResetSchema.requiring("parts"),
                "else": ToolSchema(subschemas: ["not": PasteResetSchema.requiring("parts")]),
            ]
        ),
        outputSchema: PasteResetSchema.result(pendingMasks: true),
        example: ToolExample(
            arguments: [
                "references": .array([PasteResetSchema.exampleDestination]), "mode": .string("all"),
                "source": .object(["frame": PasteResetSchema.exampleReference("44444444-4444-4444-8444-444444444444")]),
            ],
            result: PasteResetSchema.exampleResult
        )
    )

    private static let pastePartNames = [
        "light", "balance", "presence", "curves", "masks", "lens", "geometry", "frame_controls", "film", "stock", "film_controls",
    ]

    private static let pasteSource = ToolSchema(alternatives: ["oneOf": [
        PasteResetSchema.object(["frame": PasteResetSchema.reference.listed(like: "#/properties/references/items")]),
        PasteResetSchema.object(["preset": PasteResetSchema.object([
            "id": PasteResetSchema.uuid, "revision": PasteResetSchema.revision,
        ])]),
    ]])
}

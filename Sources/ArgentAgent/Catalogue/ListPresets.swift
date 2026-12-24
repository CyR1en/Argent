extension AgentCatalogue {
    static let listPresets = ToolDescriptor(
        "list_presets", stage: .two,
        description: "List saved presets with IDs, revisions and the parts they carry. Light includes Warmth and Magenta. Check base_stock before applying a preset. A missing base stock must be reinstalled. A preset with no base stock uses the frame's stock.",
        readOnly: true,
        outputSchema: .object([
            "presets": readRequired(readArray(.object([
                "id": readRequired(readUUID),
                "revision": readRequired(readRevision),
                "name": readRequired(resultLabelSchema),
                "parts": readRequired(readArray(readChoice("light", "presence", "curves", "film_controls", "stock"))),
                "base_stock": readRequired(.object([
                    "id": readRequired(readNullable(stockIDSchema)),
                    "state": readRequired(readChoice("installed", "missing", "not_needed")),
                ])),
            ]))),
        ]),
        example: ToolExample(result: [
            "presets": .array([.object([
                "id": .string("00000000-0000-4000-8000-000000000003"),
                "revision": readExampleRevision,
                "name": .string("Example Light"),
                "parts": .array([.string("light")]),
                "base_stock": .object(["id": .null, "state": .string("not_needed")]),
            ])]),
        ])
    )
}

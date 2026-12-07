extension AgentCatalogue {
    static let listStocks = ToolDescriptor(
        "list_stocks", stage: .two,
        description: "List installed built-in and custom stocks with their full IDs and current revisions. Use the ID and revision for a look or comparison. Names are display labels.",
        readOnly: true,
        outputSchema: .object([
            "stocks": readRequired(readArray(.object([
                "id": readRequired(stockIDSchema),
                "revision": readRequired(readRevision),
                "name": readRequired(resultLabelSchema),
                "origin": readRequired(readChoice("bundled", "user_built", "user_imported")),
                "monochrome": readRequired(readBoolean),
                "box_speed": readRequired(readNumber(0)),
                "has_halation": readRequired(readBoolean),
                "process_variants": readOptional(readArray(.object([
                    "id": readRequired(stockIDSchema),
                    "name": readRequired(resultLabelSchema),
                    "provenance": readRequired(resultLabelSchema),
                ]))),
                "print_variants": readOptional(readArray(.object([
                    "id": readRequired(stockIDSchema),
                    "name": readRequired(resultLabelSchema),
                    "medium": readRequired(readChoice("reflection", "projection", "silver")),
                ]))),
                "capture_illuminants": readOptional(readArray(.object([
                    "id": readRequired(stockIDSchema),
                    "name": readRequired(resultLabelSchema),
                    "native": readRequired(readBoolean),
                ]))),
                "has_optics": readOptional(readBoolean),
                "supported_film_formats": readOptional(readArray(readChoice("35mm", "120"))),
            ]))),
        ]),
        example: ToolExample(result: [
            "stocks": .array([.object([
                "id": .string("user-example"),
                "revision": readExampleRevision,
                "name": .string("Example Stock"),
                "origin": .string("user_imported"),
                "monochrome": .bool(false),
                "box_speed": .number(400),
                "has_halation": .bool(false),
            ]), .object([
                "id": .string("example-layered"),
                "revision": readExampleRevision,
                "name": .string("Example Layered Stock"),
                "origin": .string("bundled"),
                "monochrome": .bool(false),
                "box_speed": .number(400),
                "has_halation": .bool(true),
                "process_variants": .array([.object([
                    "id": .string("push1"), "name": .string("Push 1 stop"), "provenance": .string("Datasheet"),
                ])]),
                "print_variants": .array([.object([
                    "id": .string("projection"), "name": .string("Projection print"), "medium": .string("projection"),
                ])]),
                "capture_illuminants": .array([
                    .object(["id": .string("D55"), "name": .string("Daylight"), "native": .bool(true)]),
                    .object(["id": .string("tungsten-3200"), "name": .string("Tungsten 3200 K"), "native": .bool(false)]),
                ]),
                "has_optics": .bool(true),
                "supported_film_formats": .array([.string("35mm"), .string("120")]),
            ])]),
        ])
    )

    static func readOptional(_ schema: ToolSchema) -> ToolField {
        ToolField(schema, stage: .two)
    }
}

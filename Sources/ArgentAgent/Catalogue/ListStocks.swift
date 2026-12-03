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
            ])]),
        ])
    )
}

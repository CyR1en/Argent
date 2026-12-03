package enum AgentComparisonMode: String, CaseIterable, Sendable {
    case stocks
    case startingPoint = "starting_point"
    case neighbours
}

extension AgentCatalogue {
    static let compareFrames = ToolDescriptor(
        "compare_frames", stage: .two,
        description: "See two to four panels at one scale in one JPEG. When pending is positive, repeat the same call to fill the comparison. Use a reference from list_frames or status. With mode stocks, pass two to four distinct entries from list_stocks (id and revision). An optional try_settings.exposure applies equally to all stock panels. With starting_point, see the frame's pinned Auto or Original beside its edit. With neighbours, see the frame and its adjacent frames in capture order.",
        readOnly: true,
        inputSchema: .object([
            "reference": readRequired(frameReferenceSchema),
            "mode": readRequired(compareMode),
            "stocks": ToolField(readArray(compareStockReference, minimum: 2, maximum: 4), stage: .two),
            "try_settings": ToolField(.object(["exposure": readRequired(readNumber(-5, 5))]), stage: .two),
        ]),
        outputSchema: .object([
            "mode": readRequired(compareMode),
            "panels": readRequired(readArray(.object(comparePanelFields), minimum: 2, maximum: 4)),
            "pixel_size": readRequired(rollViewPixelSize),
            "pending": readRequired(readInteger(0, 3)),
            "next": ToolField(resultLabelSchema, stage: .two),
        ]),
        example: ToolExample(arguments: [
            "reference": .object(readExampleReference), "mode": .string("starting_point"),
        ], result: [
            "mode": .string("starting_point"),
            "panels": .array([
                .object(compareExampleTile.merging([
                    "id": .string("A"), "picture": .string("starting_point"), "starting_point": .string("auto"),
                ]) { _, new in new }),
                .object(compareExampleTile.merging(["id": .string("B")]) { _, new in new }),
            ]),
            "pixel_size": .object(["width": .integer(1048), "height": .integer(554)]),
            "pending": .integer(0),
        ])
    )

    private static let compareExampleTile = rollViewExampleTile.merging([
        "pixel_size": .object(["width": .integer(512), "height": .integer(384)]),
    ]) { _, new in new }

    private static let compareMode = readChoice(AgentComparisonMode.allCases.map(\.rawValue))
    private static let compareStockID = ToolSchema([
        "type": .string("string"), "pattern": .string("^(?!user-$)[A-Za-z0-9_-]+$"),
    ])
    private static let compareStockReference = ToolSchema.object([
        "id": readRequired(compareStockID),
        "revision": readRequired(readRevision),
    ])

    private static let comparePanelFields = rollViewTileFields.merging([
        "stock": ToolField(.object([
            "id": readRequired(compareStockID),
            "revision": readRequired(readRevision),
            "name": readRequired(resultLabelSchema),
        ]), stage: .two),
        "starting_point": ToolField(readChoice("auto", "original"), stage: .two),
    ]) { _, new in new }

    private static func readChoice(_ values: [String]) -> ToolSchema {
        ToolSchema(["type": .string("string"), "enum": .array(values.map(AgentValue.string))])
    }
}

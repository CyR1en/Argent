extension AgentCatalogue {
    package static let rollViewDefaultPageSize = 12
    package static let rollViewMaximumPageSize = 48
    package static let rollViewBytesPerFrame = 700

    static let viewRoll = ToolDescriptor(
        "view_roll", stage: .two,
        description: "See the open roll in capture order, including frames hidden by the sheet filter unless only is shown. Returns one JPEG and a tile-to-frame map with linear sRGB luminance, clipping and channel means measured before labelling. Tiles without film are marked. When pending is positive, repeat the same call to fill the page. Pages default to \(rollViewDefaultPageSize) frames, up to \(rollViewMaximumPageSize). Pass next_cursor as cursor with the same only for the next page.",
        readOnly: true,
        inputSchema: .object([
            "page_size": ToolField(ToolSchema([
                "type": .string("integer"), "minimum": .integer(1),
                "maximum": .integer(Int64(rollViewMaximumPageSize)), "default": .integer(Int64(rollViewDefaultPageSize)),
            ]), stage: .two),
            "cursor": ToolField(rollViewCursor, stage: .two),
            "only": frameFilterField,
        ]),
        outputSchema: .object([
            "tiles": readRequired(readArray(.object(rollViewTileFields), maximum: rollViewMaximumPageSize)),
            "pixel_size": readRequired(readNullable(rollViewPixelSize)),
            "next_cursor": readRequired(readNullable(rollViewCursor)),
            "pending": readRequired(readInteger(0, Int64(rollViewMaximumPageSize - 1))),
            "next": ToolField(resultLabelSchema, stage: .two),
        ]),
        example: ToolExample(arguments: ["page_size": .integer(1)], result: [
            "tiles": .array([.object(rollViewExampleTile)]),
            "pixel_size": .object(["width": .integer(272), "height": .integer(298)]),
            "next_cursor": .string("00000000-0000-4000-8000-000000000001:1"),
            "pending": .integer(0),
        ])
    )

    private static let rollViewCursor = ToolSchema([
        "type": .string("string"),
        "pattern": .string("^[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}:[1-9][0-9]{0,18}$"),
    ])

    static let rollViewPixelSize = ToolSchema.object([
        "width": readRequired(readInteger(1)),
        "height": readRequired(readInteger(1)),
    ])

    static let rollViewTileFields: [String: ToolField] = [
        "id": readRequired(ToolSchema(["type": .string("string"), "pattern": .string("^[A-Z0-9]{1,32}$")])),
        "name": readRequired(resultLabelSchema),
        "reference": readRequired(frameReferenceSchema),
        "picture": readRequired(readNullable(readChoice(AgentFramePicture.edited.rawValue,
                                                        AgentFramePicture.startingPoint.rawValue,
                                                        AgentFramePicture.neutral.rawValue))),
        "frame_changed": readRequired(readBoolean),
        "pixel_size": readRequired(readNullable(rollViewPixelSize)),
        "measurements": readRequired(readNullable(rollViewMeasurements)),
        "issue": ToolField(readChoice("source_unavailable", "preview_unavailable", "stock_missing", "not_ready"), stage: .two),
    ]

    private static let rollViewMeasurements: ToolSchema = {
        let fraction = readRequired(readNumber(0, 1))
        let channel = readRequired(readNumber(0, 255))
        return .object([
            "luminance": readRequired(.object(["p05": fraction, "p50": fraction, "p95": fraction])),
            "shadows_clipped": fraction,
            "highlights_clipped": fraction,
            "channel_means": readRequired(.object(["red": channel, "green": channel, "blue": channel])),
            "sample_count": readRequired(readInteger(1)),
            "ends": readRequired(readChoice("print", "display")),
            "region": readRequired(.object(["x": fraction, "y": fraction, "width": fraction, "height": fraction])),
        ])
    }()

    static let rollViewExampleTile: AgentObject = [
        "id": .string("F01"),
        "name": .string("DSC00001"),
        "reference": .object(readExampleReference),
        "picture": .string("edited"),
        "frame_changed": .bool(false),
        "pixel_size": .object(["width": .integer(256), "height": .integer(192)]),
        "measurements": .object([
            "luminance": .object(["p05": .number(0.08), "p50": .number(0.23), "p95": .number(0.7)]),
            "shadows_clipped": .number(0),
            "highlights_clipped": .number(0),
            "channel_means": .object(["red": .number(124), "green": .number(112), "blue": .number(103)]),
            "sample_count": .integer(49_152),
            "ends": .string("print"),
            "region": .object(["x": .number(0), "y": .number(0), "width": .number(1), "height": .number(1)]),
        ]),
    ]

    package static func rollViewInputError(_ arguments: AgentObject, tool name: String) -> AgentToolResult? {
        let tool = name == viewRoll.name ? viewRoll : compareFrames
        return MCPValidation.validate(.object(arguments), against: tool.inputSchema.json(at: .two))?.result
    }
}

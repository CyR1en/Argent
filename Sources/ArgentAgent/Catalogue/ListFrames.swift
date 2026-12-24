/// The frames of the open roll that a tool's `only` keeps. `shown` is what the person's own sheet filter shows.
public enum AgentFrameFilter: String, CaseIterable, Sendable {
    case flagged, unflagged, shown, edited, unedited
}

extension AgentCatalogue {
    static let frameFilterField = ToolField(ToolSchema([
        "enum": .array(AgentFrameFilter.allCases.map { .string($0.rawValue) }),
    ]), stage: .two)

    public static let listFramesDefaultPageSize = 24
    /// A host cuts a longer text before its model reads it: Codex 0.180.0 at 40,000 bytes and Claude Code 2.1.357 at 50,000.
    public static let listFramesMaximumPageSize = 64

    static let listFrames = ToolDescriptor(
        "list_frames", stage: .two,
        description: "List the open roll in capture order, including frames hidden by the sheet filter unless only is shown. Pages default to \(listFramesDefaultPageSize) frames and allow up to \(listFramesMaximumPageSize). Pass next_cursor with the same only for the next page. A null exposure field means unknown. Pixel dimensions are the raw crop before rotation. Use frame references, since names can repeat.",
        readOnly: true,
        inputSchema: .object([
            "page_size": ToolField(readInteger(1, Int64(listFramesMaximumPageSize)), stage: .two),
            "cursor": ToolField(readCursor, stage: .two),
            "only": frameFilterField,
        ]),
        outputSchema: .object([
            "frames": readRequired(readArray(.object([
                "reference": readRequired(frameReferenceSchema),
                "name": readRequired(resultLabelSchema),
                "gap_seconds": readRequired(readNullable(readNumber(0))),
                "iso": readRequired(readNullable(readInteger(1))),
                "shutter_seconds": readRequired(readNullable(readNumber(0))),
                "aperture": readRequired(readNullable(readNumber(0))),
                "focal_length_mm": readRequired(readNullable(readNumber(0))),
                "pixel_size": readRequired(readNullable(.object([
                    "width": readRequired(readInteger(1)),
                    "height": readRequired(readInteger(1)),
                ]))),
                "flagged": readRequired(readBoolean),
                "edited": readRequired(readBoolean),
                "edited_parts": readRequired(editedPartsSchema),
                "has_own_stock": readRequired(readBoolean),
                "has_develop_receipt": readRequired(readBoolean),
                "has_issue": readRequired(readBoolean),
            ]), maximum: listFramesMaximumPageSize)),
            "next_cursor": readRequired(readNullable(readCursor)),
        ]),
        example: ToolExample(arguments: ["page_size": .integer(1)], result: [
            "frames": .array([.object([
                "reference": .object(readExampleReference),
                "name": .string("DSC00001"),
                "gap_seconds": .null,
                "iso": .integer(400),
                "shutter_seconds": .number(0.004),
                "aperture": .number(2.8),
                "focal_length_mm": .null,
                "pixel_size": .null,
                "flagged": .bool(true),
                "edited": .bool(false),
                "edited_parts": .array([]),
                "has_own_stock": .bool(false),
                "has_develop_receipt": .bool(false),
                "has_issue": .bool(false),
            ])]),
            "next_cursor": .string("00000000-0000-4000-8000-000000000001:1"),
        ])
    )

    static let readCursor = ToolSchema([
        "type": .string("string"),
        "pattern": .string("^[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}:[1-9][0-9]{0,18}$"),
    ])

    static let readExampleReference: AgentObject = [
        "opening_id": .string("00000000-0000-4000-8000-000000000001"),
        "frame_id": .string("00000000-0000-4000-8000-000000000002"),
        "revision": readExampleRevision,
    ]
    static let readExampleRevision = AgentValue.string(String(repeating: "a", count: 64))

    static let readBoolean = ToolSchema(["type": .string("boolean")])
    static let readUUID = ToolSchema(["type": .string("string"), "format": .string("uuid")])
    static let readRevision = ToolSchema(["type": .string("string"), "pattern": .string("^[0-9a-f]{64}$")])

    static func readRequired(_ schema: ToolSchema) -> ToolField {
        ToolField(schema, stage: .two, required: true)
    }

    static func readNullable(_ schema: ToolSchema) -> ToolSchema {
        ToolSchema(alternatives: ["anyOf": [schema, ToolSchema(["type": .string("null")])]])
    }

    static func readChoice(_ values: String...) -> ToolSchema {
        readChoice(values)
    }

    static func readChoice(_ values: [String]) -> ToolSchema {
        ToolSchema(["type": .string("string"), "enum": .array(values.map(AgentValue.string))])
    }

    static func readArray(_ item: ToolSchema, minimum: Int? = nil, maximum: Int? = nil) -> ToolSchema {
        var keywords: AgentObject = ["type": .string("array")]
        keywords["minItems"] = minimum.map { .integer(Int64($0)) }
        keywords["maxItems"] = maximum.map { .integer(Int64($0)) }
        return ToolSchema(keywords, subschemas: ["items": item])
    }

    static func readInteger(_ minimum: Int64, _ maximum: Int64? = nil) -> ToolSchema {
        var keywords: AgentObject = ["type": .string("integer"), "minimum": .integer(minimum)]
        keywords["maximum"] = maximum.map(AgentValue.integer)
        return ToolSchema(keywords)
    }

    static func readNumber(_ minimum: Int64? = nil, _ maximum: Int64? = nil) -> ToolSchema {
        var keywords: AgentObject = ["type": .string("number")]
        keywords["minimum"] = minimum.map(AgentValue.integer)
        keywords["maximum"] = maximum.map(AgentValue.integer)
        return ToolSchema(keywords)
    }
}

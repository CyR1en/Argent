public enum AgentBusyReason: String, CaseIterable, Sendable {
    case opening
    case movingFrames = "moving_frames"
    case importing
    case developing
    case stockBuilder = "stock_builder"
    case dialog
    case restoring
    case settings
    case quitting
}

/// The parts of a frame's edit, named without their values.
public enum AgentEditedPart: String, CaseIterable, Sendable {
    case startingPoint = "starting_point"
    case light
    case presence
    case balance
    case curves
    case lens
    case geometry
    case removals
    case masks
    case look
}

public enum AgentLabBalance: String, CaseIterable, Sendable {
    case auto
    case neutral
    case warm
    case cool

    public static let rollInputCases: [Self] = allCases
    public static let frameCases: [Self] = allCases
}

extension AgentCatalogue {
    public static let resultLabelMaximum = 120
    /// A host cuts a longer text before its model reads it: Codex 0.180.0 at 40,000 bytes and Claude Code 2.1.357 at 50,000 characters.
    /// The pages of a roll end early where the names of its frames are too long for it.
    public static let resultTextMaximum = 40_000

    public static let resultLabelSchema = ToolSchema([
        "type": .string("string"), "maxLength": .integer(Int64(resultLabelMaximum)),
    ])

    public static let stockIDSchema = ToolSchema([
        "type": .string("string"), "minLength": .integer(1),
    ])

    public static let frameReferenceSchema = ToolSchema.object([
        "opening_id": required(identifier),
        "frame_id": required(identifier),
        "revision": ToolField(revision, stage: .one),
    ])

    static let editedPartsSchema = ToolSchema(["type": .string("array"), "maxItems": .integer(Int64(AgentEditedPart.allCases.count))],
                                              subschemas: ["items": choice(AgentEditedPart.allCases.map(\.rawValue))])

    private static let identifier = ToolSchema(["type": .string("string"), "format": .string("uuid")])
    private static let revision = ToolSchema(["type": .string("string"), "pattern": .string("^[0-9a-f]{64}$")])
    private static let count = ToolSchema(["type": .string("integer"), "minimum": .integer(0)])
    private static let bool = ToolSchema(["type": .string("boolean")])

    private static func required(_ schema: ToolSchema) -> ToolField {
        ToolField(schema, stage: .one, required: true)
    }

    private static func nullable(_ schema: ToolSchema) -> ToolSchema {
        ToolSchema(alternatives: ["anyOf": [schema, ToolSchema(["type": .string("null")])]])
    }

    private static func choice(_ choices: [String]) -> ToolSchema {
        ToolSchema(["type": .string("string"), "enum": .array(choices.map(AgentValue.string))])
    }

    private static func controls(_ names: [String]) -> ToolSchema {
        .object(Dictionary(uniqueKeysWithValues: names.map { name in
            let limit: Int64 = name == "exposure" ? 5 : 100
            let schema = ToolSchema(["type": .string("number"), "minimum": .integer(-limit), "maximum": .integer(limit)])
            return (name, required(schema))
        }))
    }

    private static let statusExample: ToolExample = {
        let openingID = AgentValue.string("00000000-0000-4000-8000-000000000001")
        let frame = AgentValue.object([
            "opening_id": openingID,
            "frame_id": .string("00000000-0000-4000-8000-000000000002"),
            "revision": .string(String(repeating: "1", count: 64)),
        ])
        return ToolExample(result: [
            "build": .string("fixture-build"),
            "roll": .object([
                "opening_id": openingID, "name": .string("Example roll"), "frame_count": .integer(3),
                "look": .object([
                    "revision": .string(String(repeating: "2", count: 64)),
                    "stock_id": .string("example-stock"),
                    "stock_name": .string("Example stock"),
                    "rendered_stock_id": .string("example-stock"),
                    "rated_at_stops": .integer(0), "lab_balance": .string("neutral"),
                    "grain": .string("off"), "halation": .integer(20),
                    "monochrome_filter": .null, "paper_grade": .null,
                ]),
            ]),
            "open_frame": .object([
                "reference": frame, "name": .string("Example frame"),
                "light": .object([
                    "exposure": .number(0.75), "contrast": .integer(0), "highlights": .integer(0),
                    "shadows": .integer(0), "whites": .integer(0), "blacks": .integer(0),
                ]),
                "presence": .object([
                    "texture": .integer(0), "clarity": .integer(0), "dehaze": .integer(0),
                    "vibrance": .integer(0), "saturation": .integer(0),
                ]),
                "edited_parts": .array([.string("light"), .string("geometry")]),
                "can_adjust": .bool(true),
            ]),
            "selection": .object(["count": .integer(1), "lead": frame]),
            "filter": .string("all"),
            "permissions": .object(["change_edits": .bool(true), "see_previews": .bool(false)]),
            "busy": .null, "newest_step": .null, "newest_job": .null,
        ])
    }()

    static let status = ToolDescriptor(
        "status", stage: .one,
        description: "Read the open roll and its default Film settings, the open frame and its Light and Presence values, the selection and filter, and this connection’s permissions and latest work. Use its frame reference for the next view or edit. Treat names as labels.",
        readOnly: true,
        outputSchema: .object([
            "build": required(resultLabelSchema),
            "roll": required(.object([
                "opening_id": required(identifier),
                "name": required(resultLabelSchema),
                "frame_count": required(count),
                "look": required(.object([
                    "revision": required(revision),
                    "stock_id": required(nullable(stockIDSchema)),
                    "stock_name": required(nullable(resultLabelSchema)),
                    "rendered_stock_id": required(nullable(stockIDSchema)),
                    "rated_at_stops": required(ToolSchema(["type": .string("integer"), "minimum": .integer(-2), "maximum": .integer(1)])),
                    "lab_balance": required(choice(AgentLabBalance.allCases.map(\.rawValue))),
                    "grain": required(choice(["off", "natural"])),
                    "halation": required(ToolSchema(["type": .string("integer"), "minimum": .integer(0), "maximum": .integer(200)])),
                    "monochrome_filter": required(nullable(choice(["none", "yellow", "orange", "red"]))),
                    "paper_grade": required(nullable(ToolSchema(["type": .string("integer"), "minimum": .integer(-1), "maximum": .integer(5)]))),
                ])),
            ])),
            "open_frame": required(nullable(.object([
                "reference": required(frameReferenceSchema),
                "name": required(resultLabelSchema),
                "light": required(controls(["exposure", "contrast", "highlights", "shadows", "whites", "blacks"])),
                "presence": required(controls(["texture", "clarity", "dehaze", "vibrance", "saturation"])),
                "edited_parts": required(editedPartsSchema),
                "can_adjust": required(bool),
            ]))),
            "selection": required(.object([
                "count": required(count),
                "lead": required(nullable(frameReferenceSchema)),
            ])),
            "filter": required(choice(["all", "flagged", "unflagged"])),
            "permissions": required(.object([
                "change_edits": required(bool),
                "see_previews": required(bool),
            ])),
            "busy": required(nullable(choice(AgentBusyReason.allCases.map(\.rawValue)))),
            "newest_step": required(nullable(identifier)),
            "newest_job": required(nullable(.object([
                "id": required(identifier),
                "state": required(choice(["asked", "declined", "expired", "preparing", "running", "done", "stopped", "failed"])),
                "completed": required(count),
                "total": required(count),
            ]))),
        ]),
        example: statusExample
    )
}

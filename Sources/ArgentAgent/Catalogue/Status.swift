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

extension AgentCatalogue {
    public static let resultLabelMaximum = 120

    public static let resultLabelSchema = ToolSchema([
        "type": .string("string"), "maxLength": .integer(Int64(resultLabelMaximum)),
    ])

    public static let stockIDSchema = ToolSchema([
        "type": .string("string"), "pattern": .string("^[A-Za-z0-9_-]+(?![\\s\\S])"),
    ])

    public static let frameReferenceSchema = ToolSchema.object([
        "opening_id": required(identifier),
        "frame_id": required(identifier),
        "revision": ToolField(revision, stage: .one),
    ])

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
                    "lab_balance": required(choice(["auto", "neutral", "warm", "cool"])),
                    "grain": required(choice(["off", "natural"])),
                    "halation": required(ToolSchema(["type": .string("integer"), "minimum": .integer(0), "maximum": .integer(200)])),
                    "monochrome_filter": required(nullable(choice(["none", "yellow", "orange", "red"]))),
                    "paper_grade": required(nullable(ToolSchema(["type": .string("integer"), "minimum": .integer(0), "maximum": .integer(5)]))),
                ])),
            ])),
            "open_frame": required(nullable(.object([
                "reference": required(frameReferenceSchema),
                "name": required(resultLabelSchema),
                "light": required(controls(["exposure", "contrast", "highlights", "shadows", "whites", "blacks"])),
                "presence": required(controls(["texture", "clarity", "dehaze", "vibrance", "saturation"])),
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
        ])
    )
}

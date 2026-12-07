extension AgentCatalogue {
    package static let setRollLook = ToolDescriptor(
        "set_roll_look", stage: .two,
        description: "Set the open roll's look in one Undo step. Take opening_id and the look revision from status. To set Stock, send its id and revision from list_stocks. Send only the controls to change. Lens filter and Paper grade require a monochrome stock. list_stocks gives film look IDs. Each frame keeps its own overrides. The save outcome refers to the roll's look record.",
        readOnly: false,
        inputSchema: ToolSchema(
            ["type": .string("object"), "additionalProperties": .bool(false), "minProperties": .integer(3)],
            properties: [
                "opening_id": rollLookField(rollLookID),
                "revision": rollLookField(rollLookRevision),
                "stock": rollLookField(.object([
                    "id": rollLookField(rollLookStockID),
                    "revision": rollLookField(rollLookRevision),
                ]), required: false),
                "rated_at_stops": rollLookField(rollLookRating, required: false),
                "lab_balance": rollLookField(rollLookInputBalance, required: false),
                "monochrome_filter": rollLookField(rollLookFilter, required: false),
                "paper_grade": rollLookField(rollLookGrade, required: false),
                "process_id": rollLookField(rollLookNullable(rollLookString), required: false),
                "print_medium_id": rollLookField(rollLookNullable(rollLookString), required: false),
                "film_format": rollLookField(rollLookFormat, required: false),
                "capture_illuminant_id": rollLookField(rollLookNullable(rollLookString), required: false),
                "spatial_optics": rollLookField(rollLookBoolean, required: false),
            ]
        ),
        outputSchema: ToolSchema(alternatives: ["oneOf": [
            rollLookResult(applied: false, save: nil), rollLookResult(applied: false, save: "save_failed"),
            rollLookResult(applied: true, save: "saved"), rollLookResult(applied: true, save: "save_failed"),
        ]]),
        example: rollLookExample
    )

    private static let rollLookExample: ToolExample = {
        let opening = AgentValue.string("11111111-1111-4111-8111-111111111111")
        let stock = AgentValue.string("fixture-colour")
        return ToolExample(
            arguments: [
                "opening_id": opening, "revision": .string(String(repeating: "a", count: 64)),
                "stock": .object(["id": stock, "revision": .string(String(repeating: "b", count: 64))]),
                "rated_at_stops": .integer(-1), "lab_balance": .string("warm"),
            ],
            result: [
                "opening_id": opening, "outcome": .string("applied"),
                "look": .object([
                    "revision": .string(String(repeating: "c", count: 64)),
                    "stock_id": stock, "rendered_stock_id": stock,
                    "rated_at_stops": .integer(-1), "lab_balance": .string("warm"),
                    "monochrome_filter": .null, "paper_grade": .null,
                    "process_id": .null, "print_medium_id": .null, "film_format": .string("35mm"),
                    "capture_illuminant_id": .null, "spatial_optics": .bool(false),
                ]),
                "step_id": .string("22222222-2222-4222-8222-222222222222"), "save": .string("saved"),
            ]
        )
    }()

    package static let rollLookBlockingReferenceLimit = 3
    package static let rollLookBaselineRefusal = ToolSchema.object([
        "code": rollLookField(rollLookChoice(["not_ready"])),
        "field": rollLookField(rollLookChoice(["stock"])),
        "reason": rollLookField(rollLookChoice(["baseline_outdated", "adjustment_unavailable"])),
        "next": rollLookField(ToolSchema(["type": .string("string"), "minLength": .integer(1)])),
        "frame_count": rollLookField(ToolSchema(["type": .string("integer"), "minimum": .integer(1)])),
        "references": rollLookField(ToolSchema([
            "type": .string("array"), "minItems": .integer(1),
            "maxItems": .integer(Int64(rollLookBlockingReferenceLimit)), "uniqueItems": .bool(true),
        ], subschemas: ["items": .object([
            "opening_id": rollLookField(rollLookID), "frame_id": rollLookField(rollLookID),
            "revision": rollLookField(rollLookRevision, required: false),
        ])])),
    ])

    private static func rollLookResult(applied: Bool, save: String?) -> ToolSchema {
        var fields: [String: ToolField] = [
            "outcome": rollLookField(rollLookChoice([applied ? "applied" : "unchanged"])),
            "opening_id": rollLookField(rollLookID),
            "look": rollLookField(.object([
                "revision": rollLookField(rollLookRevision),
                "stock_id": rollLookField(rollLookNullable(rollLookStockID)),
                "rendered_stock_id": rollLookField(rollLookNullable(rollLookStockID)),
                "rated_at_stops": rollLookField(rollLookRating),
                "lab_balance": rollLookField(rollLookBalance),
                "monochrome_filter": rollLookField(rollLookNullable(rollLookFilter)),
                "paper_grade": rollLookField(rollLookNullable(rollLookGrade)),
                "process_id": rollLookField(rollLookNullable(rollLookStockID)),
                "print_medium_id": rollLookField(rollLookNullable(rollLookStockID)),
                "film_format": rollLookField(rollLookFormat),
                "capture_illuminant_id": rollLookField(rollLookNullable(rollLookStockID)),
                "spatial_optics": rollLookField(rollLookBoolean),
            ])),
        ]
        // Keep the branches distinct when the result builder drops unknown fields.
        let forbidden = rollLookField(ToolSchema(["not": .object([:])]), required: false)
        fields["save"] = save.map { rollLookField(rollLookChoice([$0])) } ?? forbidden
        fields["next"] = save == "save_failed"
            ? rollLookField(ToolSchema(["type": .string("string"), "minLength": .integer(1)]))
            : forbidden
        if applied {
            fields["step_id"] = rollLookField(rollLookID)
        }
        return .object(fields)
    }

    private static let rollLookID = ToolSchema(["type": .string("string"), "format": .string("uuid")])
    private static let rollLookRevision = ToolSchema(["type": .string("string"), "pattern": .string("^[0-9a-f]{64}$")])
    private static let rollLookStockID = ToolSchema(["type": .string("string"), "minLength": .integer(1)])
    private static let rollLookRating = rollLookInteger(-2, 1)
    private static let rollLookInputBalance = rollLookChoice(AgentLabBalance.rollInputCases.map(\.rawValue))
    private static let rollLookBalance = rollLookChoice(AgentLabBalance.allCases.map(\.rawValue))
    private static let rollLookFilter = rollLookChoice(["none", "yellow", "orange", "red"])
    private static let rollLookGrade = rollLookInteger(-1, 5)
    private static let rollLookFormat = rollLookChoice(["35mm", "120"])
    private static let rollLookBoolean = ToolSchema(["type": .string("boolean")])
    /// The film look's IDs as a call sends them, kept to the type alone for the catalogue's budget: the handler refuses an
    /// empty one, or one the stock does not list, naming its field.
    private static let rollLookString = ToolSchema(["type": .string("string")])

    private static func rollLookField(_ schema: ToolSchema, required: Bool = true) -> ToolField {
        ToolField(schema, stage: .two, required: required)
    }

    private static func rollLookChoice(_ values: [String]) -> ToolSchema {
        ToolSchema(["type": .string("string"), "enum": .array(values.map(AgentValue.string))])
    }

    private static func rollLookInteger(_ minimum: Int64, _ maximum: Int64) -> ToolSchema {
        ToolSchema(["type": .string("integer"), "minimum": .integer(minimum), "maximum": .integer(maximum)])
    }

    private static func rollLookNullable(_ schema: ToolSchema) -> ToolSchema {
        ToolSchema(alternatives: ["anyOf": [schema, ToolSchema(["type": .string("null")])]])
    }
}

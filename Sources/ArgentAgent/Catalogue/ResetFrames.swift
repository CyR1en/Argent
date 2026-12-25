extension AgentCatalogue {
    static let resetFrames = ToolDescriptor(
        "reset_frames", stage: .two,
        description: "Reset up to \(adjustmentBatchLimit) named frames in one Undo step. Use references with revisions from list_frames or get_frame. Current Auto clears the manual edit and releases its pin. Original clears the manual edit and starts from Original. Both keep film overrides and skip frames with removals. Same as roll clears film overrides and keeps the manual edit. Part clears just Light, Balance, Presence, Curves, Lens, Masks or Geometry and keeps removals.",
        readOnly: false,
        inputSchema: ToolSchema(
            ["type": .string("object"), "additionalProperties": .bool(false)],
            properties: [
                "references": .init(PasteResetSchema.references, stage: .two, required: true),
                "mode": .init(PasteResetSchema.choice(["current_auto", "original", "same_as_roll", "part"]),
                              stage: .two, required: true),
                "part": .init(PasteResetSchema.choice(["light", "balance", "presence", "curves", "lens", "masks", "geometry"]), stage: .two),
            ],
            subschemas: [
                "if": PasteResetSchema.whenMode("part"),
                "then": PasteResetSchema.requiring("part"),
                "else": ToolSchema(subschemas: ["not": PasteResetSchema.requiring("part")]),
            ]
        ),
        outputSchema: PasteResetSchema.result(),
        example: ToolExample(
            arguments: ["references": .array([PasteResetSchema.exampleDestination]), "mode": .string("current_auto")],
            result: PasteResetSchema.exampleResult
        )
    )

    package static func pasteResetInputError(_ call: AgentCall, stage: AgentStage) -> AgentToolResult? {
        guard let tool = tools(at: stage).first(where: { $0.name == call.tool }) else {
            return AgentToolResult(code: .invalidArguments)
        }
        return MCPValidation.validate(.object(call.arguments), against: tool.inputSchema.json(at: stage))?.result
    }
}

enum PasteResetSchema {
    static let uuid = ToolSchema(["type": .string("string"), "format": .string("uuid")])
    static let revision = ToolSchema(["type": .string("string"), "pattern": .string("^[0-9a-f]{64}$")])
    static let reference = object(["opening_id": uuid, "frame_id": uuid, "revision": revision])
    static let references = ToolSchema([
        "type": .string("array"), "minItems": .integer(1),
        "maxItems": .integer(Int64(AgentCatalogue.adjustmentBatchLimit)),
    ], subschemas: ["items": reference])

    static func choice(_ values: [String]) -> ToolSchema {
        ToolSchema(["type": .string("string"), "enum": .array(values.map(AgentValue.string))])
    }

    static func whenMode(_ mode: String) -> ToolSchema {
        ToolSchema(properties: ["mode": .init(choice([mode]), stage: .two, required: true)])
    }

    static func requiring(_ name: String) -> ToolSchema {
        ToolSchema(["required": .array([.string(name)])])
    }

    static func object(_ fields: [String: ToolSchema]) -> ToolSchema {
        .object(fields.mapValues { .init($0, stage: .two, required: true) })
    }

    static func result(pendingMasks: Bool = false) -> ToolSchema {
        var applied = object([
            "reference": reference, "outcome": choice(["applied"]),
            "save": choice(["saving", "saved", "save_failed"]),
            "published": ToolSchema(alternatives: ["anyOf": [
                ToolSchema(["type": .string("boolean")]), ToolSchema(["type": .string("null")]),
            ]]),
        ]).properties ?? [:]
        if pendingMasks {
            applied["pending_masks"] = .init(ToolSchema(["type": .string("array")], subschemas: [
                "items": object([
                    "id": uuid, "kind": choice(["sky", "subject", "person", "background"]),
                    "state": choice(["pending"]),
                ]),
            ]), stage: .two)
        }
        let skippedFields = [
            "reference": reference, "outcome": choice(["skipped"]),
            "code": choice(["roll_changed", "unknown_reference", "edit_changed", "frame_busy", "timed_out",
                            "source_unavailable", "stock_missing", "removals_present", "internal_error"]),
            "next": ToolSchema(["type": .string("string")]),
        ]
        let skipped = object(skippedFields)
        let notReady = object(skippedFields.merging([
            "code": choice(["not_ready"]), "reason": AgentCatalogue.frameReadinessReason,
        ]) { _, new in new })
        let unchanged = object(["reference": reference, "outcome": choice(["unchanged"])])
        let outcome = ToolSchema(alternatives: ["oneOf": [.object(applied), unchanged, skipped, notReady]])
        return .object([
            "step_id": .init(uuid, stage: .two),
            "outcomes": .init(ToolSchema([
                "type": .string("array"), "minItems": .integer(1),
                "maxItems": .integer(Int64(AgentCatalogue.adjustmentBatchLimit)),
            ], subschemas: ["items": outcome]), stage: .two, required: true),
        ])
    }

    static let exampleDestination = exampleReference("22222222-2222-4222-8222-222222222222")

    static func exampleReference(_ frameID: String, revision: String = String(repeating: "a", count: 64)) -> AgentValue {
        .object([
            "opening_id": .string("11111111-1111-4111-8111-111111111111"),
            "frame_id": .string(frameID), "revision": .string(revision),
        ])
    }

    static let exampleResult: AgentObject = [
        "step_id": .string("33333333-3333-4333-8333-333333333333"),
        "outcomes": .array([.object([
            "reference": exampleReference("22222222-2222-4222-8222-222222222222", revision: String(repeating: "b", count: 64)),
            "outcome": .string("applied"), "save": .string("saved"), "published": .bool(true),
        ])]),
    ]
}

extension AgentCatalogue {
    package static let adjustmentBatchLimit = 36

    static let adjustFrames = ToolDescriptor(
        "adjust_frames", stage: .one,
        description: "Set Light and Presence on the frame open on the roll page. Take its reference and revision from status. Send only the values to change. Exposure is in EV. Other values use the inspector's scale. Changes form one Undo step in Argent.",
        readOnly: false,
        inputSchema: ToolSchema(adjustmentInputKeywords, properties: singleAdjustmentFields),
        outputSchema: ToolSchema(alternatives: ["oneOf": [adjustmentResult(applied: false), adjustmentResult(applied: true)]]),
        example: adjustmentExample, laterForms: [batchAdjustFrames]
    )

    private static let batchAdjustFrames: ToolDescriptor = {
        let batchFields = [
            "light_offset": batchField(adjustmentControls(lightLimits, required: false, offset: true)),
            "presence_offset": batchField(adjustmentControls(presenceLimits, required: false, offset: true)),
            "curves": batchField(adjustmentCurves),
            "lens": batchField(adjustmentLens),
            "look": batchField(adjustmentLook),
        ]
        func requires(_ field: String) -> ToolSchema {
            ToolSchema(["required": .array([.string(field)])])
        }
        let single = ToolSchema(requires("reference").keywords, subschemas: [
            "not": ToolSchema(alternatives: ["anyOf": (["references"] + batchFields.keys.sorted()).map(requires)]),
        ])
        let batch = ToolSchema(requires("references").keywords, subschemas: ["not": requires("reference")])
        var fields = singleAdjustmentFields.merging(batchFields) { _, new in new }
        fields["reference"] = adjustmentField(adjustmentReference, required: false)
        fields["references"] = batchField(adjustmentReferences)
        return ToolDescriptor(
            "adjust_frames", stage: .two,
            description: "Set Light, Presence, Curve, Lens, or frame look on up to \(adjustmentBatchLimit) frames in one Undo step. Take references with revisions from list_frames or get_frame. Use offsets only for Light and Presence. Exposure is in EV.",
            readOnly: false,
            inputSchema: ToolSchema(adjustmentInputKeywords, properties: fields, alternatives: ["oneOf": [single, batch]]),
            outputSchema: ToolSchema(alternatives: ["oneOf": [adjustmentResult(applied: false), adjustmentResult(applied: true), batchAdjustmentResult]]),
            example: batchAdjustmentExample
        )
    }()

    private static let adjustmentInputKeywords: AgentObject = [
        "type": .string("object"), "additionalProperties": .bool(false), "minProperties": .integer(2),
    ]

    private static let singleAdjustmentFields = [
        "reference": adjustmentField(adjustmentReference),
        "light": adjustmentField(adjustmentControls(lightLimits, required: false), required: false),
        "presence": adjustmentField(adjustmentControls(presenceLimits, required: false), required: false),
    ]

    private static func adjustmentResult(applied: Bool) -> ToolSchema {
        var fields: [String: ToolField] = [
            "outcome": adjustmentField(adjustmentChoice([applied ? "applied" : "unchanged"])),
            "reference": adjustmentField(adjustmentReference),
            "light": adjustmentField(adjustmentControls(lightLimits, required: true)),
            "presence": adjustmentField(adjustmentControls(presenceLimits, required: true)),
        ]
        if applied {
            fields["step_id"] = adjustmentField(adjustmentID)
            fields["save"] = adjustmentField(adjustmentChoice(["saving", "saved", "save_failed"]))
            fields["published"] = adjustmentField(ToolSchema(alternatives: ["anyOf": [
                ToolSchema(["type": .string("boolean")]),
                ToolSchema(["type": .string("null")]),
            ]]))
        }
        return .object(fields)
    }

    private static func exampleReference(revision: String) -> AgentValue {
        .object([
            "opening_id": .string("11111111-1111-4111-8111-111111111111"),
            "frame_id": .string("22222222-2222-4222-8222-222222222222"),
            "revision": .string(String(repeating: revision, count: 64)),
        ])
    }

    private static let adjustmentExample: ToolExample = {
        let before = exampleReference(revision: "a"), after = exampleReference(revision: "b")
        var light = lightLimits.mapValues { _ in AgentValue.integer(0) }
        light["exposure"] = .number(0.75)
        return ToolExample(
            arguments: ["reference": before, "light": .object(["exposure": .number(0.75)])],
            result: [
                "outcome": .string("applied"), "reference": after, "light": .object(light),
                "presence": .object(presenceLimits.mapValues { _ in .integer(0) }),
                "step_id": .string("33333333-3333-4333-8333-333333333333"),
                "save": .string("saved"), "published": .bool(true),
            ]
        )
    }()

    private static let batchAdjustmentExample = ToolExample(
        arguments: ["references": .array([exampleReference(revision: "a")]),
                    "light_offset": .object(["exposure": .number(0.75)])],
        result: [
            "step_id": .string("33333333-3333-4333-8333-333333333333"),
            "outcomes": .array([.object([
                "reference": exampleReference(revision: "b"), "outcome": .string("applied"),
                "save": .string("saved"), "published": .bool(true),
            ])]),
        ]
    )

    private static let adjustmentID = ToolSchema(["type": .string("string"), "format": .string("uuid")])
    private static let adjustmentReference = ToolSchema.object([
        "opening_id": adjustmentField(adjustmentID),
        "frame_id": adjustmentField(adjustmentID),
        "revision": adjustmentField(ToolSchema(["type": .string("string"), "pattern": .string("^[0-9a-f]{64}$")])),
    ])

    package static let lightLimits: [String: Int64] = [
        "exposure": 5, "contrast": 100, "highlights": 100, "shadows": 100, "whites": 100, "blacks": 100,
    ]
    package static let presenceLimits: [String: Int64] = [
        "texture": 100, "clarity": 100, "dehaze": 100, "vibrance": 100, "saturation": 100,
    ]

    private static func adjustmentControls(_ limits: [String: Int64], required: Bool, offset: Bool = false) -> ToolSchema {
        ToolSchema(
            ["type": .string("object"), "additionalProperties": .bool(false), "minProperties": .integer(1)],
            properties: limits.mapValues { limit in
                adjustmentField(offset ? ToolSchema(["type": .string("number")]) : adjustmentNumber(-limit, limit), required: required)
            }
        )
    }

    package static func batchAdjustmentInputError(_ arguments: AgentObject, stage: AgentStage) -> AgentToolResult? {
        MCPValidation.validate(.object(arguments), against: batchAdjustFrames.inputSchema.json(at: stage))?.result
    }

    private static let adjustmentReferences = ToolSchema([
        "type": .string("array"), "minItems": .integer(1), "maxItems": .integer(Int64(adjustmentBatchLimit)),
        "description": .string("Use up to \(adjustmentBatchLimit) distinct frames from this roll in place of reference. One edit applies to all. Only Light and Presence take offsets, read from each frame at the write."),
    ], subschemas: ["items": adjustmentReference])

    private static let adjustmentCurves: ToolSchema = {
        let coordinate = adjustmentField(adjustmentNumber(0, 255, integer: true))
        let point = ToolSchema.object(["input": coordinate, "output": coordinate])
        let points = ToolSchema(["type": .string("array"), "minItems": .integer(2), "maxItems": .integer(32),
            "description": .string("Replace all points. Inputs must increase from 0 to 255.")], subschemas: ["items": point])
        let regions = adjustmentPatch(Dictionary(uniqueKeysWithValues: ["shadows", "darks", "lights", "highlights"]
            .map { ($0, adjustmentNumber(-100, 100)) }))
        let channel = adjustmentPatch(["points": points, "regions": regions])
        return adjustmentPatch(["tone": channel, "red": channel, "green": channel, "blue": channel])
    }()

    private static let adjustmentLens: ToolSchema = {
        let hue = ToolSchema(["type": .string("object"), "additionalProperties": .bool(false),
            "description": .string("Replace the whole hue pair. High must be at least 10 above low.")], properties: [
                "low": adjustmentField(adjustmentNumber(0, 90)), "high": adjustmentField(adjustmentNumber(10, 100)),
            ])
        return adjustmentPatch([
            "distortion": adjustmentPatch(["on": ToolSchema(["type": .string("boolean")]), "amount": adjustmentNumber(0, 200)]),
            "defringe": adjustmentPatch(["purple_amount": adjustmentNumber(0, 20), "purple_hue": hue,
                                         "green_amount": adjustmentNumber(0, 20), "green_hue": hue]),
            "vignetting": adjustmentPatch(["amount": adjustmentNumber(-100, 100), "midpoint": adjustmentNumber(0, 100)]),
        ])
    }()

    private static let adjustmentLook: ToolSchema = {
        func inherited(_ value: ToolSchema) -> ToolSchema {
            ToolSchema(alternatives: ["anyOf": [value, ToolSchema(["type": .string("null")])]])
        }
        let stock = ToolSchema.object([
            "id": adjustmentField(ToolSchema(["type": .string("string"), "minLength": .integer(1)])),
            "revision": adjustmentField(ToolSchema(["type": .string("string"), "pattern": .string("^[0-9a-f]{64}$")])),
        ])
        return ToolSchema(["type": .string("object"), "additionalProperties": .bool(false), "minProperties": .integer(1),
            "description": .string("Set the frame's own look. Null or the roll's value follows the roll again. Use the stock id and revision from list_stocks.")],
            properties: [
                "stock": stock,
                "rated_at": adjustmentNumber(-2, 1, integer: true),
                "lab_balance": adjustmentChoice(AgentLabBalance.frameCases.map(\.rawValue)),
                "grain": adjustmentChoice(["natural", "off"]),
                "halation": adjustmentNumber(0, 200, integer: true),
                "monochrome_filter": adjustmentChoice(["none", "yellow", "orange", "red"]),
                "paper_grade": adjustmentNumber(0, 5, integer: true),
            ].mapValues { adjustmentField(inherited($0), required: false) })
    }()

    private static let batchAdjustmentResult: ToolSchema = {
        let number = adjustmentField(ToolSchema(["type": .string("number")]), required: false)
        let string = ToolSchema(["type": .string("string")])
        let common: [String: ToolField] = ["reference": adjustmentField(adjustmentReference)]
        let skippedFields = common.merging([
            "outcome": adjustmentField(adjustmentChoice(["skipped"])),
            "code": adjustmentField(adjustmentChoice([
                "roll_changed", "unknown_reference", "edit_changed", "frame_busy", "timed_out",
                "source_unavailable", "invalid_arguments", "out_of_range", "stock_missing", "stock_changed",
                "removals_present", "mask_limit", "models_missing", "internal_error",
            ])),
            "next": adjustmentField(string),
            "field": adjustmentField(string, required: false), "minimum": number, "maximum": number,
        ]) { _, new in new }
        let skipped = ToolSchema.object(skippedFields)
        let notReady = ToolSchema.object(skippedFields.merging([
            "code": adjustmentField(adjustmentChoice(["not_ready"])),
            "reason": adjustmentField(frameReadinessReason),
        ]) { _, new in new })
        let unchanged = ToolSchema.object(common.merging([
            "outcome": adjustmentField(adjustmentChoice(["unchanged"])),
        ]) { _, new in new })
        let applied = ToolSchema.object(common.merging([
            "outcome": adjustmentField(adjustmentChoice(["applied"])),
            "save": adjustmentField(adjustmentChoice(["saving", "saved", "save_failed"])),
            "published": adjustmentField(ToolSchema(alternatives: ["anyOf": [
                ToolSchema(["type": .string("boolean")]), ToolSchema(["type": .string("null")]),
            ]])),
        ]) { _, new in new })
        return .object([
            "step_id": adjustmentField(adjustmentID, required: false),
            "outcomes": adjustmentField(ToolSchema(["type": .string("array"), "minItems": .integer(1),
                "maxItems": .integer(Int64(adjustmentBatchLimit))], subschemas: [
                    "items": ToolSchema(alternatives: ["oneOf": [applied, unchanged, skipped, notReady]]),
                ])),
        ])
    }()

    static let frameReadinessReason = adjustmentChoice([
        "raw_settling", "frame_preparation", "baseline_outdated", "baseline_update_needed",
        "adjustment_unavailable", "saved_adjustments_unreadable", "adjustments_held",
    ])

    private static func adjustmentPatch(_ fields: [String: ToolSchema]) -> ToolSchema {
        ToolSchema(["type": .string("object"), "additionalProperties": .bool(false), "minProperties": .integer(1)],
                   properties: fields.mapValues { adjustmentField($0, required: false) })
    }

    private static func adjustmentNumber(_ minimum: Int64, _ maximum: Int64, integer: Bool = false) -> ToolSchema {
        ToolSchema(["type": .string(integer ? "integer" : "number"), "minimum": .integer(minimum), "maximum": .integer(maximum)])
    }

    private static func batchField(_ schema: ToolSchema) -> ToolField {
        ToolField(schema, stage: .two, required: false)
    }

    private static func adjustmentField(_ schema: ToolSchema, required: Bool = true) -> ToolField {
        ToolField(schema, stage: .one, required: required)
    }

    private static func adjustmentChoice(_ values: [String]) -> ToolSchema {
        ToolSchema(["type": .string("string"), "enum": .array(values.map(AgentValue.string))])
    }
}

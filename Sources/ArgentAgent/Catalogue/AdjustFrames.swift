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
            "light_offset": batchField(adjustmentControls(lightLimits, required: false, offset: true).listed(as: "As light.")),
            "presence_offset": batchField(adjustmentControls(presenceLimits, required: false, offset: true).listed(as: "As presence.")),
            "balance_offset": batchField(adjustmentControls(balanceLimits, required: false, offset: true).listed(as: "As balance.")),
            "curves": batchField(adjustmentCurves),
            "lens": batchField(adjustmentLens),
            "look": batchField(adjustmentLook),
        ]
        func requires(_ field: String) -> ToolSchema {
            ToolSchema(["required": .array([.string(field)])])
        }
        func target(_ field: String, minimum: Int64? = nil, without others: [String]) -> ToolSchema {
            var keywords = requires(field).keywords
            keywords["minProperties"] = minimum.map(AgentValue.integer)
            let excluded = others.count == 1 ? requires(others[0]) : ToolSchema(alternatives: ["anyOf": others.map(requires)])
            return ToolSchema(keywords, subschemas: ["not": excluded])
        }
        let targets = [
            target("reference", minimum: 2, without: ["references", "edits"] + batchFields.keys.sorted()),
            target("references", minimum: 2, without: ["reference"]),
            target("edits", without: ["reference"]),
        ]
        var fields = singleAdjustmentFields.merging(batchFields) { _, new in new }
        fields["balance"] = batchField(balanceInputSchema)
        fields["geometry"] = batchField(geometryInputSchema)
        let entry = ToolSchema.object(fields)
        fields["reference"] = adjustmentField(adjustmentReference, required: false)
        fields["references"] = batchField(adjustmentReferences)
        fields["edits"] = batchField(ToolSchema([
            "type": .string("array"), "minItems": .integer(1), "maxItems": .integer(Int64(adjustmentBatchLimit)),
            "description": .string("Each entry takes this tool's edit groups beside its reference."),
        ], subschemas: ["items": entry.listed(as: ToolSchema(["type": .string("object")], properties: ["reference": adjustmentField(adjustmentReference.listed(like: "#/properties/reference"))]))]))
        // The list leaves out oneOf, since Codex 0.180.0 shows its model what a oneOf holds and none of the fields beside it. The description
        // says the rule in words.
        let closed: AgentObject = ["type": .string("object"), "additionalProperties": .bool(false)]
        let listed = ToolSchema(closed, properties: fields.mapValues { ToolField($0.schema.listedOpen, stage: $0.stage, required: $0.required) })
        return ToolDescriptor(
            "adjust_frames", stage: .two,
            description: "Set Light, Presence, Balance, Curve, Lens, Geometry, or frame look on up to \(adjustmentBatchLimit) frames in one Undo step. Name the frames in one way, with revisions from list_frames or get_frame: references for one edit to all of them, edits when frames need different values, such as a crop each, or reference for Light, Presence, Balance or Geometry on one frame. Groups beside edits apply to every entry. Offsets go with references or edits and add to each frame's own values. Exposure is in EV.",
            readOnly: false,
            inputSchema: ToolSchema(closed, properties: fields, alternatives: ["oneOf": targets]).listed(as: listed),
            outputSchema: ToolSchema(alternatives: ["oneOf": [adjustmentResult(applied: false), adjustmentResult(applied: true), batchAdjustmentResult]]),
            example: batchAdjustmentExample,
            rule: "Name the frames in one of references, edits or reference, and send at least one group. reference takes light, presence, balance and geometry. For any other group, send that frame in references."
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
            "balance": ToolField(adjustmentControls(balanceLimits, required: true), stage: .two, required: false),
            "geometry": ToolField(geometryOutputSchema, stage: .two, required: false),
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

    package static let balanceLimits: [String: Int64] = ["warmth": 100, "magenta": 100]

    static let balanceInputSchema: ToolSchema = {
        let controls = adjustmentControls(balanceLimits, required: false)
        return ToolSchema(controls.keywords.merging([
            "description": .string("The print's color, on color stocks. Above 0 is warmer or more magenta, below 0 cooler or greener."),
        ]) { _, new in new }, properties: controls.properties)
    }()

    static func adjustmentControls(_ limits: [String: Int64], required: Bool, offset: Bool = false) -> ToolSchema {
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
        "description": .string("Up to \(adjustmentBatchLimit) different frames of this roll. Offsets are read from each frame at the write."),
    ], subschemas: ["items": adjustmentReference.listed(like: "#/properties/reference")])

    private static let adjustmentCurves: ToolSchema = {
        let coordinate = adjustmentField(adjustmentNumber(0, 255, integer: true))
        let point = ToolSchema.object(["input": coordinate, "output": coordinate])
        let points = ToolSchema(["type": .string("array"), "minItems": .integer(2), "maxItems": .integer(32),
            "description": .string("Replace all points. Inputs must increase from 0 to 255.")], subschemas: ["items": point])
        let regions = adjustmentPatch(Dictionary(uniqueKeysWithValues: ["shadows", "darks", "lights", "highlights"]
            .map { ($0, adjustmentNumber(-100, 100)) }))
        let channel = adjustmentPatch(["points": points, "regions": regions])
        let color = channel.listed(as: "As tone.")
        return adjustmentPatch(["tone": channel, "red": color, "green": color, "blue": color])
    }()

    private static let adjustmentLens: ToolSchema = {
        let hue = ToolSchema(["type": .string("object"), "additionalProperties": .bool(false),
            "description": .string("Replace the whole hue pair. High must be at least 10 above low.")], properties: [
                "low": adjustmentField(adjustmentNumber(0, 90)), "high": adjustmentField(adjustmentNumber(10, 100)),
            ])
        return adjustmentPatch([
            "distortion": adjustmentPatch(["on": ToolSchema(["type": .string("boolean")]), "amount": adjustmentNumber(0, 200)]),
            "defringe": adjustmentPatch(["purple_amount": adjustmentNumber(0, 20), "purple_hue": hue,
                                         "green_amount": adjustmentNumber(0, 20), "green_hue": hue.listed(as: "As purple_hue.")]),
            "vignetting": adjustmentPatch(["amount": adjustmentNumber(-100, 100), "midpoint": adjustmentNumber(0, 100)]),
        ])
    }()

    static let geometryPointSchema: ToolSchema = .object([
        "x": ToolField(adjustmentNumber(-16, 16), stage: .two, required: true),
        "y": ToolField(adjustmentNumber(-16, 16), stage: .two, required: true),
    ])

    static let geometryCropSchema: ToolSchema = .object([
        "x": ToolField(ToolSchema(["type": .string("number"), "minimum": .integer(0), "maximum": .number(0.95)]),
                       stage: .two, required: true),
        "y": ToolField(ToolSchema(["type": .string("number"), "minimum": .integer(0), "maximum": .number(0.95)]),
                       stage: .two, required: true),
        "width": ToolField(ToolSchema(["type": .string("number"), "minimum": .number(0.05), "maximum": .integer(1)]),
                           stage: .two, required: true),
        "height": ToolField(ToolSchema(["type": .string("number"), "minimum": .number(0.05), "maximum": .integer(1)]),
                            stage: .two, required: true),
    ])

    static let geometryCropToSchema: ToolSchema = ToolSchema([
        "type": .string("object"), "additionalProperties": .bool(false),
        "description": .string("The largest crop of this shape that fits, as near center as it can be. center is in fractions of the whole straightened frame from the upper left, as crop is. Sets aspect_lock."),
    ], properties: [
        "aspect": ToolField(ToolSchema([
            "type": .string("string"), "pattern": .string("^(original|[1-9][0-9]*:[1-9][0-9]*)$"), "maxLength": .integer(24),
        ]), stage: .two, required: true),
        "center": ToolField(.object(["x", "y"].reduce(into: [:]) { $0[$1] = ToolField(adjustmentNumber(0, 1), stage: .two, required: true) }),
                            stage: .two, required: true),
    ])

    static let geometryAspectLockSchema: ToolSchema = ToolSchema([
        "type": .string("string"), "pattern": .string("^(original|free|[1-9][0-9]*:[1-9][0-9]*)$"), "maxLength": .integer(24),
    ])

    static let geometryGuideLineSchema: ToolSchema = .object([
        "axis": ToolField(adjustmentChoice(["vertical", "horizontal"]), stage: .two, required: true),
        "start": ToolField(geometryPointSchema, stage: .two, required: true),
        "end": ToolField(geometryPointSchema, stage: .two, required: true),
    ])

    static let geometryGuidedLinesArraySchema: ToolSchema = ToolSchema([
        "type": .string("array"), "minItems": .integer(2), "maxItems": .integer(4),
    ], subschemas: ["items": geometryGuideLineSchema])

    static let geometryQuadSchema: ToolSchema = .object([
        "top_left": ToolField(geometryPointSchema, stage: .two, required: true),
        "top_right": ToolField(geometryPointSchema, stage: .two, required: true),
        "bottom_right": ToolField(geometryPointSchema, stage: .two, required: true),
        "bottom_left": ToolField(geometryPointSchema, stage: .two, required: true),
    ])

    static func geometryNullable(_ schema: ToolSchema) -> ToolSchema {
        ToolSchema(alternatives: ["anyOf": [schema, ToolSchema(["type": .string("null")])]])
    }

    private static func geometryPerspectiveSchema(required: Bool) -> ToolSchema {
        let fields = [
            "vertical": adjustmentNumber(-100, 100),
            "horizontal": adjustmentNumber(-100, 100),
            "aspect": adjustmentNumber(-100, 100),
            "scale": adjustmentNumber(50, 200),
            "offset_x": adjustmentNumber(-100, 100),
            "offset_y": adjustmentNumber(-100, 100),
        ].mapValues { ToolField($0, stage: .two, required: required) }
        if required { return .object(fields) }
        return ToolSchema(["type": .string("object"), "additionalProperties": .bool(false), "minProperties": .integer(1)],
                          properties: fields)
    }

    static let geometryInputSchema: ToolSchema = ToolSchema(
        ["type": .string("object"), "additionalProperties": .bool(false), "minProperties": .integer(1)],
        properties: [
            "crop": batchField(geometryCropSchema),
            "crop_to": batchField(geometryCropToSchema),
            "aspect_lock": batchField(ToolSchema(geometryAspectLockSchema.keywords.merging([
                "description": .string("Alone, it reshapes the crop. A crop of another shape sets it to free."),
            ]) { _, new in new })),
            "quarter_turns": batchField(adjustmentNumber(0, 3, integer: true)),
            "flip_horizontal": batchField(ToolSchema(["type": .string("boolean")])),
            "flip_vertical": batchField(ToolSchema(["type": .string("boolean")])),
            "straighten": batchField(adjustmentNumber(-45, 45)),
            "constrain_to_image": batchField(ToolSchema(["type": .string("boolean")])),
            "perspective": batchField(geometryPerspectiveSchema(required: false).listed(
                as: "vertical, horizontal, aspect, offset_x and offset_y from -100 to 100, and scale from 50 to 200.")),
            "guided_lines": batchField(geometryNullable(geometryGuidedLinesArraySchema).listed(as: ToolSchema([
                "type": .array([.string("array"), .string("null")]), "minItems": .integer(2), "maxItems": .integer(4),
                "description": .string("Each has axis, vertical or horizontal, with start and end, each {x, y} in fractions of the upright frame."),
            ], subschemas: ["items": ToolSchema(["type": .string("object")])]))),
            "quad": batchField(geometryNullable(geometryQuadSchema).listed(as: ToolSchema([
                "type": .array([.string("object"), .string("null")]),
                "description": .string("top_left, top_right, bottom_right and bottom_left, each {x, y} in fractions of the upright frame."),
            ]))),
        ],
        subschemas: ["not": ToolSchema(alternatives: ["anyOf": [["guided_lines", "quad"], ["crop", "crop_to"], ["aspect_lock", "crop_to"]]
            .map { ToolSchema(["required": .array($0.map(AgentValue.string))]) }])]
    )

    static let geometryOutputSchema: ToolSchema = .object([
        "crop": geometryCropSchema,
        "aspect_lock": geometryAspectLockSchema,
        "quarter_turns": adjustmentNumber(0, 3, integer: true),
        "flip_horizontal": ToolSchema(["type": .string("boolean")]),
        "flip_vertical": ToolSchema(["type": .string("boolean")]),
        "straighten": adjustmentNumber(-45, 45),
        "constrain_to_image": ToolSchema(["type": .string("boolean")]),
        "perspective": geometryPerspectiveSchema(required: true),
        "warp_mode": adjustmentChoice(["sliders", "guided", "quad"]),
        "guided_lines": geometryNullable(geometryGuidedLinesArraySchema),
        "quad": geometryNullable(geometryQuadSchema),
    ].mapValues { ToolField($0, stage: .two, required: true) })

    static let geometryExampleValue: AgentValue = .object([
        "crop": .object(["x": .integer(0), "y": .integer(0), "width": .integer(1), "height": .integer(1)]),
        "aspect_lock": .string("original"),
        "quarter_turns": .integer(0),
        "flip_horizontal": .bool(false),
        "flip_vertical": .bool(false),
        "straighten": .integer(0),
        "constrain_to_image": .bool(true),
        "perspective": .object([
            "vertical": .integer(0), "horizontal": .integer(0), "aspect": .integer(0),
            "scale": .integer(100), "offset_x": .integer(0), "offset_y": .integer(0),
        ]),
        "warp_mode": .string("sliders"),
        "guided_lines": .null,
        "quad": .null,
    ])

    private static let adjustmentLook: ToolSchema = {
        func inherited(_ value: ToolSchema) -> ToolSchema {
            var short = value.keywords
            if let type = short["type"] { short["type"] = .array([type, .string("null")]) }
            if case .array(let choices)? = short["enum"] { short["enum"] = .array(choices + [.null]) }
            return ToolSchema(alternatives: ["anyOf": [value, ToolSchema(["type": .string("null")])]])
                .listed(as: ToolSchema(short, properties: value.properties))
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
                "paper_grade": adjustmentNumber(-1, 5, integer: true),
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

    static func adjustmentNumber(_ minimum: Int64, _ maximum: Int64, integer: Bool = false) -> ToolSchema {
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

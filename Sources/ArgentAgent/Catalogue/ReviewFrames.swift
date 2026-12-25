extension AgentCatalogue {
    package static let reviewFramesDefaultPageSize = 24
    package static let reviewFramesMaximumPageSize = 48
    /// With a frame's share of the groups.
    package static let reviewFramesBytesPerFrame = 500

    static let reviewFrames = ToolDescriptor(
        "review_frames", stage: .two,
        description: "Group the roll's near-duplicates and measure focus. blur_pixels is the edge blur in raw pixels at region, the sharpest part shown: 0.5 is pin-sharp, 2 soft. Check with view_frame's crop that region is the subject. Null means too little detail or, for sharpest, too close to call. If pending is positive, repeat the call.",
        readOnly: true,
        inputSchema: .object([
            "page_size": ToolField(ToolSchema([
                "type": .string("integer"), "minimum": .integer(1),
                "maximum": .integer(Int64(reviewFramesMaximumPageSize)), "default": .integer(Int64(reviewFramesDefaultPageSize)),
            ]), stage: .two),
            "cursor": ToolField(readCursor, stage: .two),
            "only": frameFilterField,
        ]),
        outputSchema: .object([
            "frames": readRequired(readArray(.object([
                "reference": readRequired(frameReferenceSchema),
                "name": readRequired(resultLabelSchema),
                "flagged": readRequired(readBoolean),
                "group": readRequired(readNullable(reviewGroupID)),
                "bracket": readRequired(readBoolean),
                "focus": readRequired(readNullable(.object([
                    "blur_pixels": readRequired(readNumber(0)),
                    "region": readRequired(viewRect),
                ]))),
                "face_quality": readRequired(readNullable(readNumber(0, 1))),
                "issue": ToolField(readChoice("source_unavailable", "preview_unavailable", "not_ready"), stage: .two),
            ]), maximum: reviewFramesMaximumPageSize)),
            "groups": readRequired(readArray(.object([
                "id": readRequired(reviewGroupID),
                "sharpest": readRequired(readNullable(frameReferenceSchema)),
                "continues": readRequired(readBoolean),
            ]), maximum: reviewFramesMaximumPageSize)),
            "next_cursor": readRequired(readNullable(readCursor)),
            "pending": readRequired(readInteger(0)),
            "next": ToolField(resultLabelSchema, stage: .two),
        ]),
        example: ToolExample(arguments: ["page_size": .integer(2)], result: [
            "frames": .array([
                .object(reviewExampleFrame),
                .object(reviewExampleFrame.merging([
                    "reference": .object(readExampleReference.merging([
                        "frame_id": .string("00000000-0000-4000-8000-000000000003"),
                    ]) { _, new in new }),
                    "name": .string("DSC00002"), "focus": .null, "face_quality": .null,
                ]) { _, new in new }),
            ]),
            "groups": .array([.object([
                "id": .string("g1"), "sharpest": .object(readExampleReference), "continues": .bool(false),
            ])]),
            "next_cursor": .string("00000000-0000-4000-8000-000000000001:2"),
            "pending": .integer(0),
        ])
    )

    private static let reviewGroupID = ToolSchema(["type": .string("string"), "pattern": .string("^g[1-9][0-9]{0,18}$")])

    private static let reviewExampleFrame: AgentObject = [
        "reference": .object(readExampleReference),
        "name": .string("DSC00001"),
        "flagged": .bool(false),
        "group": .string("g1"),
        "bracket": .bool(false),
        "focus": .object([
            "blur_pixels": .number(0.5),
            "region": .object(["x": .number(0.4), "y": .number(0.25), "width": .number(0.0728), "height": .number(0.1082)]),
        ]),
        "face_quality": .number(0.6),
    ]
}

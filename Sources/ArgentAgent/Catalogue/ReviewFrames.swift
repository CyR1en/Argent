extension AgentCatalogue {
    package static let reviewFramesDefaultPageSize = 24
    package static let reviewFramesMaximumPageSize = 48

    static let reviewFrames = ToolDescriptor(
        "review_frames", stage: .two,
        description: "Measure the open roll's focus and group near-duplicates, in capture order. blur_pixels is the edge blur in raw pixels at region, the sharpest part shown: 0.5 is pin-sharp, 2 looks soft. Check with view_frame's crop that region is on the subject. Null focus means too little detail. A group's sharpest is null if too close to call or a bracket. Pages end between groups, by default within \(reviewFramesDefaultPageSize) frames. If pending is positive, repeat the call.",
        readOnly: true,
        inputSchema: .object([
            "page_size": ToolField(readInteger(1, Int64(reviewFramesMaximumPageSize)), stage: .two),
            "cursor": ToolField(readCursor, stage: .two),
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

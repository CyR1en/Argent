extension AgentCatalogue {
    static let getFrame = ToolDescriptor(
        "get_frame", stage: .two,
        description: "Read a frame using a reference from status or list_frames. Readings include the current revision when known. Film controls say whether they follow the roll or belong to the frame. The look names both the chosen stock and any stock used in its place. merged_from names the frames a merged frame was made from, in the order they were taken; it is empty for any other frame.",
        readOnly: true,
        inputSchema: .object(["reference": readRequired(frameReferenceSchema)]),
        outputSchema: .object([
            "reference": readRequired(frameReferenceSchema),
            "name": readRequired(resultLabelSchema),
            "look": readRequired(.object([
                "stock": readRequired(.object([
                    "source": readRequired(lookSource),
                    "id": readRequired(readNullable(stockIDSchema)),
                    "name": readRequired(readNullable(resultLabelSchema)),
                    "rendered_id": readRequired(readNullable(stockIDSchema)),
                    "installed": readRequired(readBoolean),
                ])),
                "rated_at_stops": readRequired(lookControl(readInteger(-2, 1))),
                "lab_balance": readRequired(lookControl(readChoice(AgentLabBalance.allCases.map(\.rawValue)))),
                "grain": readRequired(lookControl(readChoice("off", "natural"))),
                "halation": readRequired(lookControl(readInteger(0, 200))),
                "monochrome_filter": readRequired(lookControl(readNullable(readChoice("none", "yellow", "orange", "red")))),
                "paper_grade": readRequired(lookControl(readNullable(readInteger(-1, 5)))),
            ])),
            "auto": readRequired(.object([
                "state": readRequired(readChoice("pending", "provisional", "settled", "unavailable")),
                "aim": readRequired(readNullable(printAim)),
            ])),
            "starting_point": readRequired(.object([
                "kind": readRequired(readChoice("auto", "original")),
                "pinned": readRequired(readBoolean),
                "aim": readRequired(readNullable(printAim)),
            ])),
            "light": readRequired(.object(light)),
            "presence": readRequired(.object(presence)),
            "balance": readRequired(.object(["warmth": slider, "magenta": slider])),
            "curves": readRequired(.object(Dictionary(uniqueKeysWithValues: ["tone", "red", "green", "blue"].map {
                ($0, readRequired(channelCurve))
            }))),
            "lens": readRequired(.object([
                "distortion_enabled": readRequired(readBoolean),
                "distortion": readRequired(readNumber(0, 200)),
                "defringe-purple": readRequired(readNumber(0, 20)),
                "defringe-purple-hue-low": readRequired(readNumber(0, 90)),
                "defringe-purple-hue-high": readRequired(readNumber(10, 100)),
                "defringe-green": readRequired(readNumber(0, 20)),
                "defringe-green-hue-low": readRequired(readNumber(0, 90)),
                "defringe-green-hue-high": readRequired(readNumber(10, 100)),
                "vignette": readRequired(readNumber(-100, 100)),
                "vignette-midpoint": readRequired(readNumber(0, 100)),
                "has_removals": readRequired(readBoolean),
            ])),
            "geometry": readRequired(geometryOutputSchema),
            "output_dimensions": readRequired(readNullable(.object([
                "width": readRequired(readInteger(1)),
                "height": readRequired(readInteger(1)),
            ]))),
            "masks": readRequired(readArray(.object([
                "id": readRequired(readUUID),
                "name": readRequired(resultLabelSchema),
                "enabled": readRequired(readBoolean),
                "state": readRequired(readChoice("pending", "ready", "empty", "failed", "unavailable")),
            ]), maximum: 16)),
            "can_adjust": readRequired(readBoolean),
            "merged_from": readRequired(readArray(resultLabelSchema, maximum: 9)),
        ]),
        example: ToolExample(arguments: ["reference": .object(readExampleReference)], result: [
            "reference": .object(readExampleReference),
            "name": .string("DSC00001"),
            "look": .object([
                "stock": .object([
                    "source": .string("roll"), "id": .string("example-stock"), "name": .string("Example Stock"),
                    "rendered_id": .string("example-stock"), "installed": .bool(true),
                ]),
                "rated_at_stops": exampleRollControl(.integer(0)),
                "lab_balance": exampleRollControl(.string("auto")),
                "grain": exampleRollControl(.string("natural")),
                "halation": exampleRollControl(.integer(100)),
                "monochrome_filter": exampleRollControl(.null),
                "paper_grade": exampleRollControl(.null),
            ]),
            "auto": .object(["state": .string("pending"), "aim": .null]),
            "starting_point": .object(["kind": .string("auto"), "pinned": .bool(false), "aim": .null]),
            "light": .object(light.mapValues { _ in .number(0) }),
            "presence": .object(presence.mapValues { _ in .number(0) }),
            "balance": .object(["warmth": .number(0), "magenta": .number(0)]),
            "curves": .object(Dictionary(uniqueKeysWithValues: ["tone", "red", "green", "blue"].map {
                ($0, .object([
                    "points": .array([
                        .object(["input": .integer(0), "output": .integer(0)]),
                        .object(["input": .integer(255), "output": .integer(255)]),
                    ]),
                    "regions": .object(curveRegions.mapValues { _ in .number(0) }),
                ]))
            })),
            "lens": .object([
                "distortion_enabled": .bool(true), "distortion": .number(100),
                "defringe-purple": .number(0), "defringe-purple-hue-low": .number(30), "defringe-purple-hue-high": .number(70),
                "defringe-green": .number(0), "defringe-green-hue-low": .number(40), "defringe-green-hue-high": .number(60),
                "vignette": .number(0), "vignette-midpoint": .number(50),
                "has_removals": .bool(false),
            ]),
            "geometry": geometryExampleValue,
            "output_dimensions": .object(["width": .integer(6000), "height": .integer(4000)]),
            "masks": .array([]),
            "can_adjust": .bool(false),
            "merged_from": .array([]),
        ])
    )

    private static let lookSource = readChoice("roll", "frame")

    private static func lookControl(_ schema: ToolSchema) -> ToolSchema {
        .object(["source": readRequired(lookSource), "value": readRequired(schema)])
    }

    private static func exampleRollControl(_ value: AgentValue) -> AgentValue {
        .object(["source": .string("roll"), "value": value])
    }

    private static let printAim = ToolSchema.object([
        "level_stops": readRequired(readNumber()),
        "cast_stops": readRequired(.object([
            "red": readRequired(readNumber()), "green": readRequired(readNumber()), "blue": readRequired(readNumber()),
        ])),
        "burn_stops": readRequired(readNumber()),
        "dodge_stops": readRequired(readNumber()),
    ])

    private static let light: [String: ToolField] = [
        "exposure": readRequired(readNumber(-5, 5)),
        "contrast": slider, "highlights": slider, "shadows": slider, "whites": slider, "blacks": slider,
    ]

    private static let presence: [String: ToolField] = [
        "texture": slider, "clarity": slider, "dehaze": slider, "vibrance": slider, "saturation": slider,
    ]

    private static let slider = readRequired(readNumber(-100, 100))
    private static let curvePoint = ToolSchema.object([
        "input": readRequired(readInteger(0, 255)), "output": readRequired(readInteger(0, 255)),
    ])
    private static let curveRegions = ["shadows": slider, "darks": slider, "lights": slider, "highlights": slider]
    private static let channelCurve = ToolSchema.object([
        "points": readRequired(readArray(curvePoint, minimum: 2, maximum: 32)),
        "regions": readRequired(.object(curveRegions)),
    ])
}

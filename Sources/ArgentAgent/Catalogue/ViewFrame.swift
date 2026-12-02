public enum AgentFramePicture: String, CaseIterable, Sendable {
    case edited
    case startingPoint = "starting_point"
    case neutral
}

public enum AgentFrameViewLimits {
    public static let defaultLongSide = 1024
    public static let maximumLongSide = 1536
    public static let maximumCropSide = 1024
    public static let pictureBytes = ChannelFraming.maxPictureBytes
    public static let textBytes = 256 * 1024
}

extension AgentCatalogue {
    static let viewFrame = ToolDescriptor(
        "view_frame", stage: .one,
        description: "See the open frame as edited film, its starting point, or neutral RAW. Returns linear sRGB luminance, clipping and channel means. Set measurements_only for numbers without a JPEG. Use the frame reference from status.",
        readOnly: true,
        inputSchema: .object([
            "reference": ToolField(frameReferenceSchema, stage: .one),
            "picture": ToolField(viewChoice(AgentFramePicture.allCases.map(\.rawValue), default: "edited"), stage: .one),
            "long_side_px": ToolField(ToolSchema([
                "type": .string("integer"),
                "minimum": .integer(1),
                "maximum": .integer(Int64(AgentFrameViewLimits.maximumLongSide)),
                "default": .integer(Int64(AgentFrameViewLimits.defaultLongSide)),
            ]), stage: .one),
            "measurements_only": ToolField(viewBool, stage: .one),
            "channel_percentiles": ToolField(viewBool, stage: .one),
            "crop": ToolField(ToolSchema([
                "type": .string("object"), "additionalProperties": .bool(false),
                "description": .string("A rectangle in fractions from the upper left of the upright, lens-corrected frame. Supply its reference. The crop contains at most 1024 real pixels on the long side."),
            ], properties: viewRect.properties), stage: .two),
            "try_settings": ToolField(.object([
                "stock": ToolField(.object([
                    "id": viewRequired(stockIDSchema),
                    "revision": viewRequired(viewRevision),
                ]), stage: .two),
                "exposure": ToolField(viewNumber(-5, 5), stage: .two),
            ]), stage: .two),
            "overlay_mask_id": ToolField(viewIdentifier, stage: .three),
        ]),
        outputSchema: .object([
            "reference": viewRequired(frameReferenceSchema),
            "picture": viewRequired(viewChoice(AgentFramePicture.allCases.map(\.rawValue))),
            "starting_point": ToolField(viewChoice(["auto", "original"]), stage: .one),
            "frame_changed": viewRequired(viewBool),
            "pixel_size": viewRequired(viewSize),
            "measurements": viewRequired(.object([
                "luminance": viewRequired(viewPercentiles(1)),
                "shadows_clipped": viewRequired(viewNumber(0, 1)),
                "highlights_clipped": viewRequired(viewNumber(0, 1)),
                "channel_means": viewRequired(viewRGB(viewNumber(0, 255))),
                "channel_percentiles": ToolField(viewRGB(viewPercentiles(255)), stage: .one),
                "sample_count": viewRequired(viewPositiveInteger),
                "ends": viewRequired(viewChoice(["print", "display"])),
                "region": viewRequired(viewRect),
            ])),
            "crop": ToolField(.object([
                "rectangle": viewRequired(viewRect),
                "full_pixel_size": viewRequired(viewSize),
                "grain_on": viewRequired(viewBool),
            ]), stage: .two),
            "overlay_mask_id": ToolField(viewIdentifier, stage: .three),
        ]),
        example: viewExample
    )

    private static let viewExample = ToolExample(
        arguments: ["measurements_only": .bool(true), "long_side_px": .integer(32)],
        result: [
            "reference": .object([
                "opening_id": .string("10000000-0000-4000-8000-000000000001"),
                "frame_id": .string("10000000-0000-4000-8000-000000000002"),
                "revision": .string(String(repeating: "a", count: 64)),
            ]),
            "picture": .string("edited"),
            "frame_changed": .bool(false),
            "pixel_size": .object(["width": .integer(32), "height": .integer(24)]),
            "measurements": .object([
                "luminance": .object(["p05": .number(0.08), "p50": .number(0.22), "p95": .number(0.69)]),
                "shadows_clipped": .number(0),
                "highlights_clipped": .number(0),
                "channel_means": .object(["red": .number(123), "green": .number(113), "blue": .number(107)]),
                "sample_count": .integer(768),
                "ends": .string("print"),
                "region": .object(["x": .number(0), "y": .number(0), "width": .number(1), "height": .number(1)]),
            ]),
        ]
    )

    package static func viewFrameInputError(_ arguments: AgentObject, stage: AgentStage) -> (code: AgentCode, field: String?)? {
        guard let issue = MCPValidation.validate(.object(arguments), against: viewFrame.inputSchema.json(at: stage))
        else { return nil }
        let field = issue.field.split(separator: ".").dropFirst().first.map(String.init)
        return (issue.code, field)
    }

    private static let viewIdentifier = ToolSchema(["type": .string("string"), "format": .string("uuid")])
    private static let viewRevision = ToolSchema(["type": .string("string"), "pattern": .string("^[0-9a-f]{64}$")])
    private static let viewBool = ToolSchema(["type": .string("boolean")])
    private static let viewPositiveInteger = ToolSchema(["type": .string("integer"), "minimum": .integer(1)])
    private static let viewSize = ToolSchema.object([
        "width": viewRequired(viewPositiveInteger), "height": viewRequired(viewPositiveInteger),
    ])
    private static let viewRect = ToolSchema.object([
        "x": viewRequired(viewNumber(0, 1)), "y": viewRequired(viewNumber(0, 1)),
        "width": viewRequired(viewNumber(0, 1)), "height": viewRequired(viewNumber(0, 1)),
    ])

    private static func viewRequired(_ schema: ToolSchema) -> ToolField {
        ToolField(schema, stage: .one, required: true)
    }

    private static func viewNumber(_ min: Int64, _ max: Int64) -> ToolSchema {
        ToolSchema(["type": .string("number"), "minimum": .integer(min), "maximum": .integer(max)])
    }

    private static func viewChoice(_ values: [String], default value: String? = nil) -> ToolSchema {
        var keywords: AgentObject = ["type": .string("string"), "enum": .array(values.map(AgentValue.string))]
        if let value { keywords["default"] = .string(value) }
        return ToolSchema(keywords)
    }

    private static func viewPercentiles(_ max: Int64) -> ToolSchema {
        .object(Dictionary(uniqueKeysWithValues: ["p05", "p50", "p95"].map { ($0, viewRequired(viewNumber(0, max))) }))
    }

    private static func viewRGB(_ schema: ToolSchema) -> ToolSchema {
        .object(Dictionary(uniqueKeysWithValues: ["red", "green", "blue"].map { ($0, viewRequired(schema)) }))
    }
}

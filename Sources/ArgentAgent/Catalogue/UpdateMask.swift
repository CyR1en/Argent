extension AgentCatalogue {
    static let updateMask = ToolDescriptor(
        "update_mask", stage: .three,
        description: "Change a mask using its id and the current frame reference from get_frame. Supply the fields to change, using Amount in percent, Exposure in EV and the other sliders in inspector units. Set enabled to false to turn it off. Invert sets the direction of a single component. Other changes preserve every component.",
        readOnly: false,
        inputSchema: ToolSchema([
            "type": .string("object"), "additionalProperties": .bool(false), "minProperties": .integer(3),
        ], properties: maskPatchFields.merging(["reference": maskField(maskReference), "mask_id": maskField(maskID)]) { _, new in new }),
        outputSchema: ToolSchema(alternatives: ["oneOf": [
            maskEditResult(includesMask: true, changed: true), maskEditResult(includesMask: true, changed: false),
        ]]),
        example: ToolExample(arguments: [
            "reference": maskExampleReference, "mask_id": maskExampleID, "name": .string("Foreground"),
        ], result: maskExampleResult(includesMask: true, name: "Foreground"))
    )
}

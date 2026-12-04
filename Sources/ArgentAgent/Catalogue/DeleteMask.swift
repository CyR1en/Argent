extension AgentCatalogue {
    static let deleteMask = ToolDescriptor(
        "delete_mask", stage: .three,
        description: "Delete one mask using its id and the current frame reference from get_frame. The deletion is one Undo step in Argent.",
        readOnly: false,
        inputSchema: .object(["reference": maskField(maskReference), "mask_id": maskField(maskID)]),
        outputSchema: maskEditResult(includesMask: false, changed: true),
        example: ToolExample(arguments: ["reference": maskExampleReference, "mask_id": maskExampleID],
                             result: maskExampleResult(includesMask: false))
    )
}

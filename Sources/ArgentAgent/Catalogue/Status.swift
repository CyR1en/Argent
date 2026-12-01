extension AgentCatalogue {
    static let status = ToolDescriptor("status", stage: .one,
                                       description: "Read the open roll, open frame and connection state.", readOnly: true)
}

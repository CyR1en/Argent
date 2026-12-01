extension AgentCatalogue {
    static let listStocks = ToolDescriptor("list_stocks", stage: .two,
                                       description: "List installed stocks.", readOnly: true)
}

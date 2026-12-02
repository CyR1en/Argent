import ArgentAgent
import ArgentCore

extension AgentToolHandler {
    static let listStocks = AgentToolHandler("list_stocks", requiresRestoredRoll: false) { call, context in
        guard call.arguments.isEmpty else { throw AgentCode.invalidArguments }
        try context.checkAccess(.details)
        let model = context.model
        let stocks = try model.installedStocks.enumerated().map { index, stock -> AgentValue in
            try Task.checkCancellation()
            guard let revision = AgentReferences.stockRevision(stock, renderDigest: model.stockDigests[safe: index]) else {
                throw AgentCode.internalError
            }
            let origin: String = switch stock.origin {
            case .bundled: "bundled"
            case .userBuilt: "user_built"
            case .userImported: "user_imported"
            }
            return .object([
                "id": .string(stock.id),
                "revision": .string(revision),
                "name": AgentResultBuilder.label(stock.displayName),
                "origin": .string(origin),
                "monochrome": .bool(stock.monochrome != nil),
                "box_speed": .number(Double(stock.boxSpeed)),
                "has_halation": .bool(stock.halation != nil),
            ])
        }
        return AgentToolResult(fields: ["stocks": .array(stocks)])
    }
}

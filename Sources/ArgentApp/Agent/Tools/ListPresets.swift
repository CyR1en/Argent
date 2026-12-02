import ArgentAgent
import ArgentRoll

extension AgentToolHandler {
    static let listPresets = AgentToolHandler("list_presets", requiresRestoredRoll: false) { call, context in
        guard call.arguments.isEmpty else { throw AgentCode.invalidArguments }
        try context.checkAccess(.details)
        let store = context.model.presetStore
        let saved = await Task.detached(priority: .userInitiated) { try? store.loadAll().presets }.value
        try Task.checkCancellation()
        try context.checkAccess(.details)
        guard let saved else { throw AgentCode.internalError }

        let parts: [(PresetParts, String)] = [
            (.light, "light"), (.presence, "presence"), (.curves, "curves"), (.filmControls, "film_controls"),
            (.stock, "stock"),
        ]
        let installedIDs = Set(context.model.installedStocks.map(\.id))
        let presets = try saved.map { preset -> AgentValue in
            try Task.checkCancellation()
            guard let revision = AgentReferences.presetRevision(preset) else { throw AgentCode.internalError }
            let baseStock = preset.includedParts.contains(.stock) ? preset.baseStockID : nil
            let installed = baseStock.map(installedIDs.contains) ?? false
            let id = baseStock.flatMap { agentReadStockID($0, installed: installed) }
            let state: String
            if installed && id != nil { state = "installed" }
            else if baseStock != nil { state = "missing" }
            else { state = "not_needed" }
            return .object([
                "id": .string(preset.id.uuidString),
                "revision": .string(revision),
                "name": AgentResultBuilder.label(preset.name),
                "parts": .array(parts.compactMap { preset.includedParts.contains($0.0) ? .string($0.1) : nil }),
                "base_stock": .object(["id": id.map(AgentValue.string) ?? .null, "state": .string(state)]),
            ])
        }
        return AgentToolResult(fields: ["presets": .array(presets)])
    }
}

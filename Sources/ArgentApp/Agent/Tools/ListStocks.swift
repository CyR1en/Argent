import ArgentAgent
import ArgentCore
import ArgentRoll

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
            var fields: AgentObject = [
                "id": .string(stock.id),
                "revision": .string(revision),
                "name": AgentResultBuilder.label(stock.displayName),
                "origin": .string(origin),
                "monochrome": .bool(stock.monochrome != nil),
                "box_speed": .number(Double(stock.boxSpeed)),
                "has_halation": .bool(stock.halation != nil),
            ]
            fields.merge(filmLook(of: stock)) { $1 }
            return .object(fields)
        }
        return AgentToolResult(fields: ["stocks": .array(stocks)])
    }

    /// A stock's film look, the choices `set_roll_look` takes for it: only for a stock that offers one
    /// (`RollControls.offersFilmLook`), so a stock without one lists exactly what it did before.
    static func filmLook(of stock: Stock) -> AgentObject {
        guard RollControls.offersFilmLook(stock) else { return [:] }
        let illuminants = stock.captureResponse.map { capture in
            // The native light first, then the others by name.
            capture.illuminants.sorted {
                let first = $0.key == capture.nativeIlluminant, second = $1.key == capture.nativeIlluminant
                if first != second { return first }
                return ($0.value.displayName, $0.key) < ($1.value.displayName, $1.key)
            }
                .map { id, light -> AgentValue in
                    .object(["id": .string(id), "name": AgentResultBuilder.label(light.displayName),
                             "native": .bool(id == capture.nativeIlluminant)])
                }
        } ?? []
        return [
            "process_variants": .array(stock.processVariants.map { variant in
                .object(["id": .string(variant.id), "name": AgentResultBuilder.label(variant.displayName),
                         "provenance": AgentResultBuilder.label(variant.provenance)])
            }),
            "print_variants": .array(stock.printVariants.map { variant in
                .object(["id": .string(variant.id), "name": AgentResultBuilder.label(variant.displayName),
                         "medium": .string(variant.medium.rawValue)])
            }),
            "capture_illuminants": .array(illuminants),
            "has_optics": .bool(RollControls.offersOptics(stock)),
            "supported_film_formats": .array(RollControls.filmFormats(for: stock).map { .string($0.rawValue) }),
        ]
    }
}

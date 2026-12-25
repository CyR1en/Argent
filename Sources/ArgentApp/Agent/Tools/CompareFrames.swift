import ArgentAgent
import ArgentRoll
import Foundation

extension AgentToolHandler {
    static let compareFrames = AgentFrameComparison.handler(limits: .live, cache: AgentRollView.cache)
}

@MainActor
enum AgentFrameComparison {
    static func handler(limits: AgentFrameView.Limits = .init(),
                        cache: AgentRollView.TileCache? = nil,
                        render: @escaping AgentFrameLook.Render = AgentFrameLook.render) -> AgentToolHandler {
        AgentToolHandler("compare_frames") { call, context in
            if let error = AgentCatalogue.rollViewInputError(call.arguments, tool: call.tool) { return error }
            let roll = try AgentRollView.openedRoll(in: context)
            guard let value = call.arguments["reference"], case .string(let name)? = call.arguments["mode"],
                  let mode = AgentComparisonMode(rawValue: name) else { throw AgentCode.invalidArguments }
            let reference = try AgentFrameReference(value)
            let frame: Frame
            do throws(AgentCode) {
                frame = try context.state.references.resolve(reference, in: context.model)
            } catch {
                return AgentRollView.refusal(error, reference: reference)
            }

            let targets: [AgentRollView.Target]
            switch mode {
            case .stocks:
                guard case .array(let stocks)? = call.arguments["stocks"] else {
                    return AgentRollView.refusal(.invalidArguments, field: "stocks")
                }
                let exposure: Float?
                if case .object(let settings)? = call.arguments["try_settings"] {
                    switch settings["exposure"] {
                    case .number(let value): exposure = Float(value)
                    case .integer(let value): exposure = Float(value)
                    default: return AgentRollView.refusal(.invalidArguments, field: "try_settings")
                    }
                } else {
                    exposure = nil
                }
                do throws(AgentCode) {
                    targets = try stockTargets(stocks, for: frame, exposure: exposure, model: context.model)
                } catch {
                    return AgentRollView.refusal(error, field: "stocks", reference: reference)
                }
            case .startingPoint, .neighbours:
                if call.arguments["stocks"] != nil { return AgentRollView.refusal(.invalidArguments, field: "stocks") }
                if call.arguments["try_settings"] != nil { return AgentRollView.refusal(.invalidArguments, field: "try_settings") }
                if mode == .startingPoint {
                    targets = [.init(frame: frame, look: .startingPoint, title: ""),
                               .init(frame: frame, look: .edited, title: "Edited")]
                } else {
                    guard let index = roll.frames.firstIndex(where: { $0.url == frame.url }) else { throw AgentCode.rollChanged }
                    let neighbours = roll.frames[max(0, index - 1)...min(roll.frames.count - 1, index + 1)]
                    guard neighbours.count >= 2 else { return AgentRollView.refusal(.notReady, reference: reference) }
                    targets = neighbours.indices.map { slot in
                        .init(frame: roll.frames[slot], look: .contact,
                              title: slot < index ? "Previous" : slot == index ? "Reference" : "Next")
                    }
                }
            }
            return try await AgentRollView.reply(targets, kind: .comparison, fields: ["mode": .string(mode.rawValue)],
                                                 context: context, limits: limits, cache: cache, render: render)
        }.inLine(\.sheets)
    }

    private static func stockTargets(_ stocks: [AgentValue], for frame: Frame, exposure: Float?,
                                     model: RollModel) throws(AgentCode) -> [AgentRollView.Target] {
        let installed = model.installedStocks
        var seen: Set<String> = []
        var targets: [AgentRollView.Target] = []
        for (index, value) in stocks.enumerated() {
            guard case .object(let fields) = value, case .string(let id)? = fields["id"],
                  case .string(let revision)? = fields["revision"], seen.insert(id).inserted else { throw .invalidArguments }
            guard let indexInLibrary = installed.firstIndex(where: { $0.id == id }),
                  let choice = AgentRollView.StockChoice(index: indexInLibrary, in: model) else { throw .stockMissing }
            guard choice.revision == revision else { throw .stockChanged }
            targets.append(.init(frame: frame, look: .trial(choice, exposure: exposure), title: "Stock \(index + 1)"))
        }
        return targets
    }
}

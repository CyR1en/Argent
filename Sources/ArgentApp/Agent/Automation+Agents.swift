#if DEBUG
import ArgentAgent

@MainActor
enum AgentAutomation {
    typealias Reply = @MainActor (String, String) -> Void

    enum Measure { case measure }
    enum Render { case render }
    enum Develop { case ask, answer, job }

    static func run(_ command: String, model: RollModel, service: AgentService, reply: @escaping Reply) {
        let parts = command.split(separator: " ", maxSplits: 1)
        let argument = parts.count > 1 ? String(parts[1]) : ""
        switch parts.first {
        case "measure": handle(Measure.measure, argument, model: model, service: service, reply: reply)
        case "render": handle(Render.render, argument, model: model, service: service, reply: reply)
        case "ask-develop": handle(Develop.ask, argument, model: model, service: service, reply: reply)
        case "answer": handle(Develop.answer, argument, model: model, service: service, reply: reply)
        case "job": handle(Develop.job, argument, model: model, service: service, reply: reply)
        default: reply("agent", AgentCode.notBuilt.rawValue)
        }
    }

    // Each command's file supplies a concrete overload for its command type.
    private static func handle<Command>(_ command: Command, _ argument: String, model: RollModel,
                                        service: AgentService, reply: @escaping Reply) {
        reply("agent", AgentCode.notBuilt.rawValue)
    }
}
#endif

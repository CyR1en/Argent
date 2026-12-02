#if DEBUG
import ArgentAgent
import Foundation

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
        case "allow": answer(allow: true, argument, service: service, reply: reply)
        case "decline": answer(allow: false, argument, service: service, reply: reply)
        case "disconnect":
            let id = argument.isEmpty ? service.state.connections.values
                .filter { if case .allowed = $0.grant { true } else { false } }
                .min(by: { $0.number < $1.number })?.id : UUID(uuidString: argument)
            guard let id, service.state.connections[id] != nil else { reply("agent", "no connection"); return }
            service.disconnect(id)
            reply("agent", "disconnected")
        case "state": reply("agent", snapshot(service))
        case "hold": reply("agent", service.armDebugHold(argument) ? "armed" : "could not arm")
        case "release":
            service.releaseDebugHold()
            reply("agent", "released")
        case "reference":
            do {
                let value = try JSONDecoder().decode(AgentValue.self, from: Data(argument.utf8))
                let reference = try AgentFrameReference(value)
                _ = try service.state.references.resolve(reference, in: model)
                reply("agent", "known")
            } catch let code as AgentCode {
                reply("agent", code.rawValue)
            } catch {
                reply("agent", AgentCode.invalidArguments.rawValue)
            }
        case "switch":
            guard argument == "on" || argument == "off" else { reply("agent", "switch on|off"); return }
            do {
                try service.setEnabled(argument == "on")
                reply("agent", argument)
            } catch {
                reply("agent", "switch_failed")
            }
        default: reply("agent", AgentCode.notBuilt.rawValue)
        }
    }

    private static func answer(allow: Bool, _ argument: String, service: AgentService, reply: Reply) {
        let fields = argument.split(separator: " ").map(String.init)
        let unknown = fields.filter { $0 != "edits" && $0 != "previews" }
        guard unknown.count <= 1,
              unknown.isEmpty || UUID(uuidString: unknown[0]) != nil,
              allow || fields == unknown
        else { reply("agent", "allow [connection] [edits] [previews] or decline [connection]"); return }
        let requested = unknown.first.flatMap(UUID.init(uuidString:))
        service.refreshOpening()
        let question = service.state.questions.first {
            if case .consent(let id, _) = $0 { return requested == nil || requested == id }
            return false
        }
        guard case .consent(let id, let opening)? = question else { reply("agent", "no question"); return }
        let accepted = allow
            ? service.allow(id, opening: opening, changeEdits: fields.contains("edits"), seePreviews: fields.contains("previews"))
            : service.decline(id, opening: opening)
        reply("agent", accepted ? (allow ? "allowed" : "declined") : "no question")
    }

    private static func snapshot(_ service: AgentService) -> String {
        service.refreshOpening()
        let state = service.state
        let clients: [AgentValue] = state.connections.values.sorted { $0.number < $1.number }.map { client in
            let phase: String
            switch client.grant {
            case .unasked: phase = "unasked"
            case .waiting: phase = "waiting"
            case .allowed: phase = "allowed"
            case .declined: phase = "declined"
            case .ended(let code): phase = code.rawValue
            }
            return .object(["id": .string(client.id.uuidString), "name": .string(client.hostName),
                            "number": .integer(Int64(client.number)), "grant": .string(phase)])
        }
        let value: AgentObject = [
            "enabled": .bool(state.isEnabled),
            "build": .string(state.build),
            "opening_id": state.openingID.map { .string($0.uuidString) } ?? .null,
            "busy": service.model?.agentBusyReason.map { .string($0.rawValue) } ?? .null,
            "held_call": service.debugHeldTool.map { .string($0) } ?? .null,
            "question_count": .integer(Int64(state.questions.count)),
            "connections": .array(clients),
        ]
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return (try? encoder.encode(value)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
    }

    // Each command's file supplies a concrete overload for its command type.
    private static func handle<Command>(_ command: Command, _ argument: String, model: RollModel,
                                        service: AgentService, reply: @escaping Reply) {
        reply("agent", AgentCode.notBuilt.rawValue)
    }
}
#endif

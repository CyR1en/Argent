import ArgentAgent
import Foundation

struct AgentGrant: Equatable, Sendable {
    let openingID: UUID
    let changeEdits: Bool
    let seePreviews: Bool

    func check(_ access: AgentAccess) throws(AgentCode) {
        switch access {
        case .details: break
        case .previews:
            guard seePreviews else { throw .previewsNotAllowed }
        case .edits:
            guard changeEdits else { throw .notAllowed }
        }
    }
}

enum AgentGrantState: Equatable, Sendable {
    case unasked
    case waiting(opening: UUID)
    case allowed(AgentGrant)
    case declined
    case ended(AgentCode)

    var openingID: UUID? {
        switch self {
        case .waiting(let opening): opening
        case .allowed(let grant): grant.openingID
        case .unasked, .declined, .ended: nil
        }
    }

    mutating func admit(opening: UUID?) -> Result<AgentGrant, AgentCode> {
        switch self {
        case .unasked:
            guard let opening else { return .failure(.noRoll) }
            self = .waiting(opening: opening)
            return .failure(.waitingForPerson)
        case .waiting(let asked):
            guard opening == asked else {
                self = .ended(.rollChanged)
                return .failure(.rollChanged)
            }
            return .failure(.waitingForPerson)
        case .allowed(let grant):
            guard opening == grant.openingID else {
                self = .ended(.rollChanged)
                return .failure(.rollChanged)
            }
            return .success(grant)
        case .declined:
            return .failure(.notAllowed)
        case .ended(let reason):
            return .failure(reason)
        }
    }

    @discardableResult
    mutating func allow(opening: UUID, changeEdits: Bool, seePreviews: Bool) -> Bool {
        guard case .waiting(opening: opening) = self else { return false }
        self = .allowed(AgentGrant(openingID: opening, changeEdits: changeEdits, seePreviews: seePreviews))
        return true
    }

    @discardableResult
    mutating func decline(opening: UUID) -> Bool {
        guard case .waiting(opening: opening) = self else { return false }
        self = .declined
        return true
    }

    mutating func end(_ reason: AgentCode) {
        if case .ended = self { return }
        self = .ended(reason)
    }
}

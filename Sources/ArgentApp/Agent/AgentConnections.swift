import ArgentAgent
import Foundation

extension AgentState {
    @discardableResult
    func connect(hostName: String?) -> UUID {
        let id = UUID()
        let supplied = AgentResultBuilder.singleLine(hostName ?? "", maximum: 64)
            .trimmingCharacters(in: .whitespaces)
        connections[id] = AgentConnection(id: id, hostName: supplied.isEmpty ? "Unnamed host" : supplied,
                                          number: nextConnectionNumber)
        nextConnectionNumber += 1
        return id
    }

    func admit(_ connection: UUID, opening: UUID?) throws(AgentCode) -> AgentGrant {
        guard var client = connections[connection] else { throw .notAllowed }
        let previous = client.grant
        let result = client.grant.admit(opening: opening)
        if previous != client.grant {
            connections[connection] = client
            if case .waiting(let opening) = client.grant {
                questions.append(.consent(connection: connection, opening: opening))
            }
        }
        return try result.get()
    }

    @discardableResult
    func allow(_ connection: UUID, opening: UUID, changeEdits: Bool, seePreviews: Bool) -> Bool {
        guard openingID == opening, var client = connections[connection],
              client.grant.allow(opening: opening, changeEdits: changeEdits, seePreviews: seePreviews)
        else { return false }
        connections[connection] = client
        questions.removeAll { $0.id == connection }
        return true
    }

    @discardableResult
    func decline(_ connection: UUID, opening: UUID) -> Bool {
        guard openingID == opening, var client = connections[connection], client.grant.decline(opening: opening)
        else { return false }
        connections[connection] = client
        questions.removeAll { $0.id == connection }
        return true
    }

    func end(_ connection: UUID, because reason: AgentCode) {
        guard var client = connections[connection] else { return }
        client.grant.end(reason)
        connections[connection] = client
        var expired: Set<UUID> = []
        for (id, job) in jobs where job.connectionID == connection && job.phase == .asked {
            jobs[id]?.phase = .expired
            expired.insert(id)
        }
        questions.removeAll { $0.id == connection || expired.contains($0.id) }
    }

    func checkGrant(_ connection: UUID, opening: UUID, access: AgentAccess) throws(AgentCode) {
        guard openingID == opening else { throw .rollChanged }
        guard case .allowed(let grant)? = connections[connection]?.grant, grant.openingID == opening else {
            throw .notAllowed
        }
        try grant.check(access)
    }
}

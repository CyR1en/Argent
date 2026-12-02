import ArgentAgent
@testable import ArgentApp
import Foundation
import Testing

struct AgentGrantTests {
    @Test func asksOnceForTheCurrentOpening() throws {
        let opening = UUID()
        var grant = AgentGrantState.unasked
        #expect(grant.admit(opening: nil) == .failure(.noRoll))
        #expect(grant == .unasked)
        #expect(grant.admit(opening: opening) == .failure(.waitingForPerson))
        #expect(grant.admit(opening: opening) == .failure(.waitingForPerson))
        #expect(grant == .waiting(opening: opening))
        #expect(!grant.allow(opening: UUID(), changeEdits: true, seePreviews: true))
        #expect(!grant.decline(opening: UUID()))
        #expect(grant.allow(opening: opening, changeEdits: true, seePreviews: true))
        let allowed = try grant.admit(opening: opening).get()
        try allowed.check(.details)
        try allowed.check(.edits)
        try allowed.check(.previews)
    }

    @Test(arguments: [false, true], [false, true])
    func twoTicksGrantIndependentAccess(edits: Bool, previews: Bool) throws {
        let opening = UUID()
        var grant = AgentGrantState.waiting(opening: opening)
        #expect(grant.allow(opening: opening, changeEdits: edits, seePreviews: previews))
        let allowed = try grant.admit(opening: opening).get()
        try allowed.check(.details)
        if edits {
            try allowed.check(.edits)
        } else {
            #expect(throws: AgentCode.notAllowed) { try allowed.check(.edits) }
        }
        if previews {
            try allowed.check(.previews)
        } else {
            #expect(throws: AgentCode.previewsNotAllowed) { try allowed.check(.previews) }
        }
    }

    @Test func declineLastsForTheConnection() {
        let opening = UUID()
        var grant = AgentGrantState.waiting(opening: opening)
        #expect(grant.decline(opening: opening))
        #expect(grant.admit(opening: opening) == .failure(.notAllowed))
        #expect(grant.admit(opening: UUID()) == .failure(.notAllowed))
        #expect(!grant.allow(opening: opening, changeEdits: true, seePreviews: true))
    }

    @Test(arguments: [AgentCode.notAllowed, .agentsOff, .appUnreachable])
    func explicitEndCannotBeReopened(reason: AgentCode) {
        let opening = UUID()
        var state = AgentGrantState.allowed(AgentGrant(openingID: opening, changeEdits: true, seePreviews: true))
        state.end(reason)
        state.end(.rollChanged)
        #expect(state.admit(opening: opening) == .failure(reason))
        #expect(!state.allow(opening: opening, changeEdits: true, seePreviews: true))
    }

    @Test(arguments: [false, true], [false, true])
    func closingOrReplacingTheRollEndsTheRequest(allowed: Bool, reopen: Bool) {
        let opening = UUID()
        var state = AgentGrantState.waiting(opening: opening)
        if allowed { state.allow(opening: opening, changeEdits: false, seePreviews: false) }
        #expect(state.admit(opening: reopen ? UUID() : nil) == .failure(.rollChanged))
        #expect(state.admit(opening: opening) == .failure(.rollChanged))
        #expect(!state.allow(opening: opening, changeEdits: true, seePreviews: true))
    }
}

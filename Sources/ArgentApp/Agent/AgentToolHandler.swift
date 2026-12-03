import ArgentAgent
import ArgentRoll
import Foundation
import SwiftUI

enum AgentQuestion: Identifiable {
    case consent(connection: UUID, opening: UUID)
    case develop(job: UUID, content: @MainActor () -> AnyView)

    var id: UUID {
        switch self {
        case .consent(let connection, _): connection
        case .develop(let job, _): job
        }
    }
}

struct AgentDevelopJob: Identifiable {
    enum Phase: String {
        case asked, declined, expired, preparing, running, done, stopped, failed
    }

    struct Outcome {
        enum State: String {
            case written, alreadyDeveloped = "already_developed", failed, stopped
        }

        let frame: URL
        let state: State
        let fileName: String?
        let reason: String?
    }

    let id: UUID
    let connectionID: UUID
    let openingID: UUID
    let total: Int
    var phase: Phase = .asked
    var completed = 0
    var outcomes: [Outcome] = []
}

struct AgentChange: Identifiable {
    struct Revisions {
        /// Digests of the verified RAW, committed edit, effective film look and opening-local change count.
        let before: String
        let after: String
    }

    struct RollLookChange {
        let folder: URL
        let before: RollLook
        let revisions: Revisions
    }

    let id: UUID
    let connectionID: UUID
    let openingID: UUID
    let title: String
    let frames: [URL]
    var revisions: [URL: Revisions] = [:]
    var rollLook: RollLookChange? = nil
}

typealias AgentReplyRelease = @MainActor @Sendable () -> AgentCode?

enum AgentAccess {
    case details, previews, edits
}

@MainActor
struct AgentToolContext {
    let model: RollModel
    let state: AgentState
    let connectionID: UUID
    let openingID: UUID
    let stage: AgentStage
    let deadline: ContinuousClock.Instant
    let checkAccess: (AgentAccess) throws(AgentCode) -> Void
    let reportProgress: (Double, Double?) -> Void
    var setReplyRelease: (@escaping AgentReplyRelease) -> Void = { _ in }

    var openFrame: (frame: Frame, reference: AgentFrameReference)? {
        guard model.workspacePage == .roll, let frame = model.shownFrame,
              let reference = state.references.reference(for: frame, in: model) else { return nil }
        return (frame, reference)
    }
}

@MainActor
struct AgentToolHandler {
    let name: String
    let isImplemented: Bool
    let requiresRestoredRoll: Bool
    let run: @MainActor (AgentCall, AgentToolContext) async throws -> AgentToolResult

    init(_ name: String, requiresRestoredRoll: Bool = true,
         run: (@MainActor (AgentCall, AgentToolContext) async throws -> AgentToolResult)? = nil) {
        self.name = name
        self.isImplemented = run != nil
        self.requiresRestoredRoll = requiresRestoredRoll
        self.run = run ?? { _, _ in AgentToolResult(code: .notBuilt) }
    }

    static let all: [Self] = [
        status, viewFrame, adjustFrames, listFrames, getFrame, viewRoll, compareFrames, listStocks, listPresets,
        setRollLook, pasteAdjustments, resetFrames, setFlags, undo, addMask, updateMask, deleteMask, develop, developStatus,
    ]
}

@MainActor
struct AgentEditTransaction {
    let context: AgentToolContext

    func run<Prepared>(validate: () throws -> Void, prepare: () async throws -> Prepared,
                       commit: (Prepared) throws -> AgentToolResult) async throws -> AgentToolResult {
        try check()
        try validate()
        let prepared = try await prepare()
        try check()
        try validate()
        return try commit(prepared)
    }

    private func check() throws {
        try Task.checkCancellation()
        guard ContinuousClock.now < context.deadline else { throw AgentCode.timedOut }
        try context.checkAccess(.edits)
        try requireRestoredRoll()
    }
}

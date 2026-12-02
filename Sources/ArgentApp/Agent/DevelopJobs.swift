import ArgentAgent
import ArgentRoll
import Foundation
import SwiftUI

extension AgentDevelopJob {
    mutating func finish(_ outcomes: [Outcome], phase: Phase? = nil) {
        self.outcomes = outcomes
        completed = outcomes.count { $0.state != .stopped }
        if let phase {
            self.phase = phase
        } else if outcomes.contains(where: { $0.state == .stopped }) {
            self.phase = .stopped
        } else if outcomes.contains(where: { $0.state == .failed }) {
            self.phase = .failed
        } else {
            self.phase = .done
        }
    }
}

extension AgentDevelopJob.Outcome {
    enum Reason: String {
        case couldNotStart = "could_not_start"
        case developFailed = "develop_failed"
        case receiptSaveFailed = "receipt_save_failed"
    }

    init(frame: URL, outcome: RollDeveloper.Outcome, fileWithFailedReceipt: URL? = nil) {
        switch outcome {
        case .developed(let file):
            self.init(frame: frame, state: .written, fileName: Self.label(file), reason: nil)
        case .alreadyDeveloped(let file):
            self.init(frame: frame, state: .alreadyDeveloped, fileName: Self.label(file), reason: nil)
        case .failed:
            if let fileWithFailedReceipt {
                self.init(frame: frame, state: .written, fileName: Self.label(fileWithFailedReceipt),
                          reason: Reason.receiptSaveFailed.rawValue)
            } else {
                self.init(frame: frame, state: .failed, fileName: nil, reason: Reason.developFailed.rawValue)
            }
        case .stopped:
            self.init(frame: frame, state: .stopped, fileName: nil, reason: nil)
        }
    }

    private static func label(_ file: URL) -> String { String(file.lastPathComponent.prefix(128)) }
}

extension AgentState {
    func developJob(_ id: UUID, connectionID: UUID, openingID: UUID) throws(AgentCode) -> AgentDevelopJob {
        guard let job = jobs[id], job.connectionID == connectionID, job.openingID == openingID else {
            throw .jobUnknown
        }
        return job
    }
}

extension RollModel {
    @discardableResult
    func askForDevelop(_ frames: [Frame], in state: AgentState, connectionID: UUID, openingID: UUID,
                       requester: String, expiresAt: ContinuousClock.Instant = .now.advanced(by: .seconds(60)),
                       checkAccess: @escaping @MainActor () throws(AgentCode) -> Void) throws(AgentCode) -> AgentDevelopJob {
        agentDevelopQuestion?.expireIfNeeded()
        try checkAccess()
        guard roll != nil else { throw .noRoll }
        guard isDevelopEntryAvailable() else { throw .busy }
        guard canPrepareDevelop else { throw .appBusy }
        guard .now < expiresAt else { throw .timedOut }
        guard !frames.isEmpty else { throw .invalidArguments }
        let ordered = framesToDevelop(frames.map(\.url))
        let byURL = Dictionary(uniqueKeysWithValues: ordered.map { ($0.url, $0) })
        guard frames.allSatisfy({ byURL[$0.url] == $0 }) else { throw .unknownReference }
        let snapshot = try AgentDevelopSnapshot(model: self, frames: ordered)
        let job = AgentDevelopJob(id: UUID(), connectionID: connectionID, openingID: openingID, total: ordered.count)
        let question = AgentDevelopQuestion(jobID: job.id, model: self, state: state, snapshot: snapshot,
                                            requester: requester, expiresAt: expiresAt, checkAccess: checkAccess)
        state.jobs[job.id] = job
        agentDevelopQuestion = question
        state.questions.append(.develop(job: job.id, content: { [weak question] in
            question.map { AnyView(AgentDevelopQuestionView(question: $0)) } ?? AnyView(EmptyView())
        }))
        question.watch()
        return job
    }

    func busyDevelopJobID(connectionID: UUID, openingID: UUID) -> UUID? {
        guard let job = agentDevelopQuestion?.job,
              job.connectionID == connectionID, job.openingID == openingID else { return nil }
        return job.id
    }
}

import AppKit
import ArgentAgent
import ArgentRoll

extension AgentEditTransaction {
    func openFrame(_ reference: AgentFrameReference, afterAdmission: Bool = true) throws -> Frame {
        let model = context.model
        let references = context.state.references
        guard reference.openingID == context.openingID,
              references.synchronize(with: model) == context.openingID else { throw AgentCode.rollChanged }
        let frame = try references.resolve(reference, in: model, forWrite: true)
        guard model.workspacePage == .roll, let shown = model.shownFrame else {
            throw afterAdmission ? AgentCode.frameNotOpen : AgentCode.noFrameOpen
        }
        guard shown.url == frame.url else { throw AgentCode.frameNotOpen }
        guard !model.agentFrameHasGesture(frame) else { throw AgentCode.frameBusy }
        return frame
    }

    func waitForOpenFrame(_ reference: AgentFrameReference) async throws -> Frame {
        let clock = ContinuousClock()
        while clock.now < context.deadline {
            try Task.checkCancellation()
            try context.checkAccess(.edits)
            let frame = try openFrame(reference)
            if !context.model.isRestoringManual {
                let model = context.model
                if idleUndoManager != nil, model.canAdjust(frame) { return frame }
                if model.manualPreparationErrors[frame.url] != nil { throw AgentCode.sourceUnavailable }
                if model.adjustmentIssue(for: frame) != nil { throw AgentCode.notReady }
            }
            try await clock.sleep(until: min(context.deadline, clock.now + .milliseconds(25)))
        }
        throw AgentCode.timedOut
    }

    var idleUndoManager: UndoManager? {
        guard let manager = context.model.manualUndoManager,
              manager.isUndoRegistrationEnabled, manager.groupingLevel == 0,
              !manager.isUndoing, !manager.isRedoing else { return nil }
        return manager
    }

    func withUndoGroup<Output>(_ write: () -> Output) throws -> Output {
        try Task.checkCancellation()
        guard ContinuousClock.now < context.deadline else { throw AgentCode.timedOut }
        guard let manager = idleUndoManager else { throw AgentCode.appBusy }
        let groupsByEvent = manager.groupsByEvent
        manager.groupsByEvent = false
        manager.beginUndoGrouping()
        defer {
            manager.endUndoGrouping()
            manager.groupsByEvent = groupsByEvent
        }
        return write()
    }
}

import AppKit
import ArgentAgent
import ArgentCore
import ArgentRoll
import Foundation

/// All state here belongs to one roll opening. Roll reset clears the frame changes and typed parts.
@MainActor
final class AgentEditState {
    fileprivate struct FrameContents: Equatable {
        let edit: ManualUndoState
        let own: FrameControls
        let stockID: String?
        let renderedStockID: String?
        let stockDigest: String?
        let controls: RollControls
        let grain: OutputSettings.Grain
        let halation: Int
        let flagged: Bool
    }

    private struct FrameRevision {
        let count: UInt64
        let contents: FrameContents
    }

    private var frames: [URL: FrameRevision] = [:]
    private var parts: [ObjectIdentifier: AnyObject] = [:]

    func part<Part: AnyObject>(_ type: Part.Type, make: () -> Part) -> Part {
        let key = ObjectIdentifier(type)
        if let existing = parts[key] as? Part { return existing }
        let part = make()
        parts[key] = part
        return part
    }

    func changeCount(for url: URL) -> UInt64 { frames[url]?.count ?? 0 }

    fileprivate func recordChange(to contents: FrameContents, at url: URL) {
        let previous = frames[url]
        guard previous?.contents != contents else { return }
        frames[url] = FrameRevision(count: (previous?.count ?? 0) + 1, contents: contents)
    }

    func forgetFrame(_ url: URL) { frames.removeValue(forKey: url) }

    func reset() {
        frames.removeAll()
        parts.removeAll()
    }
}

extension RollModel {
    /// Call after committing a change to the frame. Repeated notifications for the same values share one revision.
    func recordAgentFrameChange(for frame: Frame) {
        let url = frame.url
        let own = frameControls(frame)
        agentEdits.recordChange(to: AgentEditState.FrameContents(
            edit: manualGestures[url] ?? undoState(for: frame), own: own,
            stockID: own.stock ?? missingRollStockID ?? currentStock?.id,
            renderedStockID: stock(for: frame)?.id, stockDigest: stockDigests[safe: stockIndex(for: frame)],
            controls: controls(for: frame), grain: grain(for: frame), halation: halation(for: frame),
            flagged: isFlagged(frame)), at: url)
    }
}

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

    func requireRestoredRoll() throws(AgentCode) {
        guard !context.model.isRestoringManual else { throw .notReady }
    }

    func waitForOpenFrame(_ reference: AgentFrameReference) async throws -> Frame {
        let clock = ContinuousClock()
        while clock.now < context.deadline {
            try Task.checkCancellation()
            try context.checkAccess(.edits)
            try requireRestoredRoll()
            let frame = try openFrame(reference)
            let model = context.model
            if idleUndoManager != nil, model.canAdjust(frame) { return frame }
            if model.manualPreparationErrors[frame.url] != nil { throw AgentCode.sourceUnavailable }
            if model.adjustmentIssue(for: frame) != nil { throw AgentCode.notReady }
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
        try requireRestoredRoll()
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

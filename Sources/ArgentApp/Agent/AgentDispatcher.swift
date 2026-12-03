import AppKit
import ArgentAgent
import ArgentRoll
import Foundation

extension AgentService {
    func dispatch(_ call: AgentCall, from connection: UUID, stage: AgentStage = AgentCatalogue.activeStage,
                  handler override: AgentToolHandler? = nil,
                  authorized: @MainActor (UUID) -> Void = { _ in },
                  setReplyRelease: @escaping (@escaping AgentReplyRelease) -> Void = { _ in },
                  progress: @escaping @MainActor (Double, Double?) -> Void = { _, _ in }) async -> AgentToolResult? {
        guard !Task.isCancelled else { return nil }
        guard isSwitchEnabled else { return AgentResultBuilder.error(.agentsOff) }
        guard let model else { return AgentResultBuilder.error(.appUnreachable) }
        refreshOpening()
        let grant: AgentGrant
        do {
            grant = try state.admit(connection, opening: state.openingID)
        } catch {
            return AgentResultBuilder.error(error)
        }
        let opening = grant.openingID
        authorized(opening)
        guard let descriptor = AgentCatalogue.tools(at: stage).first(where: { $0.name == call.tool }),
              let handler = override ?? AgentToolHandler.all.first(where: { $0.name == call.tool })
        else { return AgentResultBuilder.error(.invalidArguments) }

        let deadline = ContinuousClock.now.advanced(by: .seconds(20))
        let context = AgentToolContext(
            model: model, state: state, connectionID: connection, openingID: opening, stage: stage, deadline: deadline,
            checkAccess: { [weak self] access throws(AgentCode) in
                guard let self else { throw .appUnreachable }
                try self.checkAccess(connection, opening: opening, access: access, tool: call.tool)
            },
            reportProgress: { [weak self] completed, total in
                guard !Task.isCancelled, completed.isFinite, completed >= 0,
                      total.map({ $0.isFinite && $0 >= completed }) ?? true,
                      let self, (try? self.checkAccess(connection, opening: opening, access: .details)) != nil
                else { return }
                progress(completed, total)
            },
            setReplyRelease: setReplyRelease)
        var result: AgentToolResult
        do {
            if handler.isImplemented, handler.requiresRestoredRoll, model.isRestoringManual {
                try state.checkGrant(connection, opening: opening, access: descriptor.readOnly ? .details : .edits)
                return AgentResultBuilder.RefusalAdvice.restoringRoll.result
            }
            if !descriptor.readOnly {
                try context.checkAccess(.edits)
                #if DEBUG
                await waitForDebugHold(call.tool, context: context)
                try Task.checkCancellation()
                try context.checkAccess(.edits)
                #endif
            } else if call.tool != "status", call.tool.hasPrefix("view_") || call.tool == "compare_frames" {
                if model.isQuitting || model.isOpeningRoll || model.isScanning { throw AgentCode.appBusy }
            }
            result = try await handler.run(call, context)
            #if DEBUG
            if descriptor.readOnly, result.code == nil { await waitForDebugHold(call.tool, context: context) }
            #endif
        } catch let refusal as AgentFrameEditRefusal {
            result = refusal.result
        } catch let code as AgentCode {
            let busy = code == .appBusy || code == .developing ? model.agentBusyReason : nil
            var fields = AgentResultBuilder.error(code, busy: busy).fields
            if code == .busy, call.tool == "develop",
               let job = state.newestJob(for: connection, opening: opening),
               [.asked, .preparing, .running].contains(job.phase) {
                fields["job_id"] = .string(job.id.uuidString)
            }
            result = AgentToolResult(fields: fields, code: code)
        } catch is CancellationError {
            return nil
        } catch {
            result = AgentResultBuilder.error(.appUnreachable)
        }
        guard !Task.isCancelled, (try? checkAccess(connection, opening: opening, access: .details)) != nil else { return nil }
        if !result.pictures.isEmpty {
            guard grant.seePreviews else { return AgentResultBuilder.error(.previewsNotAllowed) }
            guard ["view_frame", "view_roll", "compare_frames"].contains(call.tool) else {
                return AgentResultBuilder.error(.appUnreachable)
            }
        }
        if result.code == .notReady, handler.requiresRestoredRoll,
           model.isRestoringManual, result.fields["reason"] == nil {
            var fields = result.fields
            fields.merge(AgentResultBuilder.RefusalAdvice.restoringRoll.fields) { _, advice in advice }
            result = AgentToolResult(fields: fields, code: .notReady)
        }
        if result.code == .appBusy, result.fields["busy"] == nil {
            let advice: AgentResultBuilder.RefusalAdvice?
            if case .string(let next)? = result.fields["next"] { advice = .init(rawValue: next) }
            else { advice = nil }
            if advice == nil {
                var fields = result.fields
                let context = busyError(for: call.tool, in: model)
                fields.merge(context.fields) { _, contextual in contextual }
                result = AgentToolResult(fields: fields, code: .appBusy)
            }
        }
        if result.code == nil, call.tool != "status" { state.connections[connection]?.lastAction = call.tool }
        return AgentResultBuilder.build(result, for: descriptor, stage: stage)
    }

    private func busyError(for tool: String, in model: RollModel) -> AgentToolResult {
        if let busy = model.agentBusyReason { return AgentResultBuilder.error(.appBusy, busy: busy) }
        switch tool {
        case "view_frame", "view_roll", "compare_frames": return AgentResultBuilder.RefusalAdvice.renderingPreviews.result
        case "set_roll_look": return AgentEditTransaction.nativeBusyAdvice(in: model).result
        case "develop": return AgentResultBuilder.RefusalAdvice.preparingDevelop.result
        default: return AgentResultBuilder.error(.appBusy)
        }
    }

    func checkAccess(_ connection: UUID, opening: UUID, access: AgentAccess, tool: String? = nil) throws(AgentCode) {
        guard isSwitchEnabled else { throw .agentsOff }
        guard let model else { throw .appUnreachable }
        refreshOpening()
        try state.checkGrant(connection, opening: opening, access: access)
        if case .edits = access, tool == "develop" { model.agentDevelopQuestion?.expireIfNeeded() }
        if case .edits = access, let busy = model.agentBusyReason, busy != .restoring {
            if tool == "develop" {
                if busy == .developing || (busy == .dialog && (model.isAskingToDevelop || model.agentDevelopQuestion != nil)) {
                    throw .busy
                }
                if busy == .dialog || busy == .settings { return }
            }
            throw busy == .developing ? .developing : .appBusy
        }
    }
}

extension RollModel {
    var agentBusyReason: AgentBusyReason? {
        if isQuitting { return .quitting }
        if isOpeningRoll || isScanning { return .opening }
        if frameMove != nil { return .movingFrames }
        if isDeveloping { return .developing }
        if activeStockBuilder != nil { return .stockBuilder }
        if isImportSourceShown || isImporting || importSession != .idle || isRecordingImport { return .importing }
        if isSheetShown || renamingRoll != nil || Self.agentNativeDialogIsOpen { return .dialog }
        if workspacePage == .settings { return .settings }
        if isRestoringManual { return .restoring }
        return nil
    }

    private static var agentNativeDialogIsOpen: Bool {
        guard let app = NSApp else { return false }
        return app.modalWindow != nil || app.windows.contains {
            $0.attachedSheet != nil || ($0.isVisible && $0 is NSSavePanel)
        }
    }

    func agentFrameHasGesture(_ frame: Frame) -> Bool {
        manualGestures[frame.url] != nil || maskEditor.press?.frame.url == frame.url
            || (maskEditor.isPlacing && shownFrame?.url == frame.url)
            || (remove.frame == frame.url && removalRuns.stroke != nil)
            || halationAdjusting == .frame(frame.url) || halationAdjusting == .roll
    }
}

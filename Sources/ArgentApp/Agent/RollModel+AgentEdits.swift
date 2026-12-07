import AppKit
import ArgentAgent
import ArgentCore
import ArgentRoll
import Foundation

/// The frame changes and typed parts live in memory for the roll opening. A roll reset clears both.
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
    private var gestureBaselines: [URL: AutomaticBaseline] = [:]
    var unreadableSavedAdjustments: [URL: String] = [:]
    var heldCurvePoints: [URL: HeldCurvePoint] = [:]

    func part<Part: AnyObject>(_ type: Part.Type, make: () -> Part) -> Part {
        let key = ObjectIdentifier(type)
        if let existing = parts[key] as? Part { return existing }
        let part = make()
        parts[key] = part
        return part
    }

    func changeCount(for url: URL) -> UInt64 { frames[url]?.count ?? 0 }

    fileprivate func seed(_ contents: FrameContents, at url: URL) {
        if frames[url] == nil { frames[url] = FrameRevision(count: 0, contents: contents) }
    }

    fileprivate func recordChange(to contents: FrameContents, at url: URL) {
        let previous = frames[url]
        guard previous?.contents != contents else { return }
        frames[url] = FrameRevision(count: (previous?.count ?? 0) + 1, contents: contents)
    }

    func originalGestureBaseline(_ baseline: AutomaticBaseline, for url: URL) -> AutomaticBaseline {
        if let original = gestureBaselines[url] { return original }
        gestureBaselines[url] = baseline
        return baseline
    }

    func clearGesture(for url: URL) {
        gestureBaselines.removeValue(forKey: url)
        heldCurvePoints.removeValue(forKey: url)
    }

    func frameLeftOpening(_ url: URL) {
        frames.removeValue(forKey: url)
        unreadableSavedAdjustments.removeValue(forKey: url)
        clearGesture(for: url)
        clearParts()
    }

    func clearParts() { parts.removeAll() }

    func reset() {
        frames.removeAll()
        unreadableSavedAdjustments.removeAll()
        gestureBaselines.removeAll()
        heldCurvePoints.removeAll()
        clearParts()
    }
}

extension RollModel {
    func seedAgentFrameChanges(for frames: [Frame]) {
        for frame in frames { agentEdits.seed(agentFrameContents(for: frame), at: frame.url) }
    }

    /// Call after committing a change to the frame. Repeated notifications for the same values share one revision.
    func recordAgentFrameChange(for frame: Frame) {
        agentEdits.recordChange(to: agentFrameContents(for: frame), at: frame.url)
    }

    /// Adds recovery advice to an existing refusal, without interpreting native error text.
    func agentAdjustmentRefusal(for frame: Frame) -> AgentFrameEditRefusal {
        typealias Readiness = AgentResultBuilder.FrameReadiness
        let url = frame.url
        if manualPreparationErrors[url] != nil {
            let advice = AgentResultBuilder.RefusalAdvice.retryAdjustmentPreparation
            return AgentFrameEditRefusal(code: advice.code, fields: advice.fields)
        }
        if let issue = manualErrors[url] {
            if manualIssueRequiresReapply(for: frame), stock(for: frame) != nil {
                return Readiness.adjustmentsHeld.refusal
            }
            // The original load error may have been cleared or replaced by a native edit.
            if let unreadable = agentEdits.unreadableSavedAdjustments[url], unreadable.utf8.elementsEqual(issue.utf8) {
                return Readiness.savedAdjustmentsUnreadable.refusal
            }
            return Readiness.adjustmentUnavailable.refusal
        }
        guard let edit = manualEdits[url], let stock = stock(for: frame),
              let digest = stockDigests[safe: stockIndex(for: frame)]
        else { return Readiness.adjustmentUnavailable.refusal }
        do {
            _ = try DevelopmentResolver.resolve(stock: stock, stockDigest: digest,
                controls: controls(for: frame), aim: printAim(for: frame), manual: edit,
                grain: grain(for: frame).amount, grainSeed: frame.grainSeed, sharpen: true)
        } catch DevelopmentResolver.Failure.stockChanged {
            return (edit.isEmpty ? Readiness.adjustmentUnavailable : .baselineOutdated).refusal
        } catch DevelopmentResolver.Failure.unsupportedResolver, DevelopmentResolver.Failure.invalidBaseline,
                ManualDevelopmentError.invalidReference, ManualDevelopmentError.unsupportedVersion,
                MaskError.lightCompiler, MaskError.unsupportedVersion {
            return (edit.isEmpty ? Readiness.adjustmentUnavailable : .baselineUpdateNeeded).refusal
        } catch {
            return Readiness.adjustmentUnavailable.refusal
        }
        if !edit.isEmpty, maskCompilerGate(for: frame) == .needsUpdate, canAdjust(frame) {
            return Readiness.baselineUpdateNeeded.refusal
        }
        return Readiness.adjustmentUnavailable.refusal
    }

    private func agentFrameContents(for frame: Frame) -> AgentEditState.FrameContents {
        let url = frame.url
        let own = frameControls(frame)
        return AgentEditState.FrameContents(
            edit: manualGestures[url] ?? undoState(for: frame), own: own,
            stockID: own.stock ?? missingRollStockID ?? currentStock?.id,
            renderedStockID: stock(for: frame)?.id, stockDigest: stockDigests[safe: stockIndex(for: frame)],
            controls: controls(for: frame), grain: grain(for: frame), halation: halation(for: frame),
            flagged: isFlagged(frame))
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
        var prepareTask: Task<Void, Never>?
        defer { prepareTask?.cancel() }
        while clock.now < context.deadline {
            try Task.checkCancellation()
            try context.checkAccess(.edits)
            try requireRestoredRoll()
            let frame = try openFrame(reference)
            let model = context.model
            if idleUndoManager != nil, model.canAdjust(frame) { return frame }
            if model.adjustmentIssue(for: frame) != nil {
                throw model.agentAdjustmentRefusal(for: frame)
            }
            if prepareTask == nil,
               model.manualReadySources[frame.url]?.source != SourceStamp.of(frame.url)
               || !model.manualLoaded.contains(frame.url) || model.analysis(for: frame) == nil {
                prepareTask = Task { await model.prepareManualAdjustments(for: frame) }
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

    static func nativeBusyAdvice(in model: RollModel) -> AgentResultBuilder.RefusalAdvice {
        if let manager = model.manualUndoManager, manager.groupingLevel > 0 || manager.isUndoing || manager.isRedoing {
            return .nativeEdit
        }
        return .undoUnavailable
    }

    func withUndoGroup<Output>(_ write: () -> Output) throws -> Output {
        try Task.checkCancellation()
        guard ContinuousClock.now < context.deadline else { throw AgentCode.timedOut }
        try requireRestoredRoll()
        guard let manager = idleUndoManager else {
            let advice = Self.nativeBusyAdvice(in: context.model)
            throw AgentFrameEditRefusal(code: advice.code, fields: advice.fields)
        }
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

@MainActor
final class AgentChoiceSaves {
    struct Scope {
        let frames: Set<URL>
        let callbacks: [URL: (ManualSaveOutcome) -> Void]
    }

    var scope: Scope?
}

extension RollModel {
    var agentChoiceSaves: AgentChoiceSaves {
        agentEdits.part(AgentChoiceSaves.self, make: AgentChoiceSaves.init)
    }

    func canCommitAgentOwnChange(for frame: Frame, edit: ManualEdit?, own: FrameControls) -> Bool {
        guard own != frameControls(frame) else { return true }
        let index = stockIndex(own: own)
        guard let stock = installedStocks[safe: index], let digest = stockDigests[safe: index] else { return false }
        guard let edit else { return true }
        return (try? DevelopmentResolver.resolve(stock: stock, stockDigest: digest,
            controls: own.applied(to: controls), aim: edit.baseline.aim, manual: edit,
            grain: (own.grain ?? output.grain).amount, grainSeed: frame.grainSeed)) != nil
    }

    func agentFrameEdit(for frame: Frame, values: ManualAdjustments, own: FrameControls,
                        autoAim: PrintAim? = nil) throws -> FrameEditWrite {
        var edit = manualEdits[frame.url]
        if edit != nil {
            edit?.adjustments = values
            if edit?.isEmpty == true { edit = nil }
        } else if !values.isIdentity {
            let resolvedAim: PrintAim
            if let autoAim {
                resolvedAim = autoAim
            } else {
                let changed = stockIndex(own: own) != stockIndex(for: frame) || own.applied(to: controls) != controls(for: frame)
                let changedAim = changed ? autoAims(applying: [frame.url: own])[frame.url] : nil
                resolvedAim = changedAim ?? printAim(for: frame)
            }
            let baseline = try agentAutomaticPin(for: frame, own: own, aim: resolvedAim)
            edit = ManualEdit(adjustments: values, baseline: baseline)
        }
        return FrameEditWrite(frame: frame, edit: edit, own: own)
    }

    func agentUndoPins(for frames: [Frame]) -> [URL: AutomaticBaseline] {
        Dictionary(uniqueKeysWithValues: frames.compactMap { frame in
            guard AgentReferences.committedEdit(for: frame, in: self) == nil, heldManualEdits[frame.url] == nil,
                  let pin = try? agentAutomaticPin(for: frame, own: frameControls(frame), aim: printAim(for: frame)) else { return nil }
            return (frame.url, pin)
        })
    }

    private func agentAutomaticPin(for frame: Frame, own: FrameControls, aim: PrintAim) throws -> AutomaticBaseline {
        guard isBalanced, let raw = manualReadySources[frame.url], raw.source == SourceStamp.of(frame.url) else {
            throw AgentCode.notReady
        }
        let index = stockIndex(own: own)
        guard let stock = films?.stocks[safe: index], let digest = stockDigests[safe: index] else { throw AgentCode.stockMissing }
        return try freshManualBaseline(for: frame, verified: raw, stock: stock, stockDigest: digest,
            controls: own.applied(to: controls), aim: aim, grain: own.grain ?? output.grain,
            halation: OutputSettings.halationAmount(own.halation ?? output.halation), origin: .auto)
    }
}

struct AgentFrameEditRefusal: Error {
    let code: AgentCode
    var fields: AgentObject = [:]

    var result: AgentToolResult {
        AgentToolResult(fields: AgentResultBuilder.error(code).fields.merging(fields) { _, new in new }, code: code)
    }
}

@MainActor
private final class AgentBatchSaves {
    var outcomes: [URL: ManualSaveOutcome] = [:]

    func callback(for url: URL) -> (ManualSaveOutcome) -> Void {
        { [weak self] outcome in self?.outcomes[url] = outcome }
    }
}

extension AgentEditTransaction {
    func runBatch(_ targets: [AgentFrameReference], actionName: (Int) -> String,
                  needsMaskGeometry: Bool = false, needsAutoDescriptors: Bool = false, waitForSave: Bool = true,
                  needsSettledAuto: (Frame) -> Bool, validate: () throws -> Void = {},
                  prepare: (@MainActor () async throws -> Void)? = nil,
                  requiresRenderableEdit: Bool = true,
                  validateCurrentEdit: (Frame) throws(AgentCode) -> Void = { _ in },
                  onRegistered: ((AgentUndoHistory.Step) -> Void)? = nil,
                  plan: (Frame) throws -> FrameEditWrite) async throws -> AgentToolResult {
        guard targets.count <= AgentCatalogue.adjustmentBatchLimit else {
            throw AgentFrameEditRefusal(code: .tooLarge, fields: ["field": .string("arguments.references"),
                "limit": .integer(Int64(AgentCatalogue.adjustmentBatchLimit))])
        }
        guard !targets.isEmpty, targets.allSatisfy({ $0.revision != nil }), Set(targets.map(\.frameID)).count == targets.count else {
            throw AgentFrameEditRefusal(code: .invalidArguments, fields: ["field": .string("arguments.references")])
        }
        var admitted: [Result<Frame, AgentCode>] = []
        var committed: [(index: Int, url: URL)] = []
        let saves = AgentBatchSaves()
        let reply: AgentToolResult
        do {
            reply = try await run(validate: {
                try checkBatchOpening()
                try validate()
                if admitted.isEmpty {
                    admitted = targets.map { reference in
                        do throws(AgentCode) { return .success(try batchFrame(reference)) }
                        catch { return .failure(error) }
                    }
                }
            }, prepare: {
                try await prepareBatch(admitted.compactMap { try? $0.get() }, needsMaskGeometry: needsMaskGeometry,
                    needsAutoDescriptors: needsAutoDescriptors, needsSettledAuto: needsSettledAuto,
                    requiresRenderableEdit: requiresRenderableEdit, validateCurrentEdit: validateCurrentEdit, prepare: prepare)
            }, commit: { preparation in
                var outcomes: [AgentValue] = []
                var writes: [FrameEditWrite] = []
                let model = context.model
                for (index, target) in targets.enumerated() {
                    let outcome: AgentObject
                    do {
                        let frame: Frame
                        do throws(AgentCode) {
                            _ = try admitted[index].get()
                            frame = try batchFrame(target)
                        } catch {
                            if error == .notReady { throw AgentResultBuilder.FrameReadiness.rawSettling.refusal }
                            throw error
                        }
                        if let reason = preparation[frame.url] { throw reason }
                        guard try batchFrameReady(
                            frame, needsSettledAuto: needsSettledAuto(frame),
                            requiresRenderableEdit: requiresRenderableEdit, validateCurrentEdit: validateCurrentEdit
                        ) else {
                            throw Self.batchTimeout(needsSettledAuto(frame) && !model.isBalanced
                                ? "Wait for Argent to settle this frame's Automatic baseline, then read this frame again."
                                : AgentResultBuilder.FrameReadiness.framePreparation.next)
                        }
                        let write = try plan(frame)
                        let previousOwn = model.frameControls(frame)
                        if let edit = write.edit, write.own != previousOwn {
                            let stockIndex = model.stockIndex(own: write.own)
                            guard let stock = model.installedStocks[safe: stockIndex], let digest = model.stockDigests[safe: stockIndex]
                            else { throw AgentCode.stockMissing }
                            do {
                                _ = try DevelopmentResolver.resolve(stock: stock, stockDigest: digest,
                                    controls: write.own.applied(to: model.controls), aim: edit.baseline.aim, manual: edit,
                                    grain: (write.own.grain ?? model.output.grain).amount, grainSeed: frame.grainSeed)
                            } catch DevelopmentResolver.Failure.stockChanged {
                                throw AgentResultBuilder.FrameReadiness.proposedBaseline.refusal
                            } catch {
                                throw AgentResultBuilder.FrameReadiness.adjustmentUnavailable.refusal
                            }
                        }
                        if model.manualEdits[frame.url] == write.edit, previousOwn == write.own {
                            outcome = ["reference": target.value, "outcome": .string("unchanged")]
                        } else {
                            committed.append((index, frame.url))
                            writes.append(write)
                            outcome = [:]
                        }
                    } catch let refusal as AgentFrameEditRefusal {
                        outcome = Self.skipped(target, refusal.result)
                    } catch let code as AgentCode {
                        let refusal = code == .notReady ? AgentResultBuilder.FrameReadiness.framePreparation.refusal.result
                            : AgentResultBuilder.error(code)
                        outcome = Self.skipped(target, refusal)
                    } catch is ToneCurveError {
                        outcome = Self.skipped(target, AgentResultBuilder.FrameReadiness.framePreparation.refusal.result)
                    } catch {
                        outcome = Self.skipped(target, AgentResultBuilder.error(.internalError))
                    }
                    outcomes.append(.object(outcome))
                }
                guard !writes.isEmpty else { return AgentToolResult(fields: ["outcomes": .array(outcomes)]) }
                let id = UUID(), name = actionName(writes.count)
                let callbacks = Dictionary(uniqueKeysWithValues: committed.map { ($0.url, saves.callback(for: $0.url)) })
                let frames = writes.map(\.frame)
                let autoPins = model.agentUndoPins(for: frames)
                let previous = AgentUndoHistory.top(in: model)
                let change = try withUndoGroup {
                    let states = model.writeFrameEdits(writes, onSave: callbacks)
                    model.registerPasteUndo(states, actionName: name, reveal: false, preserveGestures: true, autoPins: autoPins)
                    var revisions: [URL: AgentChange.Revisions] = [:]
                    for (entry, frame) in zip(committed, frames) {
                        guard let after = context.state.references.reference(for: frame, in: model),
                              let beforeRevision = targets[entry.index].revision, let afterRevision = after.revision
                        else { continue }
                        revisions[entry.url] = .init(before: beforeRevision, after: afterRevision)
                        outcomes[entry.index] = .object(["reference": after.value, "outcome": .string("applied")])
                    }
                    let change = AgentChange(id: id, connectionID: context.connectionID, openingID: context.openingID,
                                             title: name, frames: frames.map(\.url), revisions: revisions)
                    let before = AgentUndoValues(paste: states, frames: frames, autoPins: autoPins)
                    let after = AgentUndoValues(paste: frames.map(model.pasteUndoState), frames: frames,
                                                autoPins: model.agentUndoPins(for: frames))
                    let step = AgentUndoHistory.register(change, before: before, after: after, previous: previous, in: context)
                    onRegistered?(step)
                    return change
                }
                context.state.changes.append(change)
                guard change.revisions.count == writes.count else { throw AgentCode.internalError }
                return AgentToolResult(fields: ["outcomes": .array(outcomes), "step_id": .string(id.uuidString)])
            })
        } catch AgentCode.timedOut {
            let outcomes = targets.enumerated().map { index, target in
                if admitted.indices.contains(index), case .failure(let code) = admitted[index] {
                    return AgentValue.object(Self.skipped(target, AgentResultBuilder.error(code)))
                }
                return .object(Self.skipped(target, AgentResultBuilder.error(.timedOut)))
            }
            return AgentToolResult(fields: ["outcomes": .array(outcomes)])
        }
        guard let step = reply.fields["step_id"], case .array(var outcomes) = reply.fields["outcomes"] else { return reply }
        let clock = ContinuousClock()
        while waitForSave, saves.outcomes.count < committed.count, clock.now < context.deadline {
            try context.checkAccess(.details)
            try await clock.sleep(until: min(context.deadline, clock.now + .milliseconds(10)))
        }
        try Task.checkCancellation()
        try context.checkAccess(.details)
        for (index, url) in committed {
            guard case .object(var fields) = outcomes[index] else { continue }
            switch saves.outcomes[url] {
            case .saved(let published):
                fields["save"] = .string("saved")
                fields["published"] = .bool(published)
            case .failed:
                fields["save"] = .string("save_failed")
                fields["published"] = .bool(false)
            case nil:
                fields["save"] = .string("saving")
                fields["published"] = .null
            }
            outcomes[index] = .object(fields)
        }
        return AgentToolResult(fields: ["outcomes": .array(outcomes), "step_id": step])
    }

    private func checkBatchOpening() throws(AgentCode) {
        guard context.state.references.synchronize(with: context.model) == context.openingID else { throw .rollChanged }
    }

    private func batchFrame(_ reference: AgentFrameReference) throws(AgentCode) -> Frame {
        guard reference.openingID == context.openingID else { throw .rollChanged }
        let frame = try context.state.references.resolve(reference, in: context.model, forWrite: true)
        guard !context.model.agentFrameHasGesture(frame) else { throw .frameBusy }
        return frame
    }

    private func batchFrameReady(_ frame: Frame, needsSettledAuto: Bool, requiresRenderableEdit: Bool,
                                 validateCurrentEdit: (Frame) throws(AgentCode) -> Void) throws(AgentFrameEditRefusal) -> Bool {
        let model = context.model, url = frame.url
        if model.manualPreparationErrors[url] != nil { throw model.agentAdjustmentRefusal(for: frame) }
        if model.measurementFailures[url] != nil {
            throw AgentFrameEditRefusal(code: .sourceUnavailable)
        }
        do { try validateCurrentEdit(frame) } catch { throw AgentFrameEditRefusal(code: error) }
        if requiresRenderableEdit, model.adjustmentIssue(for: frame) != nil {
            throw model.agentAdjustmentRefusal(for: frame)
        }
        guard let verified = model.manualReadySources[url], verified.source == SourceStamp.of(url) else { return false }
        return model.manualLoaded.contains(url) && model.analysis(for: frame) != nil
            && (!needsSettledAuto || model.isBalanced)
    }

    private func prepareBatch(_ frames: [Frame], needsMaskGeometry: Bool, needsAutoDescriptors: Bool,
                              needsSettledAuto: (Frame) -> Bool, requiresRenderableEdit: Bool,
                              validateCurrentEdit: (Frame) throws(AgentCode) -> Void,
                              prepare: (@MainActor () async throws -> Void)?) async throws -> [URL: AgentFrameEditRefusal] {
        guard !frames.isEmpty else { return [:] }
        let model = context.model
        let clock = ContinuousClock()
        let deadline = context.deadline - min(.milliseconds(150), max(.zero, clock.now.duration(to: context.deadline) / 4))
        var frameWork: Task<Void, Never>?, balance: Task<Void, Never>?, extraWork: Task<Void, Never>?
        var prepared: Set<URL> = [], descriptorsReady = !needsAutoDescriptors, extra: Result<Void, Error>?
        var waiting = frames, result: [URL: AgentFrameEditRefusal] = [:]
        // Shared reads may still be clearing a decoder or a restore. The call's deadline never waits for that cleanup.
        defer { frameWork?.cancel(); balance?.cancel(); extraWork?.cancel() }
        if let prepare {
            extraWork = Task {
                do { try await prepare(); extra = .success(()) } catch { extra = .failure(error) }
            }
        } else { extra = .success(()) }
        while clock.now < deadline {
            try Task.checkCancellation()
            try context.checkAccess(.edits)
            try checkBatchOpening()
            try extra?.get()
            try requireRestoredRoll()
            if frameWork == nil {
                let preparing = frames.filter { frame in
                    needsMaskGeometry || (try? batchFrameReady(
                        frame, needsSettledAuto: false, requiresRenderableEdit: requiresRenderableEdit,
                        validateCurrentEdit: validateCurrentEdit
                    )) == false
                }
                let describing = needsAutoDescriptors ? frames.filter(needsSettledAuto) : []
                frameWork = Task {
                    await model.preparePasteFrames(preparing, needsMaskGeometry: needsMaskGeometry) { frame in
                        prepared.insert(frame.url)
                    }
                    if !describing.isEmpty, !Task.isCancelled {
                        await model.prepareAutoDescriptors(for: describing, generation: model.balanceGeneration)
                        if !Task.isCancelled { await model.prepareAutoLinks() }
                    }
                    descriptorsReady = true
                }
            }
            waiting.removeAll { frame in
                do throws(AgentFrameEditRefusal) {
                    return try batchFrameReady(frame, needsSettledAuto: needsSettledAuto(frame),
                                               requiresRenderableEdit: requiresRenderableEdit, validateCurrentEdit: validateCurrentEdit)
                        && (!needsMaskGeometry || prepared.contains(frame.url))
                } catch {
                    result[frame.url] = error
                    return true
                }
            }
            if waiting.isEmpty, descriptorsReady, extra != nil, idleUndoManager != nil || result.count == frames.count {
                return result
            }
            if !model.isBalanced, balance == nil, waiting.contains(where: needsSettledAuto) {
                balance = Task { _ = await model.settledDecision(priority: .veryHigh) }
            }
            try await clock.sleep(until: min(deadline, clock.now + .milliseconds(25)))
        }
        try Task.checkCancellation()
        try extra?.get()
        if !descriptorsReady || extra == nil { waiting = frames.filter { result[$0.url] == nil } }
        for frame in waiting {
            let next: String
            if !model.manualLoaded.contains(frame.url) || model.analysis(for: frame) == nil {
                next = AgentResultBuilder.FrameReadiness.framePreparation.next
            } else if needsMaskGeometry && !prepared.contains(frame.url) {
                next = "Wait for Argent to prepare the mask geometry on this frame, then read this frame again."
            } else if needsSettledAuto(frame) && (!model.isBalanced || !descriptorsReady) {
                next = "Wait for Argent to settle this frame's Automatic baseline, then read this frame again."
            } else if extra == nil {
                next = "Wait for Argent to prepare the source adjustments, then read this frame again."
            } else {
                next = "The batch deadline passed while preparing this frame. Read this frame again, then try it separately."
            }
            result[frame.url] = Self.batchTimeout(next)
        }
        return result
    }

    private static func batchTimeout(_ next: String) -> AgentFrameEditRefusal {
        AgentFrameEditRefusal(code: .timedOut, fields: ["next": .string(next)])
    }

    private static func skipped(_ reference: AgentFrameReference, _ refusal: AgentToolResult) -> AgentObject {
        var fields = refusal.fields
        if refusal.code == .notReady, fields["reason"] == nil {
            fields = AgentResultBuilder.FrameReadiness.rawSettling.refusal.fields.merging(fields) { suggested, _ in suggested }
        } else if refusal.code == .timedOut, fields["next"] == AgentResultBuilder.error(.timedOut).fields["next"] {
            fields["next"] = .string("The batch deadline passed before this frame could be edited. Read this frame again, then try it separately.")
        }
        return fields.merging([
            "reference": reference.value, "outcome": .string("skipped"),
            "code": .string((refusal.code ?? .internalError).rawValue),
        ]) { _, new in new }
    }
}

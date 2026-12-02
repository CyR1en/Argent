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

    func clearGestureBaseline(for url: URL) { gestureBaselines.removeValue(forKey: url) }

    func frameLeftOpening(_ url: URL) {
        frames.removeValue(forKey: url)
        clearGestureBaseline(for: url)
        clearParts()
    }

    func clearParts() { parts.removeAll() }

    func reset() {
        frames.removeAll()
        gestureBaselines.removeAll()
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

@MainActor
final class AgentChoiceSaves {
    struct Scope {
        let frames: Set<URL>
        let callbacks: [URL: (ManualSaveOutcome) -> Void]
    }

    var scope: Scope?
}

extension RollModel {
    struct BatchUndoGesture {
        let start: ManualUndoState
        let live: ManualAdjustments
        let edit: ManualEdit?
        let lightHeld: Bool
    }

    func resumeBatchUndoGesture(_ gesture: BatchUndoGesture, for frame: Frame, autoPin: AutomaticBaseline?) {
        let start = gesture.start.edit?.adjustments ?? .identity
        let pin: AutomaticBaseline? = if manualEdits[frame.url] == nil,
            let raw = manualReadySources[frame.url], raw.source == SourceStamp.of(frame.url),
            let candidate = autoPin ?? (try? agentAutomaticPin(for: frame, own: frameControls(frame), aim: printAim(for: frame))),
            raw.sha256 == candidate.sourceSHA256 {
            candidate
        } else { nil }
        if gesture.lightHeld {
            beginLightAdjusting(for: frame)
            let moved = ManualAdjustments.Slider.allCases.filter { start.value(for: $0) != gesture.live.value(for: $0) }
            guard !moved.isEmpty else { return }
            if let pin, var edit = gesture.edit {
                // An off-screen first edit may have no visible Auto print to repin the person's live gesture.
                var values = manualAdjustments(for: frame)
                for slider in moved {
                    if let next = try? values.setting(slider, to: gesture.live.value(for: slider)) { values = next }
                }
                edit.baseline = pin
                edit.adjustments = values
                manualEdits[frame.url] = edit
            } else {
                for slider in moved { moveLight(slider, to: gesture.live.value(for: slider), for: frame) }
            }
            return
        }
        var values = manualAdjustments(for: frame)
        var curves = values.curves
        for channel in ToneCurves.Channel.allCases {
            let before = start.curves.curve(for: channel), live = gesture.live.curves.curve(for: channel)
            guard before != live else { continue }
            var restored = curves.curve(for: channel)
            if before.points != live.points, let next = try? restored.setting(points: live.points) { restored = next }
            for region in CurveRegion.allCases where before.regions.value(for: region) != live.regions.value(for: region) {
                if let next = try? restored.setting(region, to: live.regions.value(for: region)) { restored = next }
            }
            if let next = try? curves.setting(channel, to: restored) { curves = next }
        }
        if curves != values.curves { values = values.settingCurves(curves) }
        if start.masks != gesture.live.masks { values = values.settingMasks(gesture.live.masks) }
        if start.removals != gesture.live.removals, let changed = try? values.settingRemovals(gesture.live.removals) { values = changed }
        guard values != manualAdjustments(for: frame) else { return }
        guard var edit = manualEdits[frame.url] ?? pin.map({ ManualEdit(adjustments: values, baseline: $0) }) else { return }
        edit.adjustments = values
        if start.masks != gesture.live.masks, let live = gesture.edit {
            edit.maskNotes = live.maskNotes
            edit.curveVersion = live.curveVersion
        }
        manualEdits[frame.url] = edit
    }
}

extension RollModel {
    var agentChoiceSaves: AgentChoiceSaves {
        agentEdits.part(AgentChoiceSaves.self, make: AgentChoiceSaves.init)
    }

    func agentFrameEdit(for frame: Frame, values: ManualAdjustments, own: FrameControls) throws -> FrameEditWrite {
        var edit = manualEdits[frame.url]
        if edit != nil {
            edit?.adjustments = values
            if edit?.isEmpty == true { edit = nil }
        } else if !values.isIdentity {
            let changed = stockIndex(own: own) != stockIndex(for: frame) || own.applied(to: controls) != controls(for: frame)
            let changedAim = changed ? autoAims(applying: [frame.url: own])[frame.url] : nil
            let baseline = try agentAutomaticPin(for: frame, own: own, aim: changedAim ?? printAim(for: frame))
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
                  needsMaskGeometry: Bool = false, needsAutoDescriptors: Bool = false,
                  needsSettledAuto: (Frame) -> Bool, validate: () throws -> Void = {},
                  prepare: (@MainActor () async throws -> Void)? = nil,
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
                    needsAutoDescriptors: needsAutoDescriptors, needsSettledAuto: needsSettledAuto, prepare: prepare)
            }, commit: { preparation in
                var outcomes: [AgentValue] = []
                var writes: [FrameEditWrite] = []
                let model = context.model
                for (index, target) in targets.enumerated() {
                    let outcome: AgentObject
                    do {
                        _ = try admitted[index].get()
                        let frame = try batchFrame(target)
                        if let reason = preparation[frame.url] { throw reason }
                        guard !model.isRestoringManual else { throw AgentCode.timedOut }
                        guard try batchFrameReady(frame, needsSettledAuto: needsSettledAuto(frame)) else { throw AgentCode.timedOut }
                        let write = try plan(frame)
                        if model.manualEdits[frame.url] == write.edit, model.frameControls(frame) == write.own {
                            outcome = ["reference": target.value, "outcome": .string("unchanged")]
                        } else {
                            committed.append((index, frame.url))
                            writes.append(write)
                            outcome = [:]
                        }
                    } catch let refusal as AgentFrameEditRefusal {
                        outcome = Self.skipped(target, refusal.result)
                    } catch let code as AgentCode {
                        outcome = Self.skipped(target, AgentResultBuilder.error(code))
                    } catch is ToneCurveError {
                        outcome = Self.skipped(target, AgentResultBuilder.error(.notReady))
                    } catch {
                        outcome = Self.skipped(target, AgentResultBuilder.error(.internalError))
                    }
                    outcomes.append(.object(outcome))
                }
                guard !writes.isEmpty else { return AgentToolResult(fields: ["outcomes": .array(outcomes)]) }
                let id = UUID(), name = actionName(writes.count)
                let callbacks = Dictionary(uniqueKeysWithValues: committed.map { ($0.url, saves.callback(for: $0.url)) })
                let autoPins = model.agentUndoPins(for: writes.map(\.frame))
                try withUndoGroup {
                    let states = model.writeFrameEdits(writes, onSave: callbacks)
                    model.registerPasteUndo(states, actionName: name, reveal: false, preserveGestures: true, autoPins: autoPins)
                }
                var revisions: [URL: AgentChange.Revisions] = [:]
                for (entry, write) in zip(committed, writes) {
                    guard let after = context.state.references.reference(for: write.frame, in: model),
                          let beforeRevision = targets[entry.index].revision, let afterRevision = after.revision
                    else { throw AgentCode.internalError }
                    revisions[entry.url] = .init(before: beforeRevision, after: afterRevision)
                    outcomes[entry.index] = .object(["reference": after.value, "outcome": .string("applied")])
                }
                context.state.changes.append(.init(id: id, connectionID: context.connectionID, openingID: context.openingID,
                    title: name, frames: writes.map(\.frame.url), revisions: revisions))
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
        while saves.outcomes.count < committed.count, clock.now < context.deadline {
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

    private func batchFrameReady(_ frame: Frame, needsSettledAuto: Bool) throws(AgentCode) -> Bool {
        let model = context.model, url = frame.url
        if model.manualPreparationErrors[url] != nil || model.measurementFailures[url] != nil { throw .sourceUnavailable }
        if model.adjustmentIssue(for: frame) != nil { throw .notReady }
        guard let verified = model.manualReadySources[url], verified.source == SourceStamp.of(url) else { return false }
        return model.manualLoaded.contains(url) && model.analysis(for: frame) != nil
            && (!needsSettledAuto || model.isBalanced)
    }

    private func prepareBatch(_ frames: [Frame], needsMaskGeometry: Bool, needsAutoDescriptors: Bool,
                              needsSettledAuto: (Frame) -> Bool,
                              prepare: (@MainActor () async throws -> Void)?) async throws -> [URL: AgentCode] {
        guard !frames.isEmpty else { return [:] }
        let model = context.model
        let clock = ContinuousClock()
        let deadline = context.deadline - min(.milliseconds(150), max(.zero, clock.now.duration(to: context.deadline) / 4))
        var frameWork: Task<Void, Never>?, balance: Task<Void, Never>?, extraWork: Task<Void, Never>?
        var prepared: Set<URL> = [], descriptorsReady = !needsAutoDescriptors, extra: Result<Void, Error>?
        var waiting = frames, result: [URL: AgentCode] = [:]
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
            if !model.isRestoringManual {
                if frameWork == nil {
                    let preparing = frames.filter { frame in
                        needsMaskGeometry || (try? batchFrameReady(frame, needsSettledAuto: false)) == false
                    }
                    let describing = needsAutoDescriptors ? frames.filter(needsSettledAuto) : []
                    frameWork = Task {
                        await model.preparePasteFrames(preparing, needsMaskGeometry: needsMaskGeometry) { frame in
                            prepared.insert(frame.url)
                        }
                        if !describing.isEmpty, !Task.isCancelled {
                            await model.prepareAutoDescriptors(for: describing, generation: model.balanceGeneration)
                        }
                        descriptorsReady = true
                    }
                }
                waiting.removeAll { frame in
                    do throws(AgentCode) {
                        return try batchFrameReady(frame, needsSettledAuto: needsSettledAuto(frame))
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
            }
            try await clock.sleep(until: min(deadline, clock.now + .milliseconds(25)))
        }
        try Task.checkCancellation()
        try extra?.get()
        if !descriptorsReady || extra == nil { waiting = frames.filter { result[$0.url] == nil } }
        for frame in waiting { result[frame.url] = .timedOut }
        return result
    }

    private static func skipped(_ reference: AgentFrameReference, _ refusal: AgentToolResult) -> AgentObject {
        refusal.fields.merging([
            "reference": reference.value, "outcome": .string("skipped"),
            "code": .string((refusal.code ?? .internalError).rawValue),
        ]) { _, new in new }
    }
}

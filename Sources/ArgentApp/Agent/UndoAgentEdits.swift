import AppKit
import ArgentAgent
import ArgentCore
import ArgentRoll

@MainActor
struct AgentUndoValues {
    struct Manual {
        let frame: Frame
        let snapshot: ManualUndoState
        var gestureAutoPin: AutomaticBaseline? = nil
    }

    struct Choices {
        let frame: Frame
        let own: FrameControls?
    }

    struct Look {
        let folder: URL
        let snapshot: RollLook
        let frames: [URL: Frame]
    }

    var look: Look?
    var flags: [URL: FrameFlagUpdate] = [:]
    var manual: [URL: Manual] = [:]
    var choices: [URL: Choices] = [:]

    init(look: Look? = nil, flags: [URL: FrameFlagUpdate] = [:], manual: [URL: Manual] = [:],
         choices: [URL: Choices] = [:]) {
        self.look = look
        self.flags = flags
        self.manual = manual
        self.choices = choices
    }

    init(paste states: [PasteUndoState], frames: [Frame], autoPins: [URL: AutomaticBaseline]) {
        for (state, frame) in zip(states, frames) {
            manual[frame.url] = Manual(frame: frame, snapshot: state.edit, gestureAutoPin: autoPins[frame.url])
            choices[frame.url] = Choices(frame: frame, own: state.own)
        }
    }

    var frames: [URL: Frame] {
        flags.mapValues(\.frame).merging(editFrames) { frame, _ in frame }
    }

    var editFrames: [URL: Frame] {
        manual.mapValues(\.frame).merging(choices.mapValues(\.frame)) { frame, _ in frame }
    }

    var revisionFrames: [URL: Frame] {
        frames.merging(look?.frames ?? [:]) { frame, _ in frame }
    }

    var isEmpty: Bool { look == nil && flags.isEmpty && manual.isEmpty && choices.isEmpty }

    func preferring(_ other: Self) -> Self {
        Self(look: other.look ?? look, flags: flags.merging(other.flags) { _, preferred in preferred },
             manual: manual.merging(other.manual) { _, preferred in preferred },
             choices: choices.merging(other.choices) { _, preferred in preferred })
    }

    func matches(_ model: RollModel) -> Bool {
        (look.map { $0.folder == model.roll?.folder && $0.snapshot == model.rollLook } ?? true)
            && flags.values.allSatisfy { model.isFlagged($0.frame) == $0.isOn }
            && manual.values.allSatisfy { (model.manualGestures[$0.frame.url] ?? model.undoState(for: $0.frame)) == $0.snapshot }
            && choices.values.allSatisfy { model.overrides[$0.frame.url] == $0.own }
    }

    @discardableResult
    func write(to model: RollModel, saves: AgentUndoSaves? = nil) -> RollLookResult? {
        let lookSave = look.map { model.writeRollLook($0.snapshot) }
        let edited = editFrames
        if !edited.isEmpty {
            for entry in manual.values {
                _ = model.putBack(entry.snapshot, for: entry.frame, gestureAutoPin: entry.gestureAutoPin)
            }
            var own = model.overrides
            for entry in choices.values { own[entry.frame.url] = entry.own }
            let callbacks = saves.map { saves in edited.mapValues { saves.manualReceipt(for: $0.url) } } ?? [:]
            let scope = AgentChoiceSaves.Scope(frames: Set(edited.keys), callbacks: callbacks)
            let choicesSaved = model.writeOverrides(own, agentSaveScope: scope)
            for frame in edited.values { model.savePasted(frame, choicesSaved: choicesSaved, onSave: callbacks[frame.url]) }
            if let shown = model.shownFrame, edited[shown.url] != nil, !model.hasManualAdjustments(shown) {
                model.isComparingAuto = false
            }
            if model.developPhase == .done { model.developPhase = .idle }
        }
        if !flags.isEmpty {
            model.writeFlags(Array(flags.values), onSave: saves?.flagReceipt(for: Set(flags.keys)))
        }
        return lookSave
    }
}

@MainActor
struct AgentUndoSaves {
    struct Outcome: Sendable {
        var status: String
        var published: AgentValue? = nil

        static let saving = Outcome(status: "saving")
    }

    private struct Event: Sendable {
        let urls: Set<URL>
        let outcome: Outcome
    }

    private let channel = AsyncStream<Event>.makeStream()
    private let values: AgentUndoValues

    init(_ values: AgentUndoValues) { self.values = values }

    func manualReceipt(for url: URL) -> (ManualSaveOutcome) -> Void {
        let continuation = channel.continuation
        return { save in
            let outcome = switch save {
            case .saved(let published): Outcome(status: "saved", published: .bool(published))
            case .failed: Outcome(status: "save_failed", published: .bool(false))
            }
            continuation.yield(Event(urls: [url], outcome: outcome))
        }
    }

    func flagReceipt(for urls: Set<URL>) -> @Sendable (Bool) -> Void {
        let continuation = channel.continuation
        return { saved in
            continuation.yield(Event(urls: urls, outcome: Outcome(status: saved ? "saved" : "save_failed")))
        }
    }

    func outcomes(until deadline: ContinuousClock.Instant) async -> [URL: Outcome] {
        let edited = values.editFrames
        var pending = (values.flags.isEmpty ? 0 : 1) + edited.count
        guard pending > 0 else { return [:] }
        var outcomes = values.flags.mapValues { _ in Outcome.saving }
        for url in edited.keys { outcomes[url] = Outcome(status: "saving", published: .null) }
        let expiry = Task {
            try? await ContinuousClock().sleep(until: deadline)
            channel.continuation.finish()
        }
        defer { expiry.cancel() }
        for await event in channel.stream {
            for url in event.urls {
                var outcome = event.outcome
                if let existing = outcomes[url] {
                    outcome.published = outcome.published ?? existing.published
                    if existing.status == "save_failed" { outcome.status = "save_failed" }
                    if event.outcome.published == nil, existing.published == .null, outcome.status != "save_failed" {
                        outcome.status = "saving"
                    }
                }
                outcomes[url] = outcome
            }
            pending -= 1
            if pending == 0 { break }
        }
        return outcomes
    }
}

@MainActor
final class AgentUndoHistory {
    struct Plan {
        let before: AgentUndoValues
        var after: AgentUndoValues
    }

    typealias DeferredFrameCompletion = @MainActor (_ write: @MainActor () -> Void) -> Void

    @MainActor
    final class Step {
        var change: AgentChange
        var values: Plan
        // The native groups retain their payloads. A discarded group drops out of the run.
        weak var previous: Step?
        let sources: [URL: SourceStamp]
        var consumed = false
        var rebindDeferredCompletion: (@MainActor (Step, RollModel, AgentState) -> Void)?

        init(change: AgentChange, values: Plan, previous: Step?) {
            self.change = change
            self.values = values
            self.previous = previous
            sources = values.after.revisionFrames.compactMapValues { SourceStamp.of($0.url) }
        }
    }

    private static let key = UndoManager.UserInfoKey("camera.argent.agent-edit")
    private var observers: [NSObjectProtocol] = []
    private weak var watchedManager: UndoManager?
    private weak var redoStep: Step?
    private var redoBefore: [URL: String] = [:]
    private var redoLookBefore: String?

    isolated deinit {
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
    }

    static func history(in model: RollModel) -> AgentUndoHistory {
        model.agentEdits.part(AgentUndoHistory.self) { AgentUndoHistory() }
    }

    static func top(in model: RollModel) -> Step? {
        model.manualUndoManager?.undoActionUserInfoValue(forKey: key) as? Step
    }

    static func eligibleManager(in model: RollModel) -> UndoManager? {
        guard let manager = model.manualUndoManager, manager.isUndoRegistrationEnabled,
              manager.groupingLevel == 0, !manager.isRedoing, !manager.isUndoing else { return nil }
        return manager
    }

    static func revisions(of values: AgentUndoValues, in model: RollModel, state: AgentState) -> [URL: String] {
        values.revisionFrames.compactMapValues { state.references.revision(of: $0, in: model) }
    }

    @discardableResult
    static func register(_ change: AgentChange, before: AgentUndoValues, after: AgentUndoValues,
                         previous: Step?, in context: AgentToolContext) -> Step {
        let step = Step(change: change, values: .init(before: before, after: after), previous: previous)
        history(in: context.model).tag(step, in: context.model, state: context.state)
        return step
    }

    static func registerDeferredCompletion(for frame: Frame, step: Step, in context: AgentToolContext,
                                           install: @escaping @MainActor (RollModel, @escaping DeferredFrameCompletion) -> Void) {
        step.rebindDeferredCompletion = { step, model, state in
            if let complete = Self.deferredCompletion(for: frame, step: step, in: model, state: state) {
                install(model, complete)
            }
        }
        step.rebindDeferredCompletion?(step, context.model, context.state)
    }

    private static func deferredCompletion(for frame: Frame, step: Step, in model: RollModel,
                                           state: AgentState) -> DeferredFrameCompletion? {
        let url = frame.url, opening = step.change.openingID
        guard let revisions = step.change.revisions[url] else { return nil }
        var used = false
        return { [weak step, weak model, weak state] write in
            guard !used else { return }
            used = true
            guard let step, let model, let state, !step.consumed,
                  step.change.openingID == opening, state.references.synchronize(with: model) == opening,
                  step.change.revisions[url]?.after == revisions.after,
                  state.references.revision(of: frame, in: model) == revisions.after,
                  let recorded = step.values.after.manual[url]
            else { write(); return }

            write()

            guard let after = state.references.revision(of: frame, in: model), after != revisions.after else { return }
            step.values.after.manual[url] = .init(frame: recorded.frame, snapshot: model.undoState(for: frame),
                                                   gestureAutoPin: recorded.gestureAutoPin)
            step.change.revisions[url] = .init(before: revisions.before, after: after)
            if let index = state.changes.lastIndex(where: { $0.id == step.change.id }) {
                state.changes[index] = step.change
            }
        }
    }

    private func tag(_ step: Step, in model: RollModel, state: AgentState) {
        guard let manager = model.manualUndoManager else { return }
        manager.setActionUserInfoValue(step, forKey: Self.key)
        if watchedManager !== manager { watch(manager, model: model, state: state) }
    }

    private func watch(_ manager: UndoManager, model: RollModel, state: AgentState) {
        let center = NotificationCenter.default
        for observer in observers { center.removeObserver(observer) }
        watchedManager = manager
        observers = [
            center.addObserver(forName: .NSUndoManagerWillRedoChange, object: manager, queue: nil) {
                [weak self, weak model, weak state] _ in
                MainActor.assumeIsolated {
                    guard let self, let model, let state else { return }
                    self.prepareRedo(in: model, state: state)
                }
            },
            center.addObserver(forName: .NSUndoManagerDidRedoChange, object: manager, queue: nil) {
                [weak self, weak model, weak state] _ in
                MainActor.assumeIsolated {
                    guard let self, let model, let state else { return }
                    self.finishRedo(in: model, state: state)
                }
            },
        ]
    }

    private func prepareRedo(in model: RollModel, state: AgentState) {
        redoStep = nil
        redoBefore.removeAll()
        redoLookBefore = nil
        guard let step = model.manualUndoManager?.redoActionUserInfoValue(forKey: Self.key) as? Step,
              step.change.openingID == state.references.synchronize(with: model),
              step.values.before.matches(model),
              step.sources.count == step.values.before.revisionFrames.count,
              step.sources.allSatisfy({ SourceStamp.of($0.key) == $0.value }) else { return }
        redoStep = step
        redoBefore = Self.revisions(of: step.values.before, in: model, state: state)
        if step.change.rollLook != nil { redoLookBefore = state.references.rollLook(in: model).revision }
    }

    private func finishRedo(in model: RollModel, state: AgentState) {
        defer {
            redoStep = nil
            redoBefore.removeAll()
            redoLookBefore = nil
        }
        guard let step = redoStep, Self.top(in: model) === step, !redoBefore.isEmpty || redoLookBefore != nil,
              step.values.after.matches(model),
              step.change.openingID == state.references.synchronize(with: model) else { return }
        let after = Self.revisions(of: step.values.after, in: model, state: state)
        step.change.revisions = Self.revisionPairs(before: redoBefore, after: after)
        if let record = step.change.rollLook, let before = redoLookBefore,
           let after = state.references.rollLook(in: model).revision {
            step.change.rollLook = .init(folder: record.folder, before: record.before,
                                         revisions: .init(before: before, after: after))
        }
        if let index = state.changes.lastIndex(where: { $0.id == step.change.id }) {
            state.changes[index] = step.change
        }
        step.rebindDeferredCompletion?(step, model, state)
    }

    static func revisionPairs(before: [URL: String], after: [URL: String]) -> [URL: AgentChange.Revisions] {
        var pairs: [URL: AgentChange.Revisions] = [:]
        for (url, earlier) in before {
            if let later = after[url] { pairs[url] = AgentChange.Revisions(before: earlier, after: later) }
        }
        return pairs
    }

    struct LookCapture {
        let previous: Step?
        let frames: [URL: Frame]
        let revisions: [URL: String]
    }

    static func captureLook(in context: AgentToolContext) -> LookCapture {
        let previous = top(in: context.model)
        var cursor = previous
        var frames: [URL: Frame] = [:]
        while let step = cursor, step.change.openingID == context.openingID {
            frames.merge(step.values.after.revisionFrames) { frame, _ in frame }
            cursor = step.previous
        }
        let revisions = frames.compactMapValues { context.state.references.revision(of: $0, in: context.model) }
        return LookCapture(previous: previous, frames: frames.filter { revisions[$0.key] != nil }, revisions: revisions)
    }

    static func registerRollLook(_ change: AgentChange, capture: LookCapture, in context: AgentToolContext) -> AgentChange {
        guard let look = change.rollLook else { return change }
        let model = context.model, state = context.state
        let before = AgentUndoValues(look: .init(folder: look.folder, snapshot: look.before, frames: capture.frames))
        let after = AgentUndoValues(look: .init(folder: look.folder, snapshot: model.rollLook, frames: capture.frames))
        var recorded = change
        recorded.revisions = revisionPairs(before: capture.revisions, after: revisions(of: after, in: model, state: state))
        register(recorded, before: before, after: after, previous: capture.previous, in: context)
        return recorded
    }

    static func apply(_ plan: Plan, title: String, saves: AgentUndoSaves,
                      context: AgentToolContext) throws -> (change: AgentChange, rollSave: RollLookResult?) {
        let model = context.model, state = context.state
        let previous = top(in: model)
        let before = revisions(of: plan.before, in: model, state: state)
        let rollBefore = plan.before.look.flatMap { _ in state.references.rollLook(in: model).revision }
        let (step, save) = try AgentEditTransaction(context: context).withUndoGroup {
            let save = plan.after.write(to: model, saves: saves)
            registerNativeUndo(plan, title: title, in: model)
            let after = revisions(of: plan.after, in: model, state: state)
            let changed = plan.after.frames
            let frames = model.roll?.frames.filter { changed[$0.url] != nil }.map(\.url) ?? []
            var change = AgentChange(id: UUID(), connectionID: context.connectionID, openingID: context.openingID,
                                     title: title, frames: frames, revisions: revisionPairs(before: before, after: after))
            if let look = plan.before.look, let rollBefore, let rollAfter = state.references.rollLook(in: model).revision {
                change.rollLook = .init(folder: look.folder, before: look.snapshot,
                                        revisions: .init(before: rollBefore, after: rollAfter))
            }
            let step = Step(change: change, values: plan, previous: previous)
            history(in: model).tag(step, in: model, state: state)
            return (step, save)
        }
        state.changes.append(step.change)
        return (step.change, save)
    }

    static func plan(from newest: Step, includeEarlier: Bool, in model: RollModel,
                     state: AgentState, opening: UUID) throws(AgentCode) -> Plan {
        var previousRevisions: [URL: String] = [:]
        var lookRevision: String?
        var before = AgentUndoValues(), after = AgentUndoValues()
        var cursor: Step? = newest
        while let step = cursor, step.change.openingID == opening {
            let frames = step.values.after.revisionFrames
            guard !step.values.after.isEmpty, frames.count == step.change.revisions.count,
                  frames.allSatisfy({ url, frame in
                      guard let revisions = step.change.revisions[url] else { return false }
                      return revisions.after == (previousRevisions[url] ?? state.references.revision(of: frame, in: model))
                  }) else { break }
            if let look = step.values.after.look {
                guard model.canChangeRollLook(for: look.folder), let revisions = step.change.rollLook?.revisions,
                      revisions.after == (lookRevision ?? state.references.rollLook(in: model).revision) else { break }
                lookRevision = revisions.before
            }
            for (url, revisions) in step.change.revisions { previousRevisions[url] = revisions.before }
            before = before.preferring(step.values.before)
            after = step.values.after.preferring(after)
            cursor = includeEarlier ? step.previous : nil
        }

        guard !before.isEmpty else { throw .undoUnavailable }
        let touched = before.look == nil ? Array(before.frames.values) : model.roll?.frames ?? []
        guard !touched.contains(where: model.agentFrameHasGesture) else { throw .frameBusy }
        guard !model.flagChangesWouldMoveSelection(Array(before.flags.values)) else { throw .selectionWouldMove }
        return Plan(before: before, after: after)
    }

    static func registerNativeUndo(_ values: Plan, title: String, in model: RollModel) {
        guard let manager = model.manualUndoManager else { return }
        let generation = model.manualGeneration
        manager.registerUndo(withTarget: model) { model in
            MainActor.assumeIsolated {
                guard model.manualGeneration == generation, model.canChangeFlags,
                      values.before.look.map({ model.canChangeRollLook(for: $0.folder) }) != false,
                      values.before.flags.values.allSatisfy({ update in
                          model.flagIdentity(update.frame)?.matches(update.identity) == true
                      }) else { return }
                values.before.write(to: model)
                registerNativeUndo(Plan(before: values.after, after: values.before), title: title, in: model)
            }
        }
        if !manager.isUndoing, !manager.isRedoing { manager.setActionName(title) }
    }

    static func agentEditsPlan(in model: RollModel, state: AgentState,
                               stage: AgentStage = AgentCatalogue.activeStage) throws(AgentCode) -> Plan {
        guard stage >= .two, model.agentBusyReason == nil,
              eligibleManager(in: model) != nil, let opening = state.openingID,
              state.references.synchronize(with: model) == opening, let step = top(in: model)
        else { throw .undoUnavailable }
        return try plan(from: step, includeEarlier: true, in: model, state: state, opening: opening)
    }

    static func undoAgentEdits(in model: RollModel, state: AgentState,
                               stage: AgentStage = AgentCatalogue.activeStage) throws(AgentCode) {
        let plan = try agentEditsPlan(in: model, state: state, stage: stage)
        guard let manager = eligibleManager(in: model) else { throw .undoUnavailable }
        let groupsByEvent = manager.groupsByEvent
        manager.groupsByEvent = false
        manager.beginUndoGrouping()
        defer {
            manager.endUndoGrouping()
            manager.groupsByEvent = groupsByEvent
        }
        plan.before.write(to: model)
        registerNativeUndo(Plan(before: plan.after, after: plan.before), title: "Undo Agent Edits", in: model)
    }
}

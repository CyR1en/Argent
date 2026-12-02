import AppKit
import ArgentAgent
import ArgentCore
import ArgentRoll

@MainActor
struct AgentUndoValues {
    struct Manual {
        let frame: Frame
        let snapshot: ManualUndoState
    }

    var flags: [URL: FrameFlagUpdate] = [:]
    var manual: [URL: Manual] = [:]

    var frames: [URL: Frame] {
        flags.mapValues(\.frame).merging(manual.mapValues(\.frame)) { frame, _ in frame }
    }

    func preferring(_ other: Self) -> Self {
        Self(flags: flags.merging(other.flags) { _, preferred in preferred },
             manual: manual.merging(other.manual) { _, preferred in preferred })
    }

    func matches(_ model: RollModel) -> Bool {
        flags.values.allSatisfy { model.isFlagged($0.frame) == $0.isOn }
            && manual.values.allSatisfy { model.undoState(for: $0.frame) == $0.snapshot }
    }

    func write(to model: RollModel, saves: AgentUndoSaves? = nil) {
        for (url, entry) in manual {
            model.applyAgentUndoSnapshot(entry.snapshot, for: entry.frame, onSave: saves?.manualReceipt(for: url))
        }
        if !flags.isEmpty {
            model.writeFlags(Array(flags.values), onSave: saves?.flagReceipt(for: Set(flags.keys)))
        }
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
        var pending = (values.flags.isEmpty ? 0 : 1) + values.manual.count
        guard pending > 0 else { return [:] }
        var outcomes = values.flags.mapValues { _ in Outcome.saving }
        for url in values.manual.keys { outcomes[url] = Outcome(status: "saving", published: .null) }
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
        let after: AgentUndoValues
    }

    @MainActor
    final class Step {
        var change: AgentChange
        let values: Plan
        // The native groups retain their payloads. A discarded group drops out of the run.
        weak var previous: Step?
        let sources: [URL: SourceStamp]
        var consumed = false

        init(change: AgentChange, values: Plan, previous: Step?) {
            self.change = change
            self.values = values
            self.previous = previous
            sources = values.after.frames.compactMapValues { SourceStamp.of($0.url) }
        }
    }

    private static let key = UndoManager.UserInfoKey("camera.argent.agent-edit")
    private var observers: [NSObjectProtocol] = []
    private weak var watchedManager: UndoManager?
    private var redoBefore: [URL: String] = [:]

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
        values.frames.compactMapValues { state.references.revision(of: $0, in: model) }
    }

    func tag(_ step: Step, in model: RollModel, state: AgentState) {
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
        redoBefore.removeAll()
        guard let step = model.manualUndoManager?.redoActionUserInfoValue(forKey: Self.key) as? Step,
              step.change.openingID == state.references.synchronize(with: model),
              step.values.before.matches(model),
              step.sources.count == step.values.before.frames.count,
              step.sources.allSatisfy({ SourceStamp.of($0.key) == $0.value }) else { return }
        redoBefore = Self.revisions(of: step.values.before, in: model, state: state)
    }

    private func finishRedo(in model: RollModel, state: AgentState) {
        defer { redoBefore.removeAll() }
        guard let step = Self.top(in: model), !redoBefore.isEmpty, step.values.after.matches(model),
              step.change.openingID == state.references.synchronize(with: model) else { return }
        let after = Self.revisions(of: step.values.after, in: model, state: state)
        step.change.revisions = Self.revisionPairs(before: redoBefore, after: after)
        if let index = state.changes.lastIndex(where: { $0.id == step.change.id }) {
            state.changes[index] = step.change
        }
    }

    static func revisionPairs(before: [URL: String], after: [URL: String]) -> [URL: AgentChange.Revisions] {
        var pairs: [URL: AgentChange.Revisions] = [:]
        for (url, earlier) in before {
            if let later = after[url] { pairs[url] = AgentChange.Revisions(before: earlier, after: later) }
        }
        return pairs
    }

    static func apply(_ plan: Plan, title: String, saves: AgentUndoSaves,
                      context: AgentToolContext) throws -> AgentChange {
        let model = context.model, state = context.state
        let previous = top(in: model)
        let before = revisions(of: plan.before, in: model, state: state)
        let step = try AgentEditTransaction(context: context).withUndoGroup {
            plan.after.write(to: model, saves: saves)
            registerNativeUndo(plan, title: title, in: model)
            let after = revisions(of: plan.after, in: model, state: state)
            let changed = plan.after.frames
            let frames = model.roll?.frames.filter { changed[$0.url] != nil }.map(\.url) ?? []
            let change = AgentChange(id: UUID(), connectionID: context.connectionID, openingID: context.openingID,
                                     title: title, frames: frames, revisions: revisionPairs(before: before, after: after))
            let step = Step(change: change, values: plan, previous: previous)
            history(in: model).tag(step, in: model, state: state)
            return step
        }
        state.changes.append(step.change)
        return step.change
    }

    static func plan(from newest: Step, includeEarlier: Bool, in model: RollModel,
                     state: AgentState, opening: UUID) throws(AgentCode) -> Plan {
        var previousRevisions: [URL: String] = [:]
        var before = AgentUndoValues(), after = AgentUndoValues()
        var cursor: Step? = newest
        while let step = cursor, step.change.openingID == opening {
            let frames = step.values.after.frames
            guard frames.count == step.change.revisions.count, !frames.isEmpty,
                  frames.allSatisfy({ url, frame in
                      guard let revisions = step.change.revisions[url] else { return false }
                      return revisions.after == (previousRevisions[url] ?? state.references.revision(of: frame, in: model))
                  }) else { break }
            for (url, revisions) in step.change.revisions { previousRevisions[url] = revisions.before }
            before = before.preferring(step.values.before)
            after = step.values.after.preferring(after)
            cursor = includeEarlier ? step.previous : nil
        }

        guard !before.frames.isEmpty else { throw .undoUnavailable }
        guard !before.frames.values.contains(where: model.agentFrameHasGesture) else { throw .frameBusy }
        guard !model.flagChangesWouldMoveSelection(Array(before.flags.values)) else { throw .selectionWouldMove }
        return Plan(before: before, after: after)
    }

    static func registerNativeUndo(_ values: Plan, title: String, in model: RollModel) {
        guard let manager = model.manualUndoManager else { return }
        let generation = model.manualGeneration
        manager.registerUndo(withTarget: model) { model in
            MainActor.assumeIsolated {
                guard model.manualGeneration == generation, model.canChangeFlags,
                      values.before.flags.values.allSatisfy({ update in
                          model.flagIdentity(update.frame)?.matches(update.identity) == true
                      }),
                      !model.flagChangesWouldMoveSelection(Array(values.before.flags.values)) else { return }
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

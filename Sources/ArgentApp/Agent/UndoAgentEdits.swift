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

    func matches(_ model: RollModel, with projection: Self = Self()) -> Bool {
        if let look, look.folder != model.roll?.folder || look.snapshot != (projection.look?.snapshot ?? model.rollLook) {
            return false
        }
        return flags.allSatisfy { url, entry in
            (projection.flags[url]?.isOn ?? model.isFlagged(entry.frame)) == entry.isOn
        } && manual.allSatisfy { url, entry in
            (projection.manual[url]?.snapshot ?? model.manualGestures[url] ?? model.undoState(for: entry.frame)) == entry.snapshot
        } && choices.allSatisfy { url, entry in
            let own = if let projected = projection.choices[url] { projected.own } else { model.overrides[url] }
            return own == entry.own
        }
    }

    func requireRenderableRestore(in model: RollModel) throws(AgentCode) {
        let frames = look == nil ? Array(editFrames.values) : model.roll?.frames ?? []
        guard !frames.isEmpty else { return }
        let stocks = model.installedStocks
        let rollStock = look?.snapshot.stockID.map { id in
            stocks.firstIndex { $0.id == id } ?? model.fallbackRollStockIndex
        } ?? model.stockIndex
        let rollControls = look?.snapshot.controls ?? model.controls
        for frame in frames {
            let url = frame.url
            let own = if let choice = choices[url] { choice.own } else { model.overrides[url] }
            let index = own?.stock.flatMap { id in stocks.firstIndex { $0.id == id } } ?? rollStock
            let controls = own?.applied(to: rollControls) ?? rollControls
            let grain = own?.grain ?? model.output.grain
            let restored = manual[url]?.snapshot
            var edit = restored == nil ? model.manualEdits[url] : restored?.edit
            if restored != nil, var restoredEdit = edit {
                let source = model.manualReadySources[url]
                guard source?.sha256 == restoredEdit.baseline.sourceSHA256, source?.source == SourceStamp.of(url)
                else { throw .undoUnavailable }
                model.fillArrivals(in: &restoredEdit)
                edit = restoredEdit
            }
            let issue = restored == nil ? model.manualErrors[url] : restored?.issue
            if model.adjustmentIssue(for: frame, edit: edit, issue: issue, stockIndex: index,
                                     controls: controls, grain: grain) != nil,
               model.adjustmentIssue(for: frame) == nil {
                throw .undoUnavailable
            }
        }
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
        let stockVersion: Int

        init(change: AgentChange, values: Plan, previous: Step?, stockVersion: Int) {
            self.change = change
            self.values = values
            self.previous = previous
            self.stockVersion = stockVersion
            sources = values.after.revisionFrames.compactMapValues { SourceStamp.of($0.url) }
        }
    }

    @MainActor
    private final class PopoverStep {
        let values: Plan
        let sources: [URL: SourceStamp]
        weak var previous: Step?

        init(values: Plan, previous: Step?) {
            self.values = values
            self.previous = previous
            sources = values.before.revisionFrames.merging(values.after.revisionFrames) { frame, _ in frame }
                .compactMapValues { SourceStamp.of($0.url) }
        }

        func hasSameSources() -> Bool {
            let urls = Set(values.before.revisionFrames.keys).union(values.after.revisionFrames.keys)
            return sources.count == urls.count && sources.allSatisfy { SourceStamp.of($0.key) == $0.value }
        }
    }

    private static let key = UndoManager.UserInfoKey("camera.argent.agent-edit")

    // The tool refreshes a receipt only when native replay starts from a verified
    // position. The popover walks the native stack without consulting this stamp.
    private struct Position {
        let opening: UUID
        let stockVersion: Int
        let lookCount: UInt64
        let counts: [URL: UInt64]
    }

    private struct Replay {
        let step: Step?
        let popover: PopoverStep?
        let position: Position
        let revisions: [URL: String]
        let lookRevision: String?
    }

    private var observers: [NSObjectProtocol] = []
    private weak var watchedManager: UndoManager?
    private var replay: Replay?
    private var position: Position?
    private var trackedFrames: Set<URL> = []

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
        let step = Step(change: change, values: .init(before: before, after: after), previous: previous,
                        stockVersion: context.model.stockVersion)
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
        trackedFrames.formUnion(step.values.after.revisionFrames.keys)
        manager.setActionUserInfoValue(step, forKey: Self.key)
        if watchedManager !== manager { watch(manager, model: model, state: state) }
        observePosition(in: model, state: state)
    }

    private func observePosition(in model: RollModel, state: AgentState) {
        guard let opening = state.references.synchronize(with: model) else {
            position = nil
            return
        }
        let counts = Dictionary(uniqueKeysWithValues: trackedFrames.map { ($0, model.agentEdits.changeCount(for: $0)) })
        position = Position(opening: opening, stockVersion: model.stockVersion, lookCount: model.rollLookChangeCount, counts: counts)
    }

    private func currentPosition(in model: RollModel, state: AgentState) -> Position? {
        guard let position, position.opening == state.references.synchronize(with: model),
              position.stockVersion == model.stockVersion, position.lookCount == model.rollLookChangeCount else { return nil }
        return position
    }

    private func watch(_ manager: UndoManager, model: RollModel, state: AgentState) {
        let center = NotificationCenter.default
        for observer in observers { center.removeObserver(observer) }
        watchedManager = manager
        let notifications: [(Notification.Name, Bool, Bool)] = [
            (.NSUndoManagerWillUndoChange, false, false),
            (.NSUndoManagerDidUndoChange, false, true),
            (.NSUndoManagerWillRedoChange, true, false),
            (.NSUndoManagerDidRedoChange, true, true),
        ]
        observers = notifications.map { name, redo, finished in
            center.addObserver(forName: name, object: manager, queue: nil) { [weak self, weak model, weak state] _ in
                MainActor.assumeIsolated {
                    guard let self, let model, let state else { return }
                    if finished { self.finishReplay(redo: redo, in: model, state: state) }
                    else { self.prepareReplay(redo: redo, in: model, state: state) }
                }
            }
        }
        observers.append(center.addObserver(forName: .NSUndoManagerDidCloseUndoGroup, object: manager, queue: nil) {
            [weak self, weak model, weak state, weak manager] _ in
            MainActor.assumeIsolated {
                guard let self, let model, let state, let manager, manager.groupingLevel == 0,
                      !manager.isUndoing, !manager.isRedoing, manager.canUndo, Self.top(in: model) == nil else { return }
                self.observePosition(in: model, state: state)
            }
        })
    }

    private func prepareReplay(redo: Bool, in model: RollModel, state: AgentState) {
        replay = nil
        let manager = model.manualUndoManager
        let candidate = redo ? manager?.redoActionUserInfoValue(forKey: Self.key)
                             : manager?.undoActionUserInfoValue(forKey: Self.key)
        let step = candidate as? Step, popover = candidate as? PopoverStep
        guard let position = currentPosition(in: model, state: state) else { return }
        let plan = step?.values ?? popover?.values
        let values = redo ? plan?.before : plan?.after
        guard values?.matches(model) != false,
              step.map({ isCurrent($0, opening: position.opening, in: model) }) != false,
              popover?.hasSameSources() != false else { return }
        let frames = values?.revisionFrames
        let revisions = values.map { Self.revisions(of: $0, in: model, state: state) } ?? [:]
        guard frames?.count == revisions.count || frames == nil else { return }
        let current = frames.map { Set($0.keys) } ?? trackedFrames
        for url in current where position.counts[url] != model.agentEdits.changeCount(for: url) {
            // A verified pending operation can advance its exact receipt without a native group.
            guard !redo, let receipt = step?.change.revisions[url], revisions[url] == receipt.after else { return }
        }
        let lookRevision = values?.look.flatMap { _ in state.references.rollLook(in: model).revision }
        guard values?.look == nil || lookRevision != nil else { return }
        replay = Replay(step: step, popover: popover, position: position, revisions: revisions, lookRevision: lookRevision)
    }

    private func finishReplay(redo: Bool, in model: RollModel, state: AgentState) {
        defer { replay = nil }
        position = nil
        guard let replay, replay.position.opening == state.references.synchronize(with: model),
              replay.position.stockVersion == model.stockVersion else { return }
        let step = replay.step, popover = replay.popover
        let plan = step?.values ?? popover?.values
        let values = redo ? plan?.after : plan?.before
        guard values?.matches(model) != false else { return }
        if let step {
            guard Self.top(in: model) === (redo ? step : step.previous),
                  isCurrent(step, opening: replay.position.opening, in: model) else { return }
        }
        if let popover {
            guard popover.hasSameSources() else { return }
            if redo {
                guard model.manualUndoManager?.undoActionUserInfoValue(forKey: Self.key) as? PopoverStep === popover else { return }
            } else {
                guard Self.top(in: model) === popover.previous else { return }
            }
        }
        observePosition(in: model, state: state)
        guard redo, let step, let values else { return }
        let revisions = Self.revisions(of: values, in: model, state: state)
        let lookRevision = values.look.flatMap { _ in state.references.rollLook(in: model).revision }
        guard revisions.count == replay.revisions.count, values.look == nil || lookRevision != nil else { return }
        step.change.revisions = Self.revisionPairs(before: replay.revisions, after: revisions)
        if let record = step.change.rollLook, let before = replay.lookRevision, let after = lookRevision {
            step.change.rollLook = .init(folder: record.folder, before: record.before,
                                         revisions: .init(before: before, after: after))
        }
        if let index = state.changes.lastIndex(where: { $0.id == step.change.id }) {
            state.changes[index] = step.change
        }
        step.rebindDeferredCompletion?(step, model, state)
    }

    private func isCurrent(_ step: Step, opening: UUID, in model: RollModel) -> Bool {
        step.change.openingID == opening && step.stockVersion == model.stockVersion && Self.sameSources(step)
    }

    private static func sameSources(_ step: Step) -> Bool {
        step.sources.count == step.values.after.revisionFrames.count &&
            step.sources.allSatisfy { SourceStamp.of($0.key) == $0.value }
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
            let step = Step(change: change, values: plan, previous: previous, stockVersion: model.stockVersion)
            history(in: model).tag(step, in: model, state: state)
            return (step, save)
        }
        state.changes.append(step.change)
        return (step.change, save)
    }

    static func plan(from newest: Step, includeEarlier: Bool, in model: RollModel,
                     state: AgentState, opening: UUID) throws(AgentCode) -> Plan {
        var before = AgentUndoValues(), after = AgentUndoValues()
        if includeEarlier {
            var cursor: Step? = newest
            while let step = cursor {
                let values = step.values.after
                guard step.change.openingID == opening, sameSources(step), values.matches(model, with: before),
                      values.look.map({ model.canChangeRollLook(for: $0.folder) }) != false else { break }
                before = before.preferring(step.values.before)
                after = values.preferring(after)
                cursor = step.previous
            }
        } else {
            let values = newest.values.after
            let revisions = newest.change.revisions
            guard newest.change.openingID == opening, values.revisionFrames.count == revisions.count,
                  values.revisionFrames.allSatisfy({ url, frame in
                      guard let expected = revisions[url]?.after else { return false }
                      return state.references.revision(of: frame, in: model) == expected
                  }) else { throw .undoUnavailable }
            if let look = values.look {
                guard model.canChangeRollLook(for: look.folder), let expected = newest.change.rollLook?.revisions.after,
                      state.references.rollLook(in: model).revision == expected else { throw .undoUnavailable }
            }
            before = newest.values.before
            after = values
        }

        guard !before.isEmpty else { throw .undoUnavailable }
        let touched = before.look == nil ? Array(before.frames.values) : model.roll?.frames ?? []
        guard !touched.contains(where: model.agentFrameHasGesture) else { throw .frameBusy }
        guard !model.flagChangesWouldMoveSelection(Array(before.flags.values)) else { throw .selectionWouldMove }
        return Plan(before: before, after: after)
    }

    private static func registerNativeUndo(_ values: Plan, title: String, in model: RollModel) {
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

    static func undoableAgentEditIDs(in model: RollModel, state: AgentState,
                                     stage: AgentStage = AgentCatalogue.activeStage) -> Set<UUID> {
        guard stage >= .two, model.agentBusyReason == nil,
              eligibleManager(in: model) != nil, let opening = state.openingID,
              state.references.synchronize(with: model) == opening, let newest = top(in: model),
              (try? plan(from: newest, includeEarlier: true, in: model, state: state, opening: opening)) != nil
        else { return [] }
        var before = AgentUndoValues(), ids: Set<UUID> = []
        var cursor: Step? = newest
        while let step = cursor {
            let values = step.values.after
            guard step.change.openingID == opening, sameSources(step), values.matches(model, with: before),
                  values.look.map({ model.canChangeRollLook(for: $0.folder) }) != false else { break }
            before = before.preferring(step.values.before)
            ids.insert(step.change.id)
            cursor = step.previous
        }
        return ids
    }

    static func undoAgentEdits(in model: RollModel, state: AgentState,
                               stage: AgentStage = AgentCatalogue.activeStage) throws(AgentCode) {
        let plan = try agentEditsPlan(in: model, state: state, stage: stage)
        guard let manager = eligibleManager(in: model) else { throw .undoUnavailable }
        let previous = top(in: model)
        let groupsByEvent = manager.groupsByEvent
        manager.groupsByEvent = false
        manager.beginUndoGrouping()
        defer {
            manager.endUndoGrouping()
            manager.groupsByEvent = groupsByEvent
        }
        plan.before.write(to: model)
        let replay = PopoverStep(values: Plan(before: plan.after, after: plan.before), previous: previous)
        registerNativeUndo(replay.values, title: "Reverting Agent Edits", in: model)
        manager.setActionUserInfoValue(replay, forKey: key)
        history(in: model).observePosition(in: model, state: state)
    }
}

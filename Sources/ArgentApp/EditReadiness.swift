import ArgentCore
import ArgentRoll
import Foundation
import Observation
import os
import QuartzCore

/// Has masks and Remove ready before the Adjust panel is seen, and lets them go when the memory is wanted elsewhere. What is held
/// and when is `plan`, a function of its inputs alone; the rest of the type reads those inputs from the model and does what the
/// plan says, off the main actor and behind everything a person is looking at.
@MainActor
final class EditReadiness {
    enum Remove: Int, Comparable, Sendable {
        case off, loaded, compiled
        static func < (a: Remove, b: Remove) -> Bool { a.rawValue < b.rawValue }
    }

    struct Plan: Equatable, Sendable {
        var masks = false
        var remove = Remove.off
        var readiesFrame = false

        static let nothing = Plan()
    }

    struct Times: Equatable, Sendable {
        /// How long a frame is looked at before work is done for it alone, so stepping through a roll does none.
        var frameSettle: TimeInterval = 0.5
        /// How long the previews and Auto have finished nothing new before their work counts as done.
        var quiet: TimeInterval = 1
        /// How long all of it stays after the panel was last shown or a frame last opened.
        var stay: TimeInterval = 300
        /// How long the Mac has had memory again before any of it is taken back.
        var pressureRest: TimeInterval = 120
    }

    struct Inputs: Equatable, Sendable {
        var memory: UInt64 = 0
        var isRollOpen = false
        /// Auto has measured the roll and the previews asked for so far are made.
        var isSettled = false
        var hasMaskModels = false
        var hasRemoveModel = false
        var isFrameOpen = false
        /// The frame's own picture is on screen, in the lens settings it has now.
        var isPictureUp = false
        var frameAge: TimeInterval = 0
        var isPanelShown = false
        /// The panel was left shown, so it comes with the next frame that opens.
        var remembersPanel = false
        /// A develop is running or about to, or the app is quitting.
        var isStopped = false
        var isPressed = false
        var sincePressure: TimeInterval?
        /// Since the panel was last shown, a frame last opened or the roll was read; nil once all was let go, until one of them
        /// happens again.
        var sinceWanted: TimeInterval?
    }

    /// 16 GB Macs report exactly this.
    nonisolated static let leastMemory: UInt64 = 16 << 30

    nonisolated static func plan(_ i: Inputs, holding: Plan, times: Times = Times()) -> Plan {
        guard i.memory >= leastMemory, i.isRollOpen, !i.isStopped, !i.isPressed,
              i.sincePressure.map({ $0 >= times.pressureRest }) ?? true,
              i.isPanelShown || i.sinceWanted.map({ $0 < times.stay }) == true else { return .nothing }
        let mayBegin = i.isSettled && (!i.isFrameOpen || (i.isPictureUp && i.frameAge >= times.frameSettle))
        var plan = Plan()
        plan.masks = i.hasMaskModels && (holding.masks || mayBegin)
        if i.hasRemoveModel {
            // A size takes seconds to compile, and with the panel left shown a frame and the panel arrive together.
            let wanted: Remove = i.isFrameOpen || i.remembersPanel ? .compiled : .loaded
            plan.remove = mayBegin ? max(holding.remove, wanted) : holding.remove
        }
        plan.readiesFrame = i.isFrameOpen && mayBegin && (i.hasMaskModels || i.hasRemoveModel)
        return plan
    }

    /// When time alone may change the plan, from now.
    nonisolated static func nextLook(_ i: Inputs, times: Times = Times()) -> TimeInterval? {
        guard i.memory >= leastMemory, i.isRollOpen, !i.isStopped, !i.isPressed else { return nil }
        if let since = i.sincePressure, since < times.pressureRest { return times.pressureRest - since }
        var waits: [TimeInterval] = []
        if i.isFrameOpen, i.frameAge < times.frameSettle { waits.append(times.frameSettle - i.frameAge) }
        if !i.isPanelShown, let since = i.sinceWanted, since < times.stay { waits.append(times.stay - since) }
        return waits.min()
    }

    struct Target: Equatable, Sendable {
        let frame: Frame
        let source: SourceStamp?
        let lens: LensSettings
        let opening: UUID

        func isSameRaw(as other: Target?) -> Bool {
            frame.url == other?.frame.url && source == other?.source && opening == other?.opening
        }

        static func == (a: Target, b: Target) -> Bool { a.isSameRaw(as: b) && a.lens == b.lens }
    }

    struct Versions: Equatable {
        var masks: Int
        var remove: Int
    }

    private struct Seen {
        var opening: UUID?
        var isBalanced: Bool
        var target: Target?
        var isPictureUp: Bool
        var isPanelShown: Bool
        var remembersPanel: Bool
        var isStopped: Bool
        var versions: Versions
        var losesMasks: Bool
        var losesRemove: Bool

        @MainActor init(_ model: RollModel) {
            opening = model.roll == nil || model.films == nil ? nil : model.manualGeneration
            isBalanced = model.isBalanced
            let frame = model.shownFrame, lens = frame.map(model.lensSettings(for:)) ?? .default
            target = opening.flatMap { opening in
                frame.map { Target(frame: $0, source: model.sourceStamp(for: $0), lens: lens, opening: opening) }
            }
            isPictureUp = frame.flatMap { model.maskEditor.pictureLens(on: $0) }?.settings == lens
            isPanelShown = model.adjustInspectorFrame != nil
            remembersPanel = model.isAdjustmentsShown
            isStopped = model.isDeveloping || model.isQuitting
            versions = Versions(masks: model.smartMasks.modelsVersion, remove: model.removalRuns.modelsVersion)
            losesMasks = model.isRemovingMaskModels
            losesRemove = model.isRemovingRemoveModel
        }
    }

    var times = Times()
    var memory = ProcessInfo.processInfo.physicalMemory
    private(set) var held = Plan.nothing
    #if DEBUG
    private(set) var seenLast = Inputs()
    #endif

    private weak var model: RollModel?
    private let clock = ContinuousClock()
    private let began = ContinuousClock().now

    private var opening: UUID?
    private var quietFor: UUID?
    private var target: Target?
    private var targetSince: TimeInterval = 0
    private var readied: Target?
    private var wasPanelShown = false
    private var wantedAt: TimeInterval?
    private var isPressed = false
    private var pressureEnded: TimeInterval?
    private var installed: (versions: Versions, masks: Bool, remove: Bool)?
    private var inspecting: Versions?

    private var settling: Task<Void, Never>?
    private var inspection: Task<Void, Never>?
    private var timer: Task<Void, Never>?
    private var maskWork: Task<Void, Never>?
    private var engineWork: Task<Void, Never>?
    private var frameWork: Task<Void, Never>?
    private var maskHold: MaskInference?
    private var pressure: (any DispatchSourceMemoryPressure)?

    isolated deinit {
        for task in [settling, inspection, timer, maskWork, engineWork, frameWork] { task?.cancel() }
        pressure?.cancel()
    }

    private var now: TimeInterval { (clock.now - began).seconds }

    func start(for model: RollModel) {
        guard self.model == nil, memory >= Self.leastMemory else { return }
        self.model = model
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.normal, .warning, .critical], queue: .main)
        source.setEventHandler { [weak self, weak source] in
            MainActor.assumeIsolated {
                guard let source else { return }
                self?.pressureChanged(isHigh: !source.data.isDisjoint(with: [.warning, .critical]))
            }
        }
        source.activate()
        pressure = source
        follow()
    }

    /// Looks once with observation, and again a turn after anything it read changes, as `RollModel.followMenuState` does.
    private func follow() {
        look { model in
            withObservationTracking { Seen(model) } onChange: { [weak self] in
                Task { @MainActor [weak self] in self?.follow() }
            }
        }
    }

    func refresh() { look { Seen($0) } }

    private func look(_ see: (RollModel) -> Seen) {
        guard let model else { return }
        #if DEBUG
        let start = clock.now, before = (target, wasPanelShown, held)
        defer {
            ReadyProbe.tookOnMain(clock.now - start, for: target != before.0 ? .frame : wasPanelShown != before.1 ? .panel
                : held != before.2 ? .holding : .other)
        }
        #endif
        look(at: see(model))
    }

    func pressureChanged(isHigh: Bool) {
        if isPressed, !isHigh { pressureEnded = now }
        isPressed = isHigh
        refresh()
        // What a tab or an idle time still holds goes too: it was not held here, and it is the same memory.
        guard isHigh, let model else { return }
        model.smartMasks.inference?.unloadForMemory()
        model.removalRuns.steps?.unloadForMemory()
    }

    /// Everything held goes now, and comes back only when the panel is shown or a frame opens. What had begun is cancelled, and
    /// gives back what it made when it ends.
    func letGo() {
        wantedAt = nil
        quietFor = nil
        settling?.cancel()
        settling = nil
        apply(.nothing)
    }

    /// The engine that was warm is gone with its queue.
    func engineForgotten() {
        engineWork?.cancel()
        held.remove = .off
        readied = nil
        refresh()
    }

    /// Something the frame's work leaves out until it is known has become known.
    func readyFrameAgain() {
        readied = nil
        refresh()
    }

    private func look(at seen: Seen) {
        let now = now
        if seen.opening != opening {
            opening = seen.opening
            wantedAt = seen.opening == nil ? nil : now
            settling?.cancel()
            settling = nil
        }
        if seen.target != target {
            if let next = seen.target, !next.isSameRaw(as: target) { wantedAt = now }
            frameChanged(to: seen.target)
            target = seen.target
            targetSince = now
        }
        if seen.isPanelShown || wasPanelShown { wantedAt = now }
        #if DEBUG
        if wasPanelShown, !seen.isPanelShown { ReadyProbe.drop([.panel]) }
        #endif
        wasPanelShown = seen.isPanelShown
        if seen.isStopped || isPressed {
            wantedAt = nil
            quietFor = nil
        }
        if installed?.versions != seen.versions { inspect(seen.versions) }
        if seen.isBalanced, !seen.isStopped, let opening, quietFor != opening, settling == nil { settle(opening) }

        let known = installed.flatMap { $0.versions == seen.versions ? $0 : nil }
        let inputs = Inputs(memory: memory, isRollOpen: seen.opening != nil, isSettled: seen.isBalanced && quietFor != nil && quietFor == opening,
                            hasMaskModels: known?.masks == true && !seen.losesMasks, hasRemoveModel: known?.remove == true && !seen.losesRemove,
                            isFrameOpen: seen.target != nil, isPictureUp: seen.isPictureUp, frameAge: now - targetSince,
                            isPanelShown: seen.isPanelShown, remembersPanel: seen.remembersPanel, isStopped: seen.isStopped,
                            isPressed: isPressed, sincePressure: pressureEnded.map { now - $0 }, sinceWanted: wantedAt.map { now - $0 })
        #if DEBUG
        seenLast = inputs
        #endif
        apply(Self.plan(inputs, holding: held, times: times))
        timer?.cancel()
        timer = Self.nextLook(inputs, times: times).map { wait in
            Task { [weak self] in
                guard (try? await Task.sleep(for: .seconds(wait + 0.001))) != nil else { return }
                self?.refresh()
            }
        }
    }

    private func frameChanged(to next: Target?) {
        frameWork?.cancel()
        #if DEBUG
        // Closed, the same frame may open again, and what was noted of it then is no part of that.
        ReadyProbe.drop(next == nil ? [.picture, .frame, .panel] : [.picture])
        if let next { ReadyProbe.note(.frame, on: next.frame.url) }
        #endif
        readied = nil
    }

    private func apply(_ plan: Plan) {
        if plan.masks != held.masks { if plan.masks { holdMasks() } else { releaseMasks() } }
        if plan.remove != held.remove { if plan.remove > .off { holdRemove(plan.remove) } else { releaseRemove() } }
        // Readied while there was no Remove, the frame has nothing of it ready.
        if plan.remove > .off, held.remove == .off { readied = nil }
        if plan == .nothing {
            frameWork?.cancel()
            readied = nil
        } else if plan.readiesFrame, let target, readied != target {
            ready(target, plan)
        }
        held = plan
    }

    /// Held, the closing of a Masks tab unloads nothing.
    private func holdMasks() {
        guard let model, let films = model.films, let inference = model.smartMasks.queue else { return }
        maskHold = inference
        inference.holdAhead()
        let previous = maskWork
        maskWork = Task.detached(priority: .utility) {
            await previous?.value
            guard !Task.isCancelled else { return }
            await inference.warm()
            // Cancelled, it was let go while it loaded, and what it loaded since is held by nothing.
            guard !Task.isCancelled else { return inference.cool() }
            #if DEBUG
            ReadyProbe.note(.masks)
            #endif
            await films.prepareMaskKernels()
            #if DEBUG
            ReadyProbe.note(.kernels)
            #endif
        }
    }

    private func releaseMasks() {
        #if DEBUG
        ReadyProbe.drop([.masks])
        #endif
        maskWork?.cancel()
        maskHold?.releaseAhead()
        maskHold = nil
    }

    private func holdRemove(_ level: Remove) {
        guard let steps = model?.removalRuns.work else { return }
        let previous = engineWork, pass = steps.warmPass
        engineWork = Task.detached(priority: .utility) {
            await previous?.value
            guard !Task.isCancelled else { return }
            await steps.warmModels(compiles: level == .compiled, pass: pass)
        }
        #if DEBUG
        ReadyProbe.watch(steps, compiles: level == .compiled)
        #endif
    }

    private func releaseRemove() {
        #if DEBUG
        ReadyProbe.unwatch()
        #endif
        engineWork?.cancel()
        // The frame's work warms the engine too. What is left of the plan readies the frame again without it.
        frameWork?.cancel()
        readied = nil
        model?.removalRuns.steps?.cool()
    }

    private func ready(_ target: Target, _ plan: Plan) {
        guard let model, let films = model.films else { return }
        readied = target
        frameWork?.cancel()
        let inference = plan.masks ? model.smartMasks.queue : nil, steps = plan.remove > .off ? model.removalRuns.work : nil
        let previous = frameWork, pass = steps?.warmPass ?? 0
        frameWork = Task.detached(priority: .utility) {
            // A tab opened by hand finds the refined decode, and has no use for a mask picture made from the one before it.
            guard await films.refinementsSettled() else { return }
            // Last in the previews' queues, behind the sheet, the filmstrip and Auto. The ask that follows finds it made.
            let picture = await films.maskInputPicture(target.frame, lens: target.lens, priority: .veryLow, ahead: true)
            guard !Task.isCancelled else { return }
            if picture != nil {
                inference?.readyPicture(target.frame, lens: target.lens)
                #if DEBUG
                ReadyProbe.note(.picture, on: target.frame.url)
                #endif
            }
            guard let steps else { return }
            await previous?.value
            guard !Task.isCancelled else { return }
            await steps.warm(for: target.frame, lens: target.lens, pass: pass)
        }
    }

    /// Nothing tells when the sheet has all it asked for, so it is when the previews have made nothing for a while.
    private func settle(_ opening: UUID) {
        guard let films = model?.films else { return }
        let quiet = times.quiet
        settling = Task { [weak self] in
            var last = films.workDone
            while true {
                guard (try? await Task.sleep(for: .seconds(quiet))) != nil else { return }
                let done = films.workDone
                if done == last { break }
                last = done
            }
            guard let self, self.opening == opening else { return }
            settling = nil
            quietFor = opening
            refresh()
        }
    }

    /// Reads folders and manifests, so away from the main actor. Until it answers, nothing is installed.
    private func inspect(_ versions: Versions) {
        guard let model, inspecting != versions else { return }
        inspecting = versions
        inspection?.cancel()
        let engine = model.smartMasks.queue?.engine, folders = model.removeModelFolders
        let masks = model.maskModelsInstallStateOverride?().isInstalled, remove = model.removeModelInstallStateOverride?().isInstalled
        inspection = Task { [weak self] in
            let found = await Task.detached(priority: .utility) {
                (masks: masks ?? (engine?.availability(of: .sky).isAvailable == true && engine?.availability(of: .subject).isAvailable == true),
                 remove: remove ?? (folders.model != nil))
            }.value
            guard let self, !Task.isCancelled else { return }
            inspecting = nil
            installed = (versions, found.masks, found.remove)
            refresh()
        }
    }
}

private extension FilmPreviews {
    var workDone: [Int] { [decodeCount, diskHitCount, renderedCacheCount, renderedCacheBytes] }

    /// Whether the picture in the frame view is as sharp as it gets: `refineFrame` makes it again from the full-size RAW a moment
    /// after it is first shown, where the decoder and the size have it do so.
    func refinementsSettled() async -> Bool {
        guard refinesFrameDecodes else { return !Task.isCancelled }
        var wait = Self.refineSettle * 1.5
        for _ in 0..<200 {
            guard (try? await Task.sleep(for: wait)) != nil else { return false }
            let counts = refinementCounts
            if counts.started <= counts.installed + counts.dropped { break }
            wait = .milliseconds(100)
        }
        return !Task.isCancelled
    }
}

#if DEBUG
/// Since when each part has been ready, for `ready-measure`.
enum ReadyProbe {
    enum Part: String, CaseIterable, Sendable {
        case frame, panel, picture, masks, kernels, snap, engine, size
    }

    /// What a look on the main actor was for.
    enum Look: String, CaseIterable, Sendable { case frame, panel, holding, other }

    struct Marks: Sendable {
        var times: [Part: (frame: URL?, time: CFTimeInterval)] = [:]
        var looks: [Look: (count: Int, longest: Duration)] = [:]
        var watching = UUID()
    }

    private static let state = OSAllocatedUnfairLock(initialState: Marks())

    static var marks: Marks { state.withLock { $0 } }

    static func note(_ part: Part, on frame: URL? = nil, at time: CFTimeInterval = CACurrentMediaTime()) {
        state.withLock {
            if part != .panel, let had = $0.times[part], had.frame == frame { return }
            $0.times[part] = (frame, time)
        }
    }

    static func drop(_ parts: [Part]) { state.withLock { for part in parts { $0.times[part] = nil } } }

    static func tookOnMain(_ time: Duration, for look: Look) {
        state.withLock {
            let had = $0.looks[look] ?? (0, .zero)
            $0.looks[look] = (had.count + 1, max(had.longest, time))
        }
    }

    /// The engine tells its state and not its size, so the size is ready from when the state last became ready to stay.
    static func watch(_ steps: any RemovalSteps, compiles: Bool) {
        let id = UUID()
        state.withLock { $0.watching = id }
        Task.detached(priority: .utility) {
            var since: CFTimeInterval?
            let asked = CACurrentMediaTime()
            while CACurrentMediaTime() - asked < 120, state.withLock({ $0.watching == id }) {
                let now = CACurrentMediaTime()
                if steps.engineState == .ready {
                    since = since ?? now
                    note(.engine, at: now)
                    if now - since! > 1.5 {
                        if compiles { note(.size, at: since!) }
                        return
                    }
                } else {
                    since = nil
                }
                try? await Task.sleep(for: .milliseconds(10))
            }
        }
    }

    static func unwatch() { state.withLock { $0.watching = UUID(); $0.times[.engine] = nil; $0.times[.size] = nil } }
}

extension EditReadiness {
    /// Waits until everything the plan holds is ready, then says when each part was, against when the panel was shown.
    static func measured(_ model: RollModel, frame: Frame, uses: Bool) async -> String {
        let asked = CACurrentMediaTime()
        func wanted() -> [ReadyProbe.Part] {
            let held = model.readiness.held
            var parts: [ReadyProbe.Part] = held.readiesFrame ? [.picture] : []
            if held.masks { parts += [.masks, .kernels] }
            if held.remove > .off { parts.append(.engine) }
            if held.remove > .off, held.readiesFrame, (model.removalRuns.steps as? LiveRemovalSteps)?.hasSnapAnswered == true { parts.append(.snap) }
            if held.remove == .compiled { parts.append(.size) }
            return parts
        }
        while CACurrentMediaTime() - asked < 60, model.shownFrame?.url == frame.url {
            let times = ReadyProbe.marks.times, parts = wanted()
            if !parts.isEmpty, model.readiness.held.readiesFrame, parts.allSatisfy({ times[$0] != nil }) { break }
            try? await Task.sleep(for: .milliseconds(50))
        }
        let marks = ReadyProbe.marks, held = model.readiness.held, seen = model.readiness.seenLast
        guard model.shownFrame?.url == frame.url else {
            return "\(frame.name) was closed after \(Int((CACurrentMediaTime() - asked) * 1000)) ms, noted \(marks.times.keys.map(\.rawValue).sorted()), held \(held), seen \(seen)"
        }
        let panel = marks.times[.panel].flatMap { $0.frame == frame.url ? $0.time : nil }
        guard let zero = panel ?? marks.times[.frame]?.time else { return "nothing noted: is the Mac under 16 GB?" }
        func ms(_ time: CFTimeInterval?) -> String { time.map { String(format: "%+.0f", ($0 - zero) * 1000) } ?? "not ready" }
        func at(_ part: ReadyProbe.Part) -> CFTimeInterval? {
            marks.times[part].flatMap { $0.frame == nil || $0.frame == frame.url ? $0.time : nil }
        }
        let films = at(.frame).map { opened in FrameShowProbe.shown.filter { $0.frame == frame.url && $0.time >= opened - 1 } } ?? []
        let parts = ReadyProbe.Part.allCases.filter { $0 != .panel && $0 != .frame }.map { "\($0.rawValue) \(ms(at($0)))" }
        let missing = wanted().filter { at($0) == nil }.map(\.rawValue), last = wanted().compactMap(at).max()
        var line = "\(frame.name): ms from \(panel == nil ? "the frame's opening, the panel is not shown" : "the panel's showing"): "
            + "frame \(ms(at(.frame))), film \(ms(films.first?.time)), refined \(ms(films.first { $0.refined }?.time)), " + parts.joined(separator: ", ")
            + (held == .nothing ? " | NOTHING HELD: \(seen)" : missing.isEmpty && held.readiesFrame ? " | all ready \(ms(last))"
                : " | NOT READY: \(missing.joined(separator: ", ")), \(seen)")
            + " | holding masks \(held.masks), remove \(held.remove), frame \(held.readiesFrame)"
            + " | main actor, longest look for " + ReadyProbe.Look.allCases.compactMap { look in
                marks.looks[look].map { String(format: "%@ %.3f ms of %d", look.rawValue, $0.longest.milliseconds, $0.count) }
            }.joined(separator: ", ")
            + " | footprint \(DevelopBudget.footprint() >> 20) MB"
        if uses { line += " | " + (await used(model, frame: frame)) }
        return line
    }

    /// What the first use of each part costs now. Reads only: no mask and no removal is made.
    private static func used(_ model: RollModel, frame: Frame) async -> String {
        guard let films = model.films, let steps = model.removalRuns.work else { return "no stock" }
        let lens = model.lensSettings(for: frame)
        func time(_ name: String, _ body: () async throws -> Bool) async -> String {
            let start = CACurrentMediaTime()
            let done = (try? await body()) ?? false
            return done ? String(format: "%@ %.0f", name, (CACurrentMediaTime() - start) * 1000) : "\(name) failed"
        }
        var parts = [await time("picture") { await films.maskInputPicture(frame, lens: lens) != nil }]
        if let stamp = SourceStamp.of(frame.url), let picture = await films.maskInputPicture(frame, lens: lens), SourceStamp.of(frame.url) == stamp {
            let width = picture.source.pictureWidth, height = picture.source.pictureHeight, side = min(512, width, height)
            parts.append(await time("crop") {
                let box = try RemovalPatch.Box(x: (width - side) / 2, y: (height - side) / 2, width: side, height: side)
                _ = try await steps.crop(frame, matching: stamp, lens: lens, box: box)
                return true
            })
        }
        if model.remove.selection.snap == .ready {
            parts.append(await time("snap") {
                _ = try await steps.snap(.point(x: 0.5, y: 0.5), excluded: [], on: frame, lens: lens)
                return true
            })
        }
        return "first use ms: " + parts.joined(separator: ", ")
    }
}
#endif

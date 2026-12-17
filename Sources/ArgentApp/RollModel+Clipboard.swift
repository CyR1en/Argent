import ArgentCore
import ArgentRoll
import Foundation

struct AdjustmentParts: OptionSet, Hashable, Sendable {
    let rawValue: Int
    init(rawValue: Int) { self.rawValue = rawValue }

    static let light = AdjustmentParts(rawValue: 1 << 0)
    static let presence = AdjustmentParts(rawValue: 1 << 4)
    static let curve = AdjustmentParts(rawValue: 1 << 1)
    static let masks = AdjustmentParts(rawValue: 1 << 2)
    static let frameControls = AdjustmentParts(rawValue: 1 << 3)

    static let lens = AdjustmentParts(rawValue: 1 << 5)

    static let film = AdjustmentParts(rawValue: 1 << 6)

    static let stock = AdjustmentParts(rawValue: 1 << 7)
    static let filmSettings = AdjustmentParts(rawValue: 1 << 8)
    static let balance = AdjustmentParts(rawValue: 1 << 9)
    static let geometry = AdjustmentParts(rawValue: 1 << 10)

    static let all: AdjustmentParts = [.light, .balance, .presence, .curve, .masks, .lens, .geometry, .frameControls, .film]
    static let each: [AdjustmentParts] = [.light, .balance, .presence, .curve, .masks, .lens, .geometry, .frameControls, .film]

    private static let valueParts: [(part: AdjustmentParts, values: ManualAdjustments.Parts)] =
        [(.light, .light), (.balance, .balance), (.presence, .presence), (.curve, .curves), (.lens, .lens), (.geometry, .geometry)]

    var values: ManualAdjustments.Parts {
        Self.valueParts.filter { contains($0.part) }.reduce([]) { $0.union($1.values) }
    }

    init(holding held: ManualAdjustments.Parts) {
        self = Self.valueParts.filter { held.contains($0.values) }.reduce([]) { $0.union($1.part) }
    }

    var title: String {
        switch self {
        case .light: "Light"
        case .balance: "Balance"
        case .presence: "Presence"
        case .curve: "Curve"
        case .masks: "Masks"
        case .lens: "Lens"
        case .geometry: "Crop & Transform"
        case .frameControls: "Rated At and Lab Balance"
        case .film: "Film Stock, Grain and Halation"
        default: "Adjustments"
        }
    }

    var name: String {
        switch self {
        case .light: "light"
        case .balance: "balance"
        case .presence: "presence"
        case .curve: "curve"
        case .masks: "masks"
        case .lens: "lens"
        case .geometry: "geometry"
        case .frameControls: "frameControls"
        case .film: "film"
        default: "all"
        }
    }
}

struct AdjustmentsClipboard: Equatable {
    var source: URL
    var sourceName: String
    var origin: AutomaticBaseline.Origin
    var adjustments: ManualAdjustments
    var maskNotes: MaskNotes
    var frameControls: FrameControls

    var parts: AdjustmentParts {
        var parts = AdjustmentParts(holding: adjustments.heldParts)
        if origin == .original { parts.insert(.light) }
        if !adjustments.masks.isEmpty { parts.insert(.masks) }
        if frameControls.ratedAt != nil || frameControls.labBalance != nil { parts.insert(.frameControls) }
        if frameControls.stock != nil || frameControls.grain != nil || frameControls.halation != nil
            || frameControls.monochromeFilter != nil || frameControls.paperGrade != nil { parts.insert(.film) }
        return parts
    }

    func carried(_ parts: AdjustmentParts) -> AdjustmentParts {
        parts == .all ? .all : self.parts.intersection(parts)
    }
}

struct ClipboardNotice: Equatable {
    struct Detail: Equatable {
        var title: String
        var secondaryLines: [String] = []

        var plainText: String { ([title] + secondaryLines).joined(separator: " — ") }
    }

    enum Kind: Equatable {
        case copied
        case pasting(done: Int, of: Int)
        case pasted(frames: Int, skipped: Int)
        case failed
        case working
        case done(symbol: String)
    }

    var kind: Kind
    var text: String
    var details: [String] = []
    var detailEntries: [Detail] = []
    var plainDetails: [String] { details + detailEntries.map(\.plainText) }
    var detailsHeading: String?
    var detailsTitle: String {
        detailsHeading ?? (plainDetails.count == 1 ? "1 frame left as it was" : "\(plainDetails.count) frames left as they were")
    }
    var detailsHint: String?
    var detailsHelp: String {
        if let detailsHint { return detailsHint }
        guard detailsHeading != nil || !detailEntries.isEmpty else { return "The frames left out, and why" }
        return details.isEmpty ? "The files left behind, and why" : "The frames and files left behind, and why"
    }
    var offersUndo = false

    var dismissalDelay: Duration {
        offersUndo || !plainDetails.isEmpty ? .seconds(6) : .seconds(3)
    }
}

enum ClipboardKeys {
    static let copy = KeyChord("c", [.option, .command])
    static let paste = KeyChord("v", [.option, .command])
    static let pasteToShown = KeyChord("v", [.option, .shift, .command])
}

extension RollModel {
    func canCopyAdjustments(from frame: Frame) -> Bool {
        !isScanning && !isQuitting && (hasManualAdjustments(frame) || frameControls(frame).hasCopyableControls)
    }

    func copyAdjustments(from frame: Frame) {
        guard canCopyAdjustments(from: frame) else { return }
        adjustmentsClipboard = clipboard(of: frame)
        showClipboardNotice(ClipboardNotice(kind: .copied, text: "Copied adjustments from \(frame.name)"))
    }

    func clipboard(of frame: Frame) -> AdjustmentsClipboard {
        let edit = manualEdits[frame.url]
        var values = edit?.adjustments ?? .identity
        if !values.masks.isDigestOnly, let lens = maskLens(for: frame, settings: values.lens),
           let masks = try? MaskSet(masks: values.masks.masks.map { inPicture($0, lens: lens) }, version: values.masks.version) {
            values = values.settingMasks(masks)
        }
        return AdjustmentsClipboard(source: frame.url, sourceName: frame.name, origin: edit?.baseline.origin ?? .auto,
                                    adjustments: values.withoutRemovals, maskNotes: edit?.maskNotes ?? .none,
                                    frameControls: frameControls(frame))
    }

    func pasteableParts(_ parts: AdjustmentParts = .all) -> AdjustmentParts {
        adjustmentsClipboard?.parts.intersection(parts) ?? []
    }

    func canPasteAdjustments(to frame: Frame, parts: AdjustmentParts = .all) -> Bool {
        guard !isScanning, !isQuitting, !isRestoringManual, frameMove == nil, !pasteableParts(parts).isEmpty else { return false }
        return true
    }

    var pasteTargets: [Frame] {
        guard let clipboard = adjustmentsClipboard else { return [] }
        return shownFrames.filter { $0.url != clipboard.source }
    }

    var canPasteToShownFrames: Bool {
        !isScanning && !isQuitting && !isRestoringManual && frameMove == nil && !pasteableParts().isEmpty && !pasteTargets.isEmpty
    }

    var pasteToShownTitle: String {
        switch flagFilter {
        case .all: "Paste to All Frames"
        case .flagged: "Paste to Flagged Frames"
        case .unflagged: "Paste to Unflagged Frames"
        }
    }

    func showClipboardNotice(_ notice: ClipboardNotice, for duration: Duration? = nil) {
        clipboardNoticeTask?.cancel()
        stopWatchingPasteUndo()
        clipboardNotice = notice
        if case .pasting = notice.kind { return }
        if case .working = notice.kind { return }
        announce(notice.text)
        guard !isClipboardNoticeHeld else { return }
        let duration = duration ?? notice.dismissalDelay
        clipboardNoticeTask = Task { [weak self] in
            try? await Task.sleep(for: duration)
            guard !Task.isCancelled else { return }
            self?.clipboardNotice = nil
        }
    }

    func dismissClipboardNotice() {
        clipboardNoticeTask?.cancel()
        stopWatchingPasteUndo()
        isClipboardNoticeHeld = false
        clipboardNotice = nil
    }

    func holdClipboardNotice(_ holds: Bool, lettingGoAfter moment: Duration = .seconds(2)) {
        isClipboardNoticeHeld = holds
        guard let notice = clipboardNotice else { return }
        if case .pasting = notice.kind { return }
        if case .working = notice.kind { return }
        clipboardNoticeTask?.cancel()
        guard !holds else { return }
        clipboardNoticeTask = Task { [weak self] in
            try? await Task.sleep(for: moment)
            guard !Task.isCancelled else { return }
            self?.clipboardNotice = nil
        }
    }

    func stopPaste() {
        guard case .pasting = clipboardNotice?.kind else { return }
        pasteTask?.cancel()
        dismissClipboardNotice()
    }

    func undoPasteFromNotice() {
        guard clipboardNotice?.offersUndo == true else { return }
        dismissClipboardNotice()
        manualUndoManager?.undo()
    }
}

struct PasteReport: Equatable {
    struct Skip: Equatable {
        var frame: URL
        var name: String
        var why: String
    }

    var asked: Int
    var pasted: [URL] = []
    var skipped: [Skip] = []
    var isUndoable = false
}

struct PastedMasks: Equatable {
    let masks: MaskSet
    let notes: MaskNotes

    func forAnotherFrame(geometry: LensGeometry?) throws -> (masks: MaskSet, notes: MaskNotes) {
        let fresh = try masks.forAnotherPicture(freshIDs: true, geometry: geometry)
        var names: [String: String] = [:]
        for (old, new) in zip(masks.masks, fresh.masks) {
            if let name = notes.names[old.id.uuidString] { names[new.id.uuidString] = name }
        }
        return (fresh, MaskNotes(names: names, rasters: notes.rasters).keeping(fresh))
    }

    static func painting(_ masks: MaskSet, keeping held: Set<RasterID>) throws -> MaskSet {
        let all = masks.masks.map { mask -> Mask in
            var mask = mask
            mask.components = mask.components.map { component in
                guard case .brush(var paint) = component.shape else { return component }
                paint.strokes = paint.strokes.map { stroke in
                    guard let raster = stroke.measured?.raster, !held.contains(raster.id) else { return stroke }
                    var painted = stroke
                    painted.followEdges = false
                    painted.measured = nil
                    return painted
                }
                var painted = component
                painted.shape = .brush(paint)
                return painted
            }
            return mask
        }
        return try MaskSet(masks: all, version: masks.version)
    }
}

struct PasteRefusal: Error {
    enum Cause { case maskCompilerNeedsBaselineUpdate }

    let why: String
    let cause: Cause?

    init(why: String, cause: Cause? = nil) {
        self.why = why
        self.cause = cause
    }
}

struct FrameEditWrite {
    let frame: Frame
    let edit: ManualEdit?
    let own: FrameControls
}

extension RollModel {
    func pasteAdjustments(to frame: Frame, parts: AdjustmentParts = .all) {
        guard canPasteAdjustments(to: frame, parts: parts), let clipboard = adjustmentsClipboard else { return }
        paste(clipboard, parts: parts, to: [frame], batch: false)
    }

    func pasteAdjustmentsToShownFrames(parts: AdjustmentParts = .all) {
        guard canPasteToShownFrames, !pasteableParts(parts).isEmpty, let clipboard = adjustmentsClipboard else { return }
        paste(clipboard, parts: parts, to: pasteTargets, batch: true)
    }

    static func wait<Value: Sendable>(behind previous: Task<Value, Never>?) async {
        _ = await withTaskCancellationHandler { await previous?.value } onCancel: { previous?.cancel() }
    }

    @discardableResult
    func paste(_ clipboard: AdjustmentsClipboard, parts: AdjustmentParts, to frames: [Frame], batch: Bool,
               includingEmptyParts: Bool = false) -> Task<PasteReport?, Never>? {
        let carried = includingEmptyParts ? parts : clipboard.carried(parts)
        guard !carried.isEmpty, !frames.isEmpty, !isScanning, !isQuitting, !isRestoringManual, frameMove == nil else { return nil }
        endGestures(on: frames)
        let generation = manualGeneration, previous = pasteTask
        showClipboardNotice(Self.pastingNotice(done: 0, of: frames.count))
        let task = Task { [weak self] () -> PasteReport? in
            await Self.wait(behind: previous)
            guard let self else { return nil }
            return await self.runPaste(clipboard, carried: carried, to: frames, batch: batch, generation: generation)
        }
        pasteTask = task
        return task
    }

    private static func pastingNotice(done: Int, of count: Int) -> ClipboardNotice {
        ClipboardNotice(kind: .pasting(done: done, of: count),
                        text: count == 1 ? "Pasting adjustments…" : "Pasting adjustments… \(done) of \(count)")
    }

    /// Rule 8: a press under way on the photograph, a mask row's drag and any other gesture open on a frame the paste writes, ended
    /// as their own steps, so the paste neither lands inside one nor is taken back by its end. A Light drag still held opens again
    /// so the rest of its drag is a gesture of its own; while its slider's pointer is down the window's undo manager keeps one group
    /// open, so the drag and the paste are undone together.
    @discardableResult
    func endGestures(on frames: [Frame], resumingLight: Bool = true) -> URL? {
        maskEditor.finishPress()
        let urls = Set(frames.map(\.url))
        if maskEditor.isAdjusting, let shown = shownFrame, urls.contains(shown.url) { endMaskAdjusting(for: shown) }
        if case .frame(let url) = halationAdjusting, urls.contains(url) { suspendHalationAdjusting(writing: true) }
        let light = suspendLightAdjusting(on: urls)
        for frame in frames where manualGestures[frame.url] != nil { endManualGesture(for: frame) }
        if resumingLight { resumeLightAdjusting(on: light) }
        return light
    }

    private func runPaste(_ clipboard: AdjustmentsClipboard, carried: AdjustmentParts, to frames: [Frame], batch: Bool,
                          generation: UUID) async -> PasteReport? {
        guard isCurrentPaste(generation) else { return nil }
        showClipboardNotice(Self.pastingNotice(done: 0, of: frames.count))
        var masks: PastedMasks?
        if carried.contains(.masks) {
            do { masks = try await pastedMasks(of: clipboard) } catch {
                showClipboardNotice(ClipboardNotice(kind: .failed, text: "Could not paste the masks: \(error.localizedDescription)"))
                return PasteReport(asked: frames.count)
            }
        }
        var done = 0
        await preparePasteFrames(frames, needsMaskGeometry: carried.contains(.masks)) { _ in
            done += 1
            if isCurrentPaste(generation) { showClipboardNotice(Self.pastingNotice(done: done, of: frames.count)) }
        }
        var precomputedAims: (key: AutoAimsKey, aims: [URL: PrintAim])?
        if frames.contains(where: { pinning(clipboard, carried: carried, on: $0) == (.auto, true) }) {
            let changesFilm = !carried.intersection([.film, .frameControls, .stock]).isEmpty
            for _ in 0..<4 {
                if !isBalanced, isCurrentPaste(generation) {
                    showClipboardNotice(ClipboardNotice(kind: .pasting(done: done, of: frames.count),
                                                        text: "Pasting adjustments… waiting for the roll to balance"))
                }
                guard await settledDecision(priority: .veryHigh) != nil else { break }
                guard isCurrentPaste(generation) else { return nil }
                if changesFilm {
                    let needed = frames.filter { pinning(clipboard, carried: carried, on: $0) == (.auto, true) }
                    if !needed.isEmpty {
                        await prepareAutoDescriptors(for: needed, generation: balanceGeneration)
                        guard isCurrentPaste(generation) else { return nil }
                        if !isBalanced { continue }
                    }
                    let draft = preflightPaste(clipboard, carried: carried, masks: masks, on: frames)
                    if !draft.pinningTargets.isEmpty {
                        guard let resolved = await resolveAutoAims(applying: draft.proposedControls,
                                                                   pinning: draft.pinningTargets) else {
                            guard isCurrentPaste(generation) else { return nil }
                            continue
                        }
                        precomputedAims = resolved
                    }
                }
                if isBalanced { break }
            }
        }
        guard isCurrentPaste(generation), frameMove == nil else { return nil }
        guard !isScanning, !isQuitting, !isRestoringManual else {
            showClipboardNotice(ClipboardNotice(kind: .failed, text: "Paste Adjustments stopped: the roll is closing"))
            return nil
        }
        return writePaste(clipboard, carried: carried, masks: masks, to: frames, batch: batch, precomputedAims: precomputedAims)
    }

    func preparePasteFrames(_ frames: [Frame], needsMaskGeometry: Bool, framePrepared: (Frame) -> Void = { _ in }) async {
        await withTaskGroup(of: Frame.self) { group in
            for frame in frames {
                group.addTask {
                    await self.prepareManualAdjustments(for: frame)
                    if needsMaskGeometry { _ = await self.films?.lensFile(for: frame) }
                    return frame
                }
            }
            for await frame in group { framePrepared(frame) }
        }
    }

    private func isCurrentPaste(_ generation: UUID) -> Bool { !Task.isCancelled && generation == manualGeneration }

    func pastedMasks(of clipboard: AdjustmentsClipboard) async throws -> PastedMasks {
        let set = clipboard.adjustments.masks
        let refs = set.masks.flatMap(\.components).flatMap { component -> [RasterRef] in
            guard case .brush(let paint) = component.shape else { return [] }
            return paint.strokes.compactMap { $0.measured?.raster }
        }
        guard !refs.isEmpty else { return PastedMasks(masks: set, notes: clipboard.maskNotes) }
        let store = maskSeedStore, pack = RecipeStore.masksBesideRaw(clipboard.source)
        let inReach = roll?.frames.contains { $0.url == clipboard.source } == true
        let held = await Task.detached(priority: .userInitiated) { () -> Set<RasterID> in
            let missing = store.missing(refs)
            if !missing.isEmpty, inReach { _ = try? store.importPack(from: pack, wanted: Set(missing.map(\.id))) }
            return Set(refs.filter { (try? store.load($0)) != nil }.map(\.id))
        }.value
        return PastedMasks(masks: try PastedMasks.painting(set, keeping: held), notes: clipboard.maskNotes)
    }

    private func pinning(_ clipboard: AdjustmentsClipboard, carried: AdjustmentParts, isWholePaste: Bool? = nil,
                         on frame: Frame) -> (AutomaticBaseline.Origin, Bool) {
        let edit = manualEdits[frame.url]
        let origin = carried.contains(.light) ? clipboard.origin : edit?.baseline.origin ?? .auto
        let replacesWholeEdit = isWholePaste ?? (carried == .all)
        return (origin, replacesWholeEdit || edit == nil || edit?.baseline.origin != origin)
    }

    private struct PastePlan {
        var values: ManualAdjustments
        var origin: AutomaticBaseline.Origin
        var notes: MaskNotes
        var own: FrameControls
        var isEdit: Bool
        var pins: Bool
    }

    private func pastePlan(_ clipboard: AdjustmentsClipboard, carried: AdjustmentParts, masks: PastedMasks?,
                           isWholePaste: Bool?, on frame: Frame) -> Result<PastePlan, PasteRefusal> {
        let edit = manualEdits[frame.url]
        let (origin, pins) = pinning(clipboard, carried: carried, isWholePaste: isWholePaste, on: frame)
        var values = edit?.adjustments ?? .identity, notes = edit?.maskNotes ?? .none
        do {
            values = values.setting(carried.values, from: clipboard.adjustments)
            if carried.contains(.masks), let masks {
                let given = try masks.forAnotherFrame(geometry: maskLens(for: frame, settings: values.lens)?.picture)
                values = values.settingMasks(given.masks)
                notes = given.notes
            }
        } catch { return .failure(PasteRefusal(why: error.localizedDescription)) }
        let isEdit = !(values.isIdentity && origin == .auto)
        return .success(PastePlan(values: values, origin: origin, notes: notes,
                                  own: pastedControls(clipboard, carried: carried, on: frame), isEdit: isEdit, pins: isEdit && pins))
    }

    private func pastedControls(_ clipboard: AdjustmentsClipboard, carried: AdjustmentParts, on frame: Frame) -> FrameControls {
        var own = frameControls(frame)
        if carried.contains(.frameControls) {
            if own.ratedAt != clipboard.frameControls.ratedAt || own.labBalance != clipboard.frameControls.labBalance {
                own.sceneColorMatch = nil
            }
            own.ratedAt = clipboard.frameControls.ratedAt
            own.labBalance = clipboard.frameControls.labBalance
        }
        if carried.contains(.film) || carried.contains(.stock) {
            if own.stock != clipboard.frameControls.stock { own.sceneColorMatch = nil }
            own.stock = clipboard.frameControls.stock
        }
        if carried.contains(.film) || carried.contains(.filmSettings) {
            own.grain = clipboard.frameControls.grain
            own.halation = clipboard.frameControls.halation
            own.monochromeFilter = clipboard.frameControls.monochromeFilter
            own.paperGrade = clipboard.frameControls.paperGrade
        }
        return own
    }

    func changedAutoPinControls(_ clipboard: AdjustmentsClipboard, carried: AdjustmentParts, isWholePaste: Bool? = nil,
                                on frame: Frame) -> FrameControls? {
        guard pinning(clipboard, carried: carried, isWholePaste: isWholePaste, on: frame) == (.auto, true) else { return nil }
        let own = pastedControls(clipboard, carried: carried, on: frame)
        guard stockIndex(own: own) != stockIndex(for: frame) || own.applied(to: controls) != controls(for: frame) else { return nil }
        return own
    }

    func pasted(_ clipboard: AdjustmentsClipboard, carried: AdjustmentParts, masks: PastedMasks?, autoAims: [URL: PrintAim],
                isWholePaste: Bool? = nil, on frame: Frame) -> Result<(edit: ManualEdit?, own: FrameControls), PasteRefusal> {
        let url = frame.url
        func refuse(_ why: String) -> Result<(edit: ManualEdit?, own: FrameControls), PasteRefusal> { .failure(PasteRefusal(why: why)) }
        guard manualLoaded.contains(url) else { return refuse(manualPreparationErrors[url] ?? "Its saved adjustments have not been read yet.") }
        guard heldManualEdits[url] == nil else { return refuse("Its RAW has changed since it was adjusted. Reapply Adjustments first.") }
        if let issue = manualIssue(for: frame) { return refuse(issue) }
        guard let verified = manualReadySources[url], SourceStamp.of(url) == verified.source else {
            return refuse(manualPreparationErrors[url] ?? "Its RAW could not be verified as it is now.")
        }
        guard analysis(for: frame) != nil else {
            return refuse(measurementFailures[url] != nil ? "Its RAW could not be measured." : "It has not been measured yet.")
        }
        let plan: PastePlan
        switch pastePlan(clipboard, carried: carried, masks: masks, isWholePaste: isWholePaste, on: frame) {
        case .success(let made): plan = made
        case .failure(let refusal): return .failure(refusal)
        }
        guard plan.isEdit else { return .success((nil, plan.own)) }
        do {
            if !plan.pins, var edit = manualEdits[url] {
                let values = try plan.values.keepingVersions(carried.values, of: edit.adjustments)
                if carried.contains(.masks), !values.masks.isEmpty {
                    switch maskCompilerGate(for: frame) {
                    case .open: break
                    case .movesToCurrent: edit.curveVersion = ManualRenderSettings.currentVersion
                    case .needsUpdate:
                        return .failure(PasteRefusal(
                            why: "Its adjustments were made with an earlier version of Argent. Update Automatic Baseline to add masks to it.",
                            cause: .maskCompilerNeedsBaselineUpdate))
                    }
                }
                edit.adjustments = values
                if carried.contains(.masks) { edit.maskNotes = plan.notes.keeping(values.masks) }
                return .success((edit.isEmpty ? nil : edit, plan.own))
            }
            let index = stockIndex(own: plan.own), grain = plan.own.grain ?? output.grain
            guard let stock = films?.stocks[safe: index] else { return refuse("No stock is loaded.") }
            if plan.origin == .auto, !isBalanced { return refuse("The roll has not settled on its Auto yet.") }
            let aim = plan.origin == .original ? PrintAim() : autoAims[url] ?? printAim(for: frame)
            let baseline = try freshManualBaseline(for: frame, verified: verified, stock: stock,
                                                    stockDigest: stockDigests[index], controls: plan.own.applied(to: controls),
                                                    aim: aim, grain: grain, origin: plan.origin)
            let values = try plan.values.updatingVersions()
            return .success((ManualEdit(adjustments: values, baseline: baseline, curveVersion: ManualRenderSettings.currentVersion,
                                        maskNotes: plan.notes), plan.own))
        } catch { return refuse(error.localizedDescription) }
    }

    func freshManualBaseline(for frame: Frame, verified: SourceDigests.Verified, stock: Stock, stockDigest: String,
                             controls: RollControls, aim: PrintAim, grain: OutputSettings.Grain, halation: Float = 1,
                             origin: AutomaticBaseline.Origin) throws -> AutomaticBaseline {
        let base = try DevelopmentResolver.resolve(stock: stock, stockDigest: stockDigest, controls: controls, aim: aim,
                                                     manual: nil, grain: grain.amount, halation: halation, grainSeed: frame.grainSeed,
                                                     sharpen: true, origin: origin)
        return AutomaticBaseline(sourceSHA256: verified.sha256, stockID: stock.id, stockDigest: stockDigest,
                                 controls: controls, aim: aim, analysisVersion: ExposureAnalysis.currentVersion,
                                 resolverVersion: DevelopmentResolver.currentVersion,
                                 baseRender: Recipe.Render(settings: base, grain: grain), origin: origin)
    }

    func preflightPaste(_ clipboard: AdjustmentsClipboard, carried: AdjustmentParts, masks: PastedMasks?,
                        isWholePaste: Bool? = nil, on frames: [Frame],
                        accepting: ((Frame, ManualEdit?, FrameControls) -> Bool)? = nil) -> (proposedControls: [URL: FrameControls], pinningTargets: Set<URL>) {
        let current = Dictionary((roll?.frames ?? []).map { ($0.url, $0) }, uniquingKeysWith: { first, _ in first })
        var proposedControls: [URL: FrameControls] = [:]
        var pinningTargets: Set<URL> = []
        for asked in frames {
            guard let frame = current[asked.url],
                  case .success(let draft) = pasted(clipboard, carried: carried, masks: masks, autoAims: [:],
                                                    isWholePaste: isWholePaste, on: frame),
                  accepting?(frame, draft.edit, draft.own) ?? true else { continue }
            proposedControls[frame.url] = draft.own
            if draft.edit != nil, pinning(clipboard, carried: carried, isWholePaste: isWholePaste, on: frame) == (.auto, true) {
                pinningTargets.insert(frame.url)
            }
        }
        return (proposedControls, pinningTargets)
    }

    private func writePaste(_ clipboard: AdjustmentsClipboard, carried: AdjustmentParts, masks: PastedMasks?, to frames: [Frame],
                            batch: Bool, precomputedAims: (key: AutoAimsKey, aims: [URL: PrintAim])? = nil) -> PasteReport {
        if case .frame(let url) = halationAdjusting, frames.contains(where: { $0.url == url }) {
            suspendHalationAdjusting(writing: true)
        }
        let (light, report) = withClosedManualUndoGroup {
            let light = endGestures(on: frames, resumingLight: false)
            var report = PasteReport(asked: frames.count)
            var writes: [FrameEditWrite] = []
            let current = Dictionary((roll?.frames ?? []).map { ($0.url, $0) }, uniquingKeysWith: { first, _ in first })
            let draft = preflightPaste(clipboard, carried: carried, masks: masks, on: frames)
            let aims: [URL: PrintAim]
            if draft.pinningTargets.isEmpty {
                aims = [:]
            } else if let precomputedAims, let revision = autoDecision?.revision,
                      precomputedAims.key == AutoAimsKey(balanceGeneration: balanceGeneration, revision: revision,
                                                         proposedControls: draft.proposedControls,
                                                         pinning: draft.pinningTargets) {
                aims = precomputedAims.aims
            } else {
                aims = autoAims(applying: draft.proposedControls, pinning: draft.pinningTargets)
            }
            for asked in frames {
                guard let frame = current[asked.url] else {
                    report.skipped.append(.init(frame: asked.url, name: asked.name, why: "It is no longer in the roll."))
                    continue
                }
                switch pasted(clipboard, carried: carried, masks: masks, autoAims: aims, on: frame) {
                case .failure(let refusal):
                    report.skipped.append(.init(frame: frame.url, name: frame.name, why: refusal.why))
                case .success(let result):
                    writes.append(FrameEditWrite(frame: frame, edit: result.edit, own: result.own))
                }
            }
            let states = writeFrameEdits(writes)
            report.pasted = writes.map(\.frame.url)
            if let shown = shownFrame, report.pasted.contains(shown.url) { isComparingAuto = false }
            report.isUndoable = zip(states, writes).contains { $0 != pasteUndoState(for: $1.frame) }
            if report.isUndoable {
                let name = batch ? "Paste Adjustments to \(writes.count) \(writes.count == 1 ? "Frame" : "Frames")" : "Paste Adjustments"
                registerPasteUndo(states, actionName: name, reveal: !batch)
            }
            return (light, report)
        }
        resumeLightAdjusting(on: light)
        showClipboardNotice(notice(for: report, batch: batch))
        if report.isUndoable { watchPasteUndo() }
        return report
    }

    @discardableResult
    func writeFrameEdits(_ writes: [FrameEditWrite], onSave: [URL: (ManualSaveOutcome) -> Void]? = nil) -> [PasteUndoState] {
        var states: [PasteUndoState] = [], masksBefore: [URL: [Mask]] = [:], own = overrides
        for write in writes {
            let frame = write.frame
            states.append(pasteUndoState(for: frame))
            masksBefore[frame.url] = masks(for: frame)
            manualEdits[frame.url] = write.edit
            manualErrors[frame.url] = nil
            own[frame.url] = write.own.isEmpty ? nil : write.own
        }
        let written = writes.map(\.frame)
        let scope = onSave.map { AgentChoiceSaves.Scope(frames: Set(written.map(\.url)), callbacks: $0) }
        let choicesSaved = writeOverrides(own, agentSaveScope: scope)
        holdingSkyModel(for: written) {
            for frame in written { smartMasksRestored(for: frame, before: masksBefore[frame.url] ?? []) }
        }
        for frame in written { savePasted(frame, choicesSaved: choicesSaved, onSave: onSave?[frame.url]) }
        if let shown = shownFrame, written.contains(where: { $0.url == shown.url }) {
            if !hasManualAdjustments(shown) { isComparingAuto = false }
            let kept = MaskEditor.kept(maskEditor.selection, in: masks(for: shown))
            if kept != maskEditor.selection { maskEditor.selection = kept }
        }
        if !written.isEmpty, developPhase == .done { developPhase = .idle }
        return states
    }

    private func notice(for report: PasteReport, batch: Bool) -> ClipboardNotice {
        let details = report.skipped.map { "\($0.name): \($0.why)" }
        let pasted = report.pasted.count
        guard pasted > 0 else {
            let text = batch ? "Could not paste to \(report.asked == 1 ? "the frame" : "any of the \(report.asked) frames")"
                : "Could not paste to \(report.skipped.first?.name ?? "the frame")"
            return ClipboardNotice(kind: .failed, text: text, details: details)
        }
        let text: String
        if !report.skipped.isEmpty {
            text = "Pasted to \(pasted) of \(report.asked) frames"
        } else if !batch, let url = report.pasted.first, let frame = roll?.frames.first(where: { $0.url == url }) {
            text = "Pasted adjustments to \(frame.name)"
        } else {
            text = "Pasted adjustments to \(pasted) \(pasted == 1 ? "frame" : "frames")"
        }
        return ClipboardNotice(kind: .pasted(frames: pasted, skipped: report.skipped.count), text: text, details: details,
                               offersUndo: report.isUndoable)
    }

    private func watchPasteUndo() {
        stopWatchingPasteUndo()
        guard let manager = manualUndoManager else { return }
        pasteUndoWatch = NotificationCenter.default.addObserver(forName: nil, object: manager, queue: nil) { [weak self] note in
            let name = note.name
            guard name == .NSUndoManagerDidOpenUndoGroup || name == .NSUndoManagerDidUndoChange || name == .NSUndoManagerDidRedoChange
            else { return }
            MainActor.assumeIsolated { self?.pasteStepPassed() }
        }
    }

    private func pasteStepPassed() {
        stopWatchingPasteUndo()
        if clipboardNotice?.offersUndo == true { clipboardNotice?.offersUndo = false }
    }

    func stopWatchingPasteUndo() {
        if let watch = pasteUndoWatch { NotificationCenter.default.removeObserver(watch) }
        pasteUndoWatch = nil
    }

    func endPasteSession() {
        pasteTask?.cancel()
        pasteTask = nil
        if case .pasting? = clipboardNotice?.kind { dismissClipboardNotice() }
        pasteStepPassed()
    }
}

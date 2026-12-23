import AppKit
import ArgentCore
import ArgentRoll
import Foundation
import QuartzCore

enum MaskModelsInstallState: Equatable, Sendable {
    case bundled
    case downloaded
    case notInstalled(hasDownloadedFiles: Bool)
    case unavailable(String, hasDownloadedFiles: Bool)

    static let notInstalled = Self.notInstalled(hasDownloadedFiles: false)

    var isInstalled: Bool {
        switch self {
        case .bundled, .downloaded: true
        case .notInstalled, .unavailable: false
        }
    }

    var canDownload: Bool {
        if case .notInstalled = self { return true }
        return false
    }

    var canRemove: Bool {
        switch self {
        case .downloaded: true
        case .bundled: false
        case .notInstalled(let hasFiles), .unavailable(_, let hasFiles): hasFiles
        }
    }

    static func hasRecognizedDownloadedFiles(in folder: URL?) -> Bool {
        guard let folder else { return false }
        let manager = FileManager.default
        let names = MaskModelPack.models.flatMap { [$0.fileName, $0.manifestName] } + [MaskModelPack.licencesFolder]
        return names.contains { (try? manager.attributesOfItem(atPath: folder.appendingPathComponent($0).path)) != nil }
    }

    static func inspect(models: MaskModels) -> MaskModelsInstallState {
        let hasDownloaded = hasRecognizedDownloadedFiles(in: models.downloadableDirectory)
        let sky = models.status(of: MaskModels.skyModels)
        let subject = models.status(of: MaskModels.subjectModels)
        switch (sky, subject) {
        case (.ready, .ready):
            let downloadable = models.downloadableDirectory?.resolvingSymlinksInPath().standardizedFileURL
            let anyDownloaded = downloadable != nil && MaskModelPack.models.contains { model in
                models.folder(of: model)?.resolvingSymlinksInPath().standardizedFileURL == downloadable
            }
            return anyDownloaded ? .downloaded : .bundled
        case (.needsDownload, _), (_, .needsDownload):
            return .notInstalled(hasDownloadedFiles: hasDownloaded)
        case (.invalid(let error), _), (_, .invalid(let error)):
            return .unavailable(error.description, hasDownloadedFiles: hasDownloaded)
        }
    }
}

extension RollModel {
    func smartAvailability(_ kind: SmartKind) -> SmartAvailability {
        smartMasks.availability(of: kind) ?? .unavailable("Smart masks need the film previews, which need a stock.")
    }

    var downloadedModelsFolder: URL {
        recipeLibrary.deletingLastPathComponent().appendingPathComponent("Models", isDirectory: true)
    }

    func makeMaskModels() -> MaskModels {
        MaskModels(directories: [MaskModels.bundledDirectory, downloadedModelsFolder].compactMap(\.self),
                   downloadableDirectory: downloadedModelsFolder,
                   ledgerFile: recipeLibrary.deletingLastPathComponent().appendingPathComponent("Mask models.json"))
    }

    var maskModelsInstallState: MaskModelsInstallState {
        let version = smartMasks.modelsVersion
        if let override = maskModelsInstallStateOverride { return override() }
        if let cached = cachedMaskModelsInstallState, cached.version == version { return cached.state }
        let state: MaskModelsInstallState
        if let inference = smartMasks.inference {
            if let bundled = inference.engine as? BundledSmartMasks {
                state = MaskModelsInstallState.inspect(models: bundled.models)
            } else {
                let hasDownloaded = MaskModelsInstallState.hasRecognizedDownloadedFiles(in: downloadedModelsFolder)
                let sky = inference.availability(of: .sky)
                let subject = inference.availability(of: .subject)
                switch (sky, subject) {
                case (.available, .available): state = .downloaded
                case (.needsModels, _), (_, .needsModels): state = .notInstalled(hasDownloadedFiles: hasDownloaded)
                case (.unavailable(let why), _), (_, .unavailable(let why)): state = .unavailable(why, hasDownloadedFiles: hasDownloaded)
                }
            }
        } else {
            state = MaskModelsInstallState.inspect(models: makeMaskModels())
        }
        cachedMaskModelsInstallState = (version, state)
        return state
    }

    var maskModelsFraction: Double? {
        maskModels.railFraction
    }

    var maskModelsWantsAttention: Bool {
        maskModels.hasUnseenFailure && !maskModels.isShown
    }

    var modelPacksFraction: Double? {
        maskModelsFraction ?? removeModel.railFraction
    }

    var modelPacksRailStatus: String? {
        maskModels.railStatus ?? removeModel.railStatus
    }

    var modelPacksWantAttention: Bool {
        maskModelsWantsAttention || (removeModel.hasUnseenFailure && !removeModel.isShown)
    }

    func sweepMaskModelStaging() async {
        guard !maskModels.isRunning else { return }
        let folder = downloadedModelsFolder
        let task = Task.detached(priority: .utility) { MaskModelPack.sweepStaging(in: folder) }
        maskModelStagingSweep = task
        await task.value
        maskModelStagingSweep = nil
    }

    func removeDownloadedMaskModels() async {
        guard !maskModels.isRunning, !isRemovingMaskModels else { return }
        isRemovingMaskModels = true
        maskModelsRemovalError = nil
        readiness.refresh()
        let task = Task { @MainActor in
            await maskModelStagingSweep?.value
            guard !maskModels.isRunning else { return }
            let folder = downloadedModelsFolder
            let models = (smartMasks.inference?.engine as? BundledSmartMasks)?.models ?? makeMaskModels()
            let inference = smartMasks.inference
            let remover = maskModelsRemover
            do {
                if let inference {
                    try await inference.serialized {
                        try remover(models, folder)
                    }
                } else {
                    try await Task.detached(priority: .userInitiated) {
                        try remover(models, folder)
                    }.value
                }
                maskModels.resetAfterRemoval()
                smartMasks.modelsChanged()
            } catch {
                maskModelsRemovalError = "Could not remove the mask models: \(error.localizedDescription)"
            }
        }
        maskModelRemovalTask = task
        await task.value
        maskModelRemovalTask = nil
        isRemovingMaskModels = false
    }

    func makeMaskInference() -> MaskInference? {
        guard let films else { return nil }
        return MaskInference(engine: BundledSmartMasks(films: films, models: makeMaskModels(), app: Self.software), turns: films.decodeTurns)
    }

    func showMaskModels() {
        quickDevelop = nil
        endMerge()
        maskEditor.isPickerOpen = false
        removeModel.close()
        maskModels.show()
    }

    func showMaskModelsLicences() {
        quickDevelop = nil
        endMerge()
        maskEditor.isPickerOpen = false
        removeModel.close()
        maskModels.showLicences()
    }

    func addSmartMask(_ kind: SmartKind, for frame: Frame) {
        if case .needsModels = smartAvailability(kind) {
            showMaskModels()
            return
        }
        guard canAddMask(frame), smartAvailability(kind).isAvailable else { return }
        maskEditor.finishPress()
        if let running = masks(for: frame).last(where: { mask in
            mask.pendingSmart.contains(kind) && smartMasks.run(.init(frame: frame.url, mask: mask.id)).map { if case .working = $0.state { true } else { false } } == true
        }) {
            maskEditor.selection = MaskEditor.Selection(mask: running.id, component: nil)
            return
        }
        let clicked = CACurrentMediaTime()
        beginManualGesture(for: frame)
        let mask = Mask(components: [MaskComponent(shape: .smart(SmartSelection(kind: kind)))])
        guard placeMask(mask, name: nextMaskName(kind.title, for: frame), for: frame) else {
            cancelManualGesture(for: frame)
            return
        }
        smartMasks.timings[mask.id] = SmartMasks.Timing(clicked: clicked)
        askSelection(kind, mask: mask.id, for: frame)
        endManualGesture(for: frame, actionName: "Add \(kind.title) Mask")
        maskEditor.didPlace(MaskEditor.Selection(mask: mask.id, component: nil))
        maskEditor.isPickerOpen = false
    }

    private func askSelection(_ kind: SmartKind, mask id: UUID, for frame: Frame, update: Bool = false) {
        let key = SmartMasks.RunKey(frame: frame.url, mask: id)
        if let why = smartAvailability(kind).reason {
            smartMasks.setRun(.init(kind: kind, state: .failed(why, update: update), ticket: nil, source: nil), for: key)
            return
        }
        guard let queue = smartMasks.queue, let sha = manualEdits[frame.url]?.baseline.sourceSHA256 ?? manualReadySources[frame.url]?.sha256 else {
            smartMasks.setRun(.init(kind: kind, state: .failed("Its RAW is not verified yet.", update: update), ticket: nil, source: nil), for: key)
            return
        }
        if let old = smartMasks.run(key)?.ticket { queue.cancel(old) }
        if update { queue.forget(frame.url) }
        let source = SourceStamp.of(frame.url)
        let agentPlaced = !update && agentMaskJobs.placed.contains(key.mask)
        if agentPlaced, manualReadySources[frame.url].map({ $0.sha256 == sha && $0.source == source }) != true {
            smartMasks.setRun(.init(kind: kind, state: .failed("The RAW changed before it could be looked at.", update: false),
                                        ticket: nil, source: source), for: key)
            return
        }
        smartMasks.setRun(.init(kind: kind, state: .working(.queued, update: update), ticket: nil, source: source), for: key)
        let smart = smartMasks, fillID = UUID()
        let asked = queue.ask(kind, on: frame, sourceSHA256: sha, lens: lensSettings(for: frame)) { stage in
            Task { @MainActor in
                guard smart.fills[key]?.id == fillID else { return }
                smart.setStage(stage, for: key)
            }
        }
        var run = smartMasks.run(key)
        run?.ticket = asked.ticket
        smartMasks.setRun(run, for: key)
        smartMasks.fills[key]?.task.cancel()
        let generation = manualGeneration
        smartMasks.fills[key] = (fillID, Task { [weak self] in
            let outcome = await asked.outcome.value
            guard let self else { return }
            defer {
                if self.smartMasks.fills[key]?.id == fillID {
                    self.smartMasks.fills[key] = nil
                }
            }
            @MainActor func matchingFrame() -> Frame? {
                guard !Task.isCancelled, self.smartMasks.run(key)?.ticket == asked.ticket else { return nil }
                guard self.manualGeneration == generation,
                      let frame = self.roll?.frames.first(where: { $0.url == key.frame }),
                      let mask = self.mask(key.mask, for: frame), update || mask.pendingSmart.contains(kind)
                else {
                    self.smartMasks.setRun(nil, for: key)
                    return nil
                }
                guard source != nil, source == SourceStamp.of(frame.url), self.manualEdits[frame.url]?.baseline.sourceSHA256 == sha else {
                    self.smartMasks.setRun(.init(kind: kind, state: .failed("The RAW changed while it was being looked at.", update: update),
                                                ticket: nil, source: source), for: key)
                    return nil
                }
                return frame
            }
            await self.receive(outcome, kind: kind, key: key, source: source, sourceSHA256: sha,
                               update: update, agentPlaced: agentPlaced, matchingFrame: matchingFrame)
        })
    }

    private func receive(_ outcome: SmartOutcome, kind: SmartKind, key: SmartMasks.RunKey,
                         source: SourceStamp?, sourceSHA256: String, update: Bool, agentPlaced: Bool,
                         matchingFrame: @MainActor () -> Frame?) async {
        guard matchingFrame() != nil else { return }
        switch outcome {
        case .found(let seed, let maskFrame):
            let ref: RasterRef
            do { ref = try await storeMaskSeed(seed.raster) } catch {
                guard matchingFrame() != nil else { return }
                smartMasks.setRun(.init(kind: kind, state: .failed(error.localizedDescription, update: update), ticket: nil, source: source), for: key)
                return
            }
            if agentPlaced {
                while let frame = matchingFrame(), agentFrameHasGesture(frame) {
                    do { try await Task.sleep(for: .milliseconds(25)) } catch { return }
                }
            }
            guard let frame = matchingFrame() else { return }
            let selection = SmartSelection(kind: kind, raster: ref, frame: maskFrame, edge: seed.edge)
            if update {
                replaceSelection(of: key.mask, with: selection, provenance: seed.provenance, for: frame)
            } else {
                func applyArrival() {
                    smartMasks.arrived[key.mask, default: [:]][sourceSHA256] = SmartMasks.Arrival(
                        kind: kind, selection: selection, provenance: seed.provenance)
                    attachArrivals(for: frame)
                }
                if agentPlaced, let complete = agentMaskJobs.completions.removeValue(forKey: key) {
                    complete(applyArrival)
                } else {
                    applyArrival()
                }
            }
            smartMasks.setRun(nil, for: key)
            announce(update ? "Updated \(kind.object)" : "Found \(kind.object)")
            if var timing = smartMasks.timings[key.mask] {
                timing.arrived = CACurrentMediaTime()
                smartMasks.timings[key.mask] = timing
            }
        case .nothingFound(_, _, let maskFrame):
            smartMasks.setRun(.init(kind: kind, state: update ? .updateFoundNothing : .empty(maskFrame), ticket: nil, source: source), for: key)
            announce(update ? SmartRowStatus.updateFoundNothing(kind).text : SmartResult.nothingFoundMessage(kind))
        case .failed(let why):
            smartMasks.setRun(.init(kind: kind, state: .failed(why, update: update), ticket: nil, source: source), for: key)
            announce("Could not find \(kind.object)")
        case .cancelled:
            smartMasks.setRun(nil, for: key)
        }
    }

    private func attachArrivals(for frame: Frame) {
        guard var edit = manualEdits[frame.url], fillArrivals(in: &edit) else { return }
        manualEdits[frame.url] = edit
        saveManualFrame(frame)
        if frame.url == shownFrame?.url { maskEditor.canvas?.pictureChanged() }
    }

    @discardableResult
    func fillArrivals(in edit: inout ManualEdit) -> Bool {
        guard !smartMasks.arrived.isEmpty else { return false }
        var masks = edit.adjustments.masks.masks, changed = false
        for index in masks.indices {
            guard let arrival = smartMasks.arrived[masks[index].id]?[edit.baseline.sourceSHA256] else { continue }
            for c in masks[index].components.indices {
                guard case .smart(let selection) = masks[index].components[c].shape, selection.kind == arrival.kind, selection.raster == nil else { continue }
                var filled = arrival.selection
                filled.feather = selection.feather
                masks[index].components[c].shape = .smart(filled)
                if let ref = arrival.selection.raster { edit.maskNotes.rasters[ref.id.hex] = arrival.provenance }
                changed = true
            }
        }
        guard changed, let set = try? MaskSet(masks: masks, version: edit.adjustments.masks.version) else { return false }
        edit.adjustments = edit.adjustments.settingMasks(set)
        return true
    }

    private func replaceSelection(of id: UUID, with selection: SmartSelection, provenance: RasterProvenance, for frame: Frame) {
        guard var mask = mask(id, for: frame),
              let index = mask.components.firstIndex(where: { if case .smart(let s) = $0.shape { s.kind == selection.kind } else { false } }),
              canAdjust(frame), let set = try? { () throws -> MaskSet in
                  var updated = selection
                  if case .smart(let old) = mask.components[index].shape { updated.feather = old.feather }
                  mask.components[index].shape = .smart(updated)
                  return try manualAdjustments(for: frame).masks.replacing(mask)
              }() else { return }
        let joins = manualGestures[frame.url] != nil
        if !joins { beginManualGesture(for: frame) }
        setManualAdjustments(manualAdjustments(for: frame).settingMasks(set), for: frame)
        if let ref = selection.raster { manualEdits[frame.url]?.maskNotes.rasters[ref.id.hex] = provenance }
        if !joins { endManualGesture(for: frame, actionName: "Update Mask") }
    }

    func announce(_ text: String) {
        guard let window = NSApp?.mainWindow else { return }
        NSAccessibility.post(element: window, notification: .announcementRequested,
                             userInfo: [.announcement: text, .priority: NSAccessibilityPriorityLevel.medium.rawValue])
    }

    func smartMasksChanged(for frame: Frame) {
        let present = Dictionary(masks(for: frame).map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        for (key, run) in smartMasks.runs where key.frame == frame.url {
            let waits = present[key.mask].map { mask in
                if case .working(_, update: true) = run.state { return true }
                return mask.pendingSmart.contains(run.kind)
            } ?? false
            if !waits { stopSelection(key) }
        }
    }

    func smartMasksRestored(for frame: Frame, before: [Mask]) {
        if var edit = manualEdits[frame.url], fillArrivals(in: &edit) { manualEdits[frame.url] = edit }
        smartMasksChanged(for: frame)
        let had = Set(before.filter { !$0.pendingSmart.isEmpty }.map(\.id))
        for mask in masks(for: frame) where !had.contains(mask.id) {
            guard let kind = mask.pendingSmart.first, smartMasks.run(.init(frame: frame.url, mask: mask.id)) == nil else { continue }
            askSelection(kind, mask: mask.id, for: frame)
        }
    }

    func holdingSkyModel(for frames: [Frame], _ ask: () -> Void) {
        let asksSky = frames.contains { frame in masks(for: frame).contains { $0.pendingSmart.contains(.sky) } }
        let queue = asksSky && smartAvailability(.sky).isAvailable ? smartMasks.queue : nil
        queue?.tabOpened()
        ask()
        guard let queue else { return }
        let urls = Set(frames.map(\.url))
        let fills = smartMasks.fills.filter { urls.contains($0.key.frame) && smartMasks.run($0.key)?.kind == .sky }.map(\.value.task)
        Task {
            for fill in fills { await fill.value }
            queue.tabClosed()
        }
    }

    func stopSelection(_ key: SmartMasks.RunKey) {
        if agentMaskJobs.placed.contains(key.mask) { agentMaskJobs.completions[key] = nil }
        if let ticket = smartMasks.run(key)?.ticket { smartMasks.queue?.cancel(ticket) }
        smartMasks.fills[key]?.task.cancel()
        smartMasks.fills[key] = nil
        smartMasks.setRun(nil, for: key)
    }

    func cancelSelection(_ id: UUID, for frame: Frame) {
        let key = SmartMasks.RunKey(frame: frame.url, mask: id)
        if case .working(_, update: true)? = smartMasks.run(key)?.state {
            stopSelection(key)
            return
        }
        stopSelection(key)
        deleteMask(id, for: frame)
    }

    func retrySelection(_ id: UUID, for frame: Frame) {
        guard let mask = mask(id, for: frame) else { return }
        let key = SmartMasks.RunKey(frame: frame.url, mask: id)
        let failedUpdate = smartMasks.run(key).flatMap { run -> SmartKind? in
            guard case .failed(_, update: true) = run.state,
                  mask.components.contains(where: { component in
                      guard case .smart(let selection) = component.shape else { return false }
                      return selection.kind == run.kind && selection.raster != nil
                  }) else { return nil }
            return run.kind
        }
        guard let kind = failedUpdate ?? mask.pendingSmart.first else { return }
        if case .needsModels = smartAvailability(kind) {
            showMaskModels()
            return
        }
        askSelection(kind, mask: id, for: frame, update: failedUpdate != nil)
    }

    func joinSelection(of original: UUID, as copy: UUID, for frame: Frame) {
        guard case .working(_, update: false)? = smartMasks.run(.init(frame: frame.url, mask: original))?.state,
              let kind = mask(copy, for: frame)?.pendingSmart.first else { return }
        askSelection(kind, mask: copy, for: frame)
    }

    func paintInstead(_ id: UUID, for frame: Frame) {
        let key = SmartMasks.RunKey(frame: frame.url, mask: id)
        guard mask(id, for: frame)?.pendingSmart.isEmpty == false, canAdjust(frame) else { return }
        guard let sha = manualEdits[frame.url]?.baseline.sourceSHA256, case .empty(let looked)? = smartMasks.run(key)?.state,
              let maskFrame = looked ?? smartMasks.arrived[id]?[sha]?.selection.frame else { return }
        maskEditor.finishPress()
        guard var mask = mask(id, for: frame),
              let index = mask.components.firstIndex(where: { if case .smart(let s) = $0.shape { s.raster == nil } else { false } }) else { return }
        mask.components[index] = MaskComponent(operation: mask.components[index].operation, shape: .brush(BrushPaint(frame: maskFrame)),
                                               invert: mask.components[index].invert)
        guard canAdjust(frame), let set = try? manualAdjustments(for: frame).masks.replacing(mask) else { return }
        beginManualGesture(for: frame)
        setManualAdjustments(manualAdjustments(for: frame).settingMasks(set), for: frame)
        endManualGesture(for: frame, actionName: "Paint Mask Instead")
        smartMasks.setRun(nil, for: key)
        maskEditor.selection = MaskEditor.Selection(mask: id, component: index)
        maskEditor.brush.target = maskEditor.selection
        maskEditor.arm(.brush)
        maskEditor.requestPhotographFocus()
        if let films, let held = films.brushPicture(for: frame, lens: maskEditor.pictureLens(on: frame)?.settings ?? lensSettings(for: frame)) {
            Task { await films.prepareBrush(picture: held.picture) }
        }
    }

    func updateSelection(_ id: UUID, for frame: Frame) {
        guard let kind = staleSelection(of: id, for: frame)?.kind else { return }
        if case .needsModels = smartAvailability(kind) {
            showMaskModels()
            return
        }
        askSelection(kind, mask: id, for: frame, update: true)
    }

    func keepSelection(_ id: UUID, for frame: Frame) {
        let key = SmartMasks.RunKey(frame: frame.url, mask: id)
        if case .updateFoundNothing? = smartMasks.run(key)?.state { smartMasks.setRun(nil, for: key) }
        guard let stale = staleSelection(of: id, for: frame, ignoringKept: true), let pins = smartMasks.pins, let raster = stale.raster else { return }
        smartMasks.keep(raster.id, against: pins.pin(for: stale.kind))
    }

    func perform(_ action: SmartRowStatus.Action, on id: UUID, for frame: Frame) {
        switch action {
        case .cancel: cancelSelection(id, for: frame)
        case .paintInstead: paintInstead(id, for: frame)
        case .remove:
            stopSelection(.init(frame: frame.url, mask: id))
            deleteMask(id, for: frame)
        case .retry: retrySelection(id, for: frame)
        case .update: updateSelection(id, for: frame)
        case .keep: keepSelection(id, for: frame)
        }
    }

    private func staleSelection(of id: UUID, for frame: Frame, ignoringKept: Bool = false) -> SmartSelection? {
        guard let mask = mask(id, for: frame), let pins = smartMasks.pins else { return nil }
        for component in mask.components {
            guard case .smart(let selection) = component.shape, let raster = selection.raster,
                  let provenance = manualEdits[frame.url]?.maskNotes.rasters[raster.id.hex],
                  pins.isStale(provenance, kind: selection.kind) else { continue }
            if !ignoringKept, smartMasks.kept[raster.id.hex] == pins.pin(for: selection.kind) { continue }
            return selection
        }
        return nil
    }

    private func isVisionFallback(of id: UUID, for frame: Frame) -> Bool {
        guard let mask = mask(id, for: frame) else { return false }
        return mask.components.contains { component in
            guard case .smart(let selection) = component.shape, let raster = selection.raster else { return false }
            return manualEdits[frame.url]?.maskNotes.rasters[raster.id.hex]?.parameters["fallback"] != nil
        }
    }

    func smartStatus(of mask: Mask, for frame: Frame) -> SmartRowStatus? {
        let key = SmartMasks.RunKey(frame: frame.url, mask: mask.id)
        let kind = mask.components.lazy.compactMap { if case .smart(let s) = $0.shape { s.kind } else { nil } }.first
        guard let kind else { return SmartRowStatus.brushIsFull(mask) ? .brushFull : nil }
        if let run = smartMasks.run(key) {
            switch run.state {
            case .working(let stage, let update): return .working(stage, kind: kind, update: update)
            case .empty: return .empty(kind)
            case .failed(let why, _): return .failed(kind, why: why)
            case .updateFoundNothing: return .updateFoundNothing(kind)
            }
        }
        if !mask.pendingSmart.isEmpty { return .notMade(kind) }
        if staleSelection(of: mask.id, for: frame) != nil { return .stale(kind) }
        if isVisionFallback(of: mask.id, for: frame) { return .visionFallback(kind) }
        return SmartRowStatus.brushIsFull(mask) ? .brushFull : nil
    }

    func masksTabAppeared() {
        smartMasks.queue?.tabOpened()
        if let films { Task { await films.prepareMaskKernels() } }
    }

    func masksTabShows(_ frame: Frame) { smartMasks.queue?.tabShows(frame, lens: lensSettings(for: frame)) }

    func masksTabDisappeared() { smartMasks.inference?.tabClosed() }

    func waitForSelections(on frames: [URL]) async {
        let wanted = Set(frames)
        var awaited = Set<UUID>()
        while true {
            let waiting = smartMasks.fills.filter { wanted.contains($0.key.frame) && !awaited.contains($0.value.id) }.map(\.value)
            guard !waiting.isEmpty, !Task.isCancelled else { return }
            for fill in waiting {
                await fill.task.value
                awaited.insert(fill.id)
            }
        }
    }

    nonisolated static func printable(_ edit: ManualEdit?) -> ManualEdit? {
        guard var edit, edit.adjustments.masks.masks.contains(where: { !$0.pendingSmart.isEmpty }) else { return edit }
        let masks = edit.adjustments.masks.masks.map { mask -> Mask in
            guard !mask.pendingSmart.isEmpty else { return mask }
            var off = mask
            off.isEnabled = false
            return off
        }
        guard let set = try? MaskSet(masks: masks, version: edit.adjustments.masks.version) else { return edit }
        edit.adjustments = edit.adjustments.settingMasks(set)
        return edit
    }
}

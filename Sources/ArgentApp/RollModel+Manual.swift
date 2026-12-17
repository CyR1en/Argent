import ArgentCore
import ArgentRoll
import AppKit
import Foundation

extension ManualEdit {
    var startingPointForComparison: ManualEdit {
        var copy = self
        copy.adjustments = .identity.setting([.lens, .geometry], from: adjustments)
        if !ManualRenderSettings.supports(version: curveVersion) { copy.curveVersion = ManualRenderSettings.currentVersion }
        return copy
    }
}

struct VisibleAutomatic: Equatable {
    let aim: PrintAim
    let settings: DevelopSettings
    let stockID: String
    let stockDigest: String
    let controls: RollControls
}

struct ManualUndoState: Equatable {
    var edit: ManualEdit?
    var held: ManualEdit?
    var issue: String?
}

struct HeldCurvePoint {
    let channel: ToneCurves.Channel
    let originalInput: Int?
    var point: CurvePoint

    func restoring(_ points: [CurvePoint]) -> [CurvePoint] {
        var merged = points.filter { $0.input != originalInput && $0.input != point.input }
        if merged.count == ChannelCurve.maximumPoints,
           let nearest = merged.indices.dropFirst().dropLast().min(by: {
               abs(merged[$0].input - point.input) < abs(merged[$1].input - point.input)
           }) {
            merged.remove(at: nearest)
        }
        merged.append(point)
        return merged.sorted { $0.input < $1.input }
    }
}

private extension ManualEdit {
    func reapplyingGesture(from start: ManualEdit?, to restored: ManualEdit?,
                           gestureBaseline: AutomaticBaseline, heldCurvePoint: HeldCurvePoint?) -> ManualEdit? {
        let before = start?.adjustments ?? .identity
        var values = restored?.adjustments ?? .identity
        for slider in ManualAdjustments.Slider.allCases where adjustments.value(for: slider) != before.value(for: slider) {
            values = (try? values.setting(slider, to: adjustments.value(for: slider))) ?? values
        }
        if adjustments.geometry != before.geometry {
            let live = adjustments.geometry, old = before.geometry, restored = values.geometry
            if let merged = try? GeometrySettings(
                crop: live.crop != old.crop ? live.crop : restored.crop,
                aspectLock: live.aspectLock != old.aspectLock ? live.aspectLock : restored.aspectLock,
                orientation: live.orientation != old.orientation ? live.orientation : restored.orientation,
                straighten: restored.straighten, perspective: restored.perspective,
                warpMode: live.warpMode != old.warpMode ? live.warpMode : restored.warpMode,
                constrainToImage: live.constrainToImage != old.constrainToImage ? live.constrainToImage : restored.constrainToImage
            ) {
                if merged.ignoringInactiveState == live.ignoringInactiveState,
                   merged.constrainToImage == live.constrainToImage {
                    values = values.settingGeometry((try? live.settingAspectLock(merged.aspectLock)) ?? merged)
                } else {
                    values = values.settingGeometry(merged)
                }
            }
        }
        if adjustments.presence.version != before.presence.version {
            values = (try? values.keepingVersions(.presence, of: adjustments)) ?? values
        }
        if adjustments.lens.distortion.isOn != before.lens.distortion.isOn {
            values = values.settingLens(values.lens.settingDistortion(isOn: adjustments.lens.distortion.isOn))
        }
        if adjustments.removals != before.removals {
            values = (try? values.settingRemovals(adjustments.removals)) ?? values
        }
        if adjustments.curves != before.curves || heldCurvePoint != nil {
            values = values.settingCurves(adjustments.curves.reapplyingGesture(from: before.curves, to: values.curves,
                                                                              heldPoint: heldCurvePoint))
        }
        var edit = restored ?? self
        if restored == nil {
            edit.baseline = gestureBaseline
        } else if let start, baseline != start.baseline {
            edit.baseline = baseline
        }
        if adjustments.masks != before.masks {
            let gate = MaskCompilerGate.forFirstMask(curveVersion: edit.curveVersion, adjustments: values)
            if gate != .needsUpdate {
                values = values.settingMasks(adjustments.masks.reapplyingGesture(from: before.masks, to: values.masks))
                if gate == .movesToCurrent, !values.masks.isEmpty { edit.curveVersion = curveVersion }
            }
        } else if curveVersion != start?.curveVersion {
            edit.curveVersion = curveVersion
        }
        edit.adjustments = values
        edit.maskNotes = (restored?.maskNotes ?? .none)
            .reapplyingGesture(from: start?.maskNotes ?? .none, to: maskNotes)
            .keeping(values.masks)
        return restored == nil && edit.isEmpty ? nil : edit
    }
}

private extension ToneCurves {
    func reapplyingGesture(from start: ToneCurves, to restored: ToneCurves, heldPoint: HeldCurvePoint?) -> ToneCurves {
        var result = restored
        for channel in Channel.allCases {
            let before = start.curve(for: channel), live = curve(for: channel)
            let held = heldPoint?.channel == channel ? heldPoint : nil
            guard before != live || held != nil else { continue }
            let base = result.curve(for: channel)
            var regions = base.regions
            for region in CurveRegion.allCases where before.regions.value(for: region) != live.regions.value(for: region) {
                regions = (try? regions.setting(region, to: live.regions.value(for: region))) ?? regions
            }
            let points = held?.restoring(base.points) ?? base.points
            if let merged = try? ChannelCurve(points: points, regions: regions) {
                result = (try? result.setting(channel, to: merged)) ?? result
            }
        }
        guard version != start.version else { return result }
        return (try? ToneCurves(tone: result.tone, red: result.red, green: result.green, blue: result.blue,
                                version: version)) ?? result
    }
}

private extension MaskSet {
    func reapplyingGesture(from start: MaskSet, to restored: MaskSet) -> MaskSet {
        let old = Dictionary(uniqueKeysWithValues: start.masks.map { ($0.id, $0) })
        let live = Dictionary(uniqueKeysWithValues: masks.map { ($0.id, $0) })
        let restoredIDs = Set(restored.masks.map(\.id))
        let kept = restored.masks.compactMap { mask in
            old[mask.id] == live[mask.id] ? mask : live[mask.id]
        }
        let added = masks.filter { !restoredIDs.contains($0.id) && old[$0.id] != $0 }
        return (try? MaskSet(masks: kept + added, version: version)) ?? self
    }
}

private extension MaskNotes {
    func reapplyingGesture(from start: MaskNotes, to live: MaskNotes) -> MaskNotes {
        func applyingChanges<Value: Equatable>(_ result: [String: Value], from old: [String: Value],
                                                to new: [String: Value]) -> [String: Value] {
            var result = result
            for key in Set(old.keys).union(new.keys) where old[key] != new[key] {
                result[key] = new[key]
            }
            return result
        }
        return MaskNotes(names: applyingChanges(names, from: start.names, to: live.names),
                         rasters: applyingChanges(rasters, from: start.rasters, to: live.rasters))
    }
}

struct PasteUndoState: Equatable {
    var frame: URL
    var edit: ManualUndoState
    var own: FrameControls?
}

enum ManualSaveOutcome: Sendable {
    case saved(published: Bool)
    case failed
}

struct ManualSaveFailure: Equatable {
    let revision: UInt64
    let message: String
}

enum ManualLoad {
    case loaded(RecipeStore.Checked?)
    case unread
    case superseded
}

extension RollModel {
    func manualAdjustments(for frame: Frame) -> ManualAdjustments {
        manualEdits[frame.url]?.adjustments ?? .identity
    }

    func setToneCurves(_ curves: ToneCurves, for frame: Frame) {
        setManualAdjustments(manualAdjustments(for: frame).settingCurves(curves), for: frame)
    }

    func resetToneCurves(for frame: Frame) { setToneCurves(.identity, for: frame) }

    func hasManualAdjustments(_ frame: Frame) -> Bool { manualEdits[frame.url] != nil }

    func startingPoint(for frame: Frame) -> AutomaticBaseline.Origin { manualEdits[frame.url]?.baseline.origin ?? .auto }

    func canAdjust(_ frame: Frame) -> Bool {
        guard isReadyToPin(frame) else { return false }
        if manualEdits[frame.url] != nil { return true }
        return settledVisibleAutomatic(for: frame) != nil
    }

    private func isReadyToPin(_ frame: Frame) -> Bool {
        guard !isScanning, !isQuitting, !isRestoringManual, frameMove == nil, manualLoaded.contains(frame.url), adjustmentIssue(for: frame) == nil,
              let verified = manualReadySources[frame.url], SourceStamp.of(frame.url) == verified.source else { return false }
        return analysis(for: frame) != nil
    }

    func canStartFromOriginal(_ frame: Frame) -> Bool {
        guard isReadyToPin(frame) else { return false }
        guard let edit = manualEdits[frame.url], edit.baseline.origin == .original else { return stock(for: frame) != nil }
        return !edit.adjustments.isIdentity
    }

    func canResetManual(_ frame: Frame) -> Bool {
        hasManualAdjustments(frame) && !isScanning && !isQuitting && !isRestoringManual && frameMove == nil
    }

    func canChangeStartingPoint(_ frame: Frame) -> Bool {
        startingPoint(for: frame) == .original ? canResetManual(frame) : isReadyToPin(frame)
    }

    private func settledVisibleAutomatic(for frame: Frame) -> VisibleAutomatic? {
        let index = stockIndex(for: frame)
        guard isBalanced, let visible = visibleAutomatic[frame.url], let stock = stock(for: frame),
              visible.stockID == stock.id, visible.stockDigest == stockDigests[index],
              visible.controls == controls(for: frame), visible.settings == settings(for: frame, stock: index)
        else { return nil }
        return VisibleAutomatic(aim: printAim(for: frame), settings: visible.settings,
                                stockID: visible.stockID, stockDigest: visible.stockDigest, controls: controls(for: frame))
    }

    func hasUpdatedAuto(_ frame: Frame) -> Bool {
        guard isBalanced, let edit = manualEdits[frame.url], edit.baseline.origin == .auto else { return false }
        return edit.baseline.aim != printAim(for: frame)
    }

    func manualIssue(for frame: Frame) -> String? {
        adjustmentIssue(for: frame) ?? maskSeedIssue(for: frame)
    }

    func adjustmentIssue(for frame: Frame) -> String? {
        adjustmentIssue(for: frame, edit: manualEdits[frame.url], issue: manualErrors[frame.url],
                        stockIndex: stockIndex(for: frame), controls: controls(for: frame), grain: grain(for: frame))
    }

    func adjustmentIssue(for frame: Frame, edit: ManualEdit?, issue: String?, stockIndex: Int,
                         controls: RollControls, grain: OutputSettings.Grain) -> String? {
        if let issue { return issue }
        if let error = manualPreparationErrors[frame.url] { return error }
        guard let edit, let stock = films?.stocks[safe: stockIndex] else { return nil }
        let (resolvedStock, resolvedDigest) = archivedBaselineStock(for: edit, installed: stock, digest: stockDigests[stockIndex])
        do {
            _ = try DevelopmentResolver.resolve(stock: resolvedStock, stockDigest: resolvedDigest,
                controls: controls, aim: printAim(for: frame), manual: edit,
                grain: grain.amount, grainSeed: frame.grainSeed, sharpen: true)
            return nil
        } catch { return error.localizedDescription }
    }

    func manualIssueRequiresReapply(for frame: Frame) -> Bool { heldManualEdits[frame.url] != nil }

    func recordVisibleAutomatic(for frame: Frame, stock: Int, aim: PrintAim, settings: DevelopSettings) {
        if manualEdits[frame.url] != nil, manualReadySources[frame.url] == nil,
           manualPreparationErrors[frame.url] == nil, shownFrame?.url == frame.url {
            let generation = manualGeneration
            Task {
                guard generation == manualGeneration, shownFrame?.url == frame.url,
                      manualReadySources[frame.url] == nil, manualPreparationErrors[frame.url] == nil else { return }
                await prepareManualAdjustments(for: frame)
            }
        }
        guard manualEdits[frame.url] == nil, settings.manual.adjustments.isIdentity,
              let films, films.stocks.indices.contains(stock) else { return }
        let firstPrint = visibleAutomatic[frame.url] == nil
        visibleAutomatic[frame.url] = VisibleAutomatic(aim: aim, settings: settings,
            stockID: films.stocks[stock].id, stockDigest: stockDigests[stock], controls: controls(for: frame))
        if firstPrint, manualReadySources[frame.url] == nil, shownFrame?.url == frame.url {
            let generation = manualGeneration
            Task {
                guard generation == manualGeneration, shownFrame?.url == frame.url,
                      manualReadySources[frame.url] == nil else { return }
                await prepareManualAdjustments(for: frame)
            }
        }
    }

    func prepareManualAdjustments(for frame: Frame) async {
        let generation = manualGeneration
        if let restoration = manualRestoreTask { await restoration.value }
        guard !Task.isCancelled, generation == manualGeneration,
              roll?.frames.contains(where: { $0.url == frame.url }) == true else { return }
        if !manualLoaded.contains(frame.url) {
            guard case .loaded = await loadManualRecipe(for: frame, generation: generation) else { return }
        }
        await analyze(frame, priority: .veryHigh)
        guard !Task.isCancelled, generation == manualGeneration else { return }
        let source = SourceStamp.of(frame.url)
        do {
            let verified = try await Task.detached(priority: .userInitiated) {
                try SourceDigests.shared.digest(of: frame.url)
            }.value
            guard !Task.isCancelled, generation == manualGeneration, verified.source == source,
                  SourceStamp.of(frame.url) == verified.source, sourceStamp(for: frame) == verified.source,
                  roll?.frames.contains(where: { $0.url == frame.url }) == true else { return }
            manualReadySources[frame.url] = verified
            manualPreparationErrors[frame.url] = nil
        } catch {
            guard !Task.isCancelled, generation == manualGeneration,
                  roll?.frames.contains(where: { $0.url == frame.url }) == true else { return }
            manualPreparationErrors[frame.url] = "Could not prepare adjustments: \(error.localizedDescription)"
        }
    }

    func beginManualGesture(for frame: Frame) {
        guard manualGestures[frame.url] == nil else { return }
        takePrintedLight(for: frame, writing: false)
        manualGestures[frame.url] = undoState(for: frame)
    }

    @discardableResult
    func setManualAdjustments(_ values: ManualAdjustments, for frame: Frame, finishingLightGesture: Bool = false) -> Bool {
        let current = manualAdjustments(for: frame)
        if !finishingLightGesture, values == current { return true }
        let standalone = manualGestures[frame.url] == nil
        if finishingLightGesture, isScanning || isQuitting {
            guard !standalone, manualEdits[frame.url] != nil, !isRestoringManual, frameMove == nil,
                  manualLoaded.contains(frame.url), adjustmentIssue(for: frame) == nil, analysis(for: frame) != nil,
                  let verified = manualReadySources[frame.url], SourceStamp.of(frame.url) == verified.source else { return false }
        } else {
            guard canAdjust(frame) else { return false }
        }
        if values == current { return true }
        if standalone { beginManualGesture(for: frame) }
        if !standalone, values.curves != current.curves {
            trackCurvePoint(from: current.curves, to: values.curves, at: frame.url)
        }
        writeManualAdjustments(values, for: frame)
        reconcileCropTool(for: frame)
        if standalone { endManualGesture(for: frame) }
        return true
    }

    private func trackCurvePoint(from before: ToneCurves, to after: ToneCurves, at url: URL) {
        let held = agentEdits.heldCurvePoints[url]
        for channel in ToneCurves.Channel.allCases where held == nil || held?.channel == channel {
            let previous = before.curve(for: channel).points, current = after.curve(for: channel).points
            guard previous != current else { continue }
            let added = current.filter { !previous.contains($0) }
            let removed = previous.filter { !current.contains($0) }
            guard added.count == 1, removed.count <= 1 else { continue }
            let originalInput = held == nil ? removed.first?.input : held?.originalInput
            agentEdits.heldCurvePoints[url] = HeldCurvePoint(channel: channel, originalInput: originalInput, point: added[0])
            return
        }
    }

    private func writeManualAdjustments(_ values: ManualAdjustments, for frame: Frame) {
        if var edit = manualEdits[frame.url] {
            edit.adjustments = values
            manualEdits[frame.url] = edit
        } else if let visible = settledVisibleAutomatic(for: frame), let verified = manualReadySources[frame.url] {
            let baseline = AutomaticBaseline(sourceSHA256: verified.sha256, stockID: visible.stockID,
                stockDigest: visible.stockDigest, controls: visible.controls, aim: visible.aim,
                analysisVersion: ExposureAnalysis.currentVersion, resolverVersion: DevelopmentResolver.currentVersion,
                baseRender: Recipe.Render(settings: visible.settings, grain: grain(for: frame)))
            manualEdits[frame.url] = ManualEdit(adjustments: values, baseline: baseline)
        }
        if developPhase == .done { developPhase = .idle }
    }

    func endManualGesture(for frame: Frame, actionName: String = "Adjust Frame") {
        if manualGestures[frame.url] != nil { takePrintedLight(for: frame, writing: true) }
        guard let before = manualGestures.removeValue(forKey: frame.url) else { return }
        agentEdits.clearGesture(for: frame.url)
        defer { removalRuns.gestureEnded(on: frame.url) }
        finishManualEdit(for: frame)
        if frame.url == shownFrame?.url {
            let kept = MaskEditor.kept(maskEditor.selection, in: masks(for: frame))
            if kept != maskEditor.selection { maskEditor.selection = kept }
        }
        guard before != undoState(for: frame) else { return }
        withClosedManualUndoGroup {
            registerManualUndo(before, for: frame, actionName: actionName)
            saveManualFrame(frame)
        }
    }

    func commitAgentManualEdit(_ values: ManualAdjustments, for frame: Frame, actionName: String,
                               onSave: @escaping (ManualSaveOutcome) -> Void) {
        let before = undoState(for: frame)
        writeManualAdjustments(values, for: frame)
        finishManualEdit(for: frame)
        registerManualUndo(before, for: frame, actionName: actionName, reveal: false)
        saveManualFrame(frame, onSave: onSave)
    }

    private func finishManualEdit(for frame: Frame) {
        if manualEdits[frame.url]?.isEmpty == true { manualEdits[frame.url] = nil }
        smartMasksChanged(for: frame)
    }

    func cancelManualGesture(for frame: Frame) {
        takePrintedLight(for: frame, writing: false)
        guard let before = manualGestures.removeValue(forKey: frame.url) else { return }
        agentEdits.clearGesture(for: frame.url)
        defer { removalRuns.gestureEnded(on: frame.url) }
        manualEdits[frame.url] = before.edit
        heldManualEdits[frame.url] = before.held
        manualErrors[frame.url] = before.issue
        if var edit = before.edit, fillArrivals(in: &edit) {
            manualEdits[frame.url] = edit
            saveManualFrame(frame)
        }
    }

    func resetManualAdjustments(for frame: Frame, actionName: String = "Adjust Frame") {
        guard canResetManual(frame) else { return }
        let held = suspendLightAdjusting(on: [frame.url])
        defer { resumeLightAdjusting(on: held) }
        beginManualGesture(for: frame)
        manualEdits[frame.url] = nil
        manualErrors[frame.url] = nil
        endManualGesture(for: frame, actionName: actionName)
        reconcileCropTool(for: frame)
        if developPhase == .done { developPhase = .idle }
        isComparingAuto = false
    }

    func startFromOriginal(for frame: Frame, actionName: String = "Start from Original") {
        guard canStartFromOriginal(frame) else { return }
        let held = suspendLightAdjusting(on: [frame.url])
        defer { resumeLightAdjusting(on: held) }
        var edit: ManualEdit
        if let kept = manualEdits[frame.url], kept.baseline.origin == .original {
            edit = kept
            edit.adjustments = .identity
            edit.curveVersion = ManualRenderSettings.currentVersion
        } else {
            let controls = controls(for: frame), grain = grain(for: frame)
            guard let stock = stock(for: frame), let digest = stockDigests[safe: stockIndex(for: frame)],
                  let verified = manualReadySources[frame.url],
                  let base = try? DevelopmentResolver.resolve(stock: stock, stockDigest: digest,
                      controls: controls, aim: PrintAim(), manual: nil, grain: grain.amount,
                      grainSeed: frame.grainSeed, sharpen: true, origin: .original) else { return }
            edit = ManualEdit(adjustments: .identity, baseline: .original(sourceSHA256: verified.sha256, stockID: stock.id,
                stockDigest: digest, controls: controls, baseRender: Recipe.Render(settings: base, grain: grain)))
        }
        beginManualGesture(for: frame)
        manualEdits[frame.url] = edit
        endManualGesture(for: frame, actionName: actionName)
        reconcileCropTool(for: frame)
        if developPhase == .done { developPhase = .idle }
        isComparingAuto = false
    }

    func startFrom(_ origin: AutomaticBaseline.Origin, for frame: Frame) {
        guard origin != startingPoint(for: frame) else { return }
        switch origin {
        case .auto: resetManualAdjustments(for: frame, actionName: "Start from Auto")
        case .original: startFromOriginal(for: frame)
        }
    }

    func resetLight(for frame: Frame) { reset(.light, for: frame) }

    func resetBalance(for frame: Frame) { reset(.balance, for: frame) }

    func resetPresence(for frame: Frame) { reset(.presence, for: frame) }

    func resetColor(for frame: Frame) { reset(AdjustInspectorTab.color.sliders, for: frame) }

    func resetDetail(for frame: Frame) { reset(AdjustInspectorTab.detail.sliders, for: frame) }

    func resetLens(for frame: Frame) { reset(.lens, for: frame) }

    func resetGeometry(for frame: Frame) {
        reset(.geometry, for: frame, actionName: "Reset Crop & Transform")
        cropEditor.placement = nil
        cropEditor.pendingFirstGuide = nil
        cropEditor.validationMessage = nil
        cropEditor.activeTool = .crop
    }

    private func reset(_ parts: ManualAdjustments.Parts, for frame: Frame, actionName: String = "Adjust Frame") {
        reset(for: frame, actionName: actionName) { $0.clearing(parts) }
    }

    private func reset(_ sliders: [ManualAdjustments.Slider], for frame: Frame) {
        reset(for: frame, actionName: "Adjust Frame") { values in
            sliders.reduce(values) { cleared, slider in (try? cleared.setting(slider, to: 0)) ?? cleared }
        }
    }

    private func reset(for frame: Frame, actionName: String, clearing: (ManualAdjustments) -> ManualAdjustments) {
        let held = suspendLightAdjusting(on: [frame.url])
        defer { resumeLightAdjusting(on: held) }
        let values = manualAdjustments(for: frame), cleared = clearing(values)
        guard cleared != values, canAdjust(frame) else { return }
        beginManualGesture(for: frame)
        setManualAdjustments(cleared, for: frame)
        endManualGesture(for: frame, actionName: actionName)
        if manualEdits[frame.url] == nil { isComparingAuto = false }
    }

    func updateAutomaticBaseline(for frame: Frame) {
        guard let edit = manualEdits[frame.url], !edit.isEmpty else { return }
        replaceBaseline(for: frame, values: edit.adjustments, notes: edit.maskNotes, origin: edit.baseline.origin)
    }

    func reapplyManualAdjustments(for frame: Frame) {
        let url = frame.url
        guard let old = heldManualEdits[url] else { return }
        do {
            var converted = old
            converted.adjustments = try old.adjustments.forAnotherPicture(freshIDs: false,
                geometry: maskLens(for: frame, settings: old.adjustments.lens)?.picture)
            guard converted.isEmpty else {
                replaceBaseline(for: frame, values: converted.adjustments, notes: old.maskNotes, origin: old.baseline.origin)
                return
            }

            let startingState = undoState(for: frame), generation = manualGeneration, source = SourceStamp.of(url)
            Task {
                guard !Task.isCancelled, generation == manualGeneration else { return }
                await prepareManualAdjustments(for: frame)
                guard !Task.isCancelled, generation == manualGeneration, !isScanning, !isQuitting,
                      !movingFrames.contains(url), undoState(for: frame) == startingState,
                      let current = roll?.frames.first(where: { $0.url == url }),
                      let verified = manualReadySources[url], verified.source == source, SourceStamp.of(url) == verified.source,
                      analysis(for: current) != nil, stock(for: current) != nil else { return }

                if verified.sha256 == old.baseline.sourceSHA256 {
                    releaseHeldManual(url, sha256: verified.sha256)
                    saveManualFrame(current)
                    return
                }

                let before = undoState(for: current)
                releasedHeldEdits[url] = (sha256: verified.sha256, edit: old, revision: editRevision &+ 1)
                heldManualEdits[url] = nil
                manualErrors[url] = nil
                withClosedManualUndoGroup {
                    registerManualUndo(before, for: current)
                    saveManualFrame(current)
                }
                if developPhase == .done { developPhase = .idle }
            }
        } catch { manualErrors[url] = error.localizedDescription }
    }

    private func replaceBaseline(for frame: Frame, values: ManualAdjustments, notes: MaskNotes, origin: AutomaticBaseline.Origin) {
        let generation = manualGeneration
        let startingState = undoState(for: frame), source = SourceStamp.of(frame.url)
        baselineReplacementTasks[frame.url]?.cancel()
        baselineReplacementTasks[frame.url] = Task {
            defer { if !Task.isCancelled { baselineReplacementTasks[frame.url] = nil } }
            guard !Task.isCancelled, generation == manualGeneration else { return }
            await prepareManualAdjustments(for: frame)
            guard !Task.isCancelled, generation == manualGeneration, undoState(for: frame) == startingState else { return }
            if origin == .auto { guard await settledDecision(priority: .veryHigh) != nil else { return } }
            guard !Task.isCancelled, generation == manualGeneration, !isScanning, !isQuitting,
                  undoState(for: frame) == startingState,
                  let current = roll?.frames.first(where: { $0.url == frame.url }),
                  let verified = manualReadySources[frame.url], verified.source == source, SourceStamp.of(frame.url) == verified.source,
                  let stock = stock(for: current),
                  analysis(for: frame) != nil else { return }
            let aim = origin == .original ? PrintAim() : printAim(for: frame), controls = controls(for: frame)
            let digest = stockDigests[stockIndex(for: current)], grain = grain(for: current)
            do {
                let base = try DevelopmentResolver.resolve(stock: stock, stockDigest: digest,
                    controls: controls, aim: aim, manual: nil, grain: grain.amount,
                    grainSeed: current.grainSeed, sharpen: true, origin: origin)
                let baseline = AutomaticBaseline(sourceSHA256: verified.sha256, stockID: stock.id,
                    stockDigest: digest, controls: controls, aim: aim,
                    analysisVersion: ExposureAnalysis.currentVersion, resolverVersion: DevelopmentResolver.currentVersion,
                    baseRender: Recipe.Render(settings: base, grain: grain), origin: origin)
                if lightAdjusting == frame.url, let queued = queuedLightSliderWrite,
                   queued.frame == frame.url, queued.generation == lightGestureGeneration {
                    queued.write()
                }
                let held = suspendLightAdjusting(on: [frame.url])
                defer { resumeLightAdjusting(on: held) }
                let before = undoState(for: frame)
                var currentValues = values
                if held != nil, startingState.edit != nil {
                    guard let edit = before.edit else { return }
                    currentValues = values.setting(.sliders, from: edit.adjustments)
                }
                let updated = try currentValues.updatingVersions()
                manualEdits[frame.url] = ManualEdit(adjustments: updated, baseline: baseline,
                                                    curveVersion: ManualRenderSettings.currentVersion, maskNotes: notes)
                heldManualEdits[frame.url] = nil
                manualErrors[frame.url] = nil
                withClosedManualUndoGroup {
                    registerManualUndo(before, for: current)
                    saveManualFrame(current)
                }
                if developPhase == .done { developPhase = .idle }
            } catch { manualErrors[frame.url] = error.localizedDescription }
        }
    }

    func undoState(for frame: Frame) -> ManualUndoState {
        ManualUndoState(edit: manualEdits[frame.url], held: heldManualEdits[frame.url], issue: manualErrors[frame.url])
    }

    func pasteUndoState(for frame: Frame) -> PasteUndoState {
        PasteUndoState(frame: frame.url, edit: undoState(for: frame), own: overrides[frame.url])
    }

    /// Runs `body` inside a closed undo group when `manualUndoManager` is idle outside an AppKit event-tracking
    /// loop, restoring `groupsByEvent` afterward so edits outside an event turn never leave an implicit group open.
    func withClosedManualUndoGroup<Output>(_ body: () -> Output) -> Output {
        guard let manager = manualUndoManager, manager.isUndoRegistrationEnabled,
              manager.groupingLevel == 0, !manager.isUndoing, !manager.isRedoing,
              !(manager.groupsByEvent && RunLoop.current.currentMode == .eventTracking)
        else { return body() }
        let byEvent = manager.groupsByEvent
        manager.groupsByEvent = false
        manager.beginUndoGrouping()
        defer {
            manager.endUndoGrouping()
            manager.groupsByEvent = byEvent
        }
        return body()
    }

    private func registerManualUndo(_ state: ManualUndoState, for frame: Frame,
                                    actionName: String = "Adjust Frame", reveal: Bool = true) {
        undoSeeds.formUnion([state.edit, state.held].compactMap { $0 }.flatMap(\.adjustments.masks.rasters).map(\.id))
        undoPatches.formUnion([state.edit, state.held].compactMap { $0 }.flatMap(\.adjustments.removals).map(\.patch.id))
        guard let manager = manualUndoManager, manager.isUndoRegistrationEnabled else { return }
        manager.registerUndo(withTarget: self) { target in
            MainActor.assumeIsolated {
                target.restoreManualUndo(state, for: frame, actionName: actionName, reveal: reveal)
            }
        }
        manager.setActionName(actionName)
    }

    private func restoreManualUndo(_ state: ManualUndoState, for frame: Frame, actionName: String, reveal: Bool) {
        guard frameMove == nil, let current = roll?.frames.first(where: { $0.url == frame.url }) else { return }
        if !reveal {
            restoreAgentManualUndo(state, for: current, actionName: actionName)
            return
        }
        maskEditor.cancelPress()
        cropEditor.canvas?.cancelDrag()
        let held = suspendLightAdjusting(on: Set(roll?.frames.map(\.url) ?? []), writing: false)
        defer { resumeLightAdjusting(on: held) }
        registerManualUndo(undoState(for: current), for: current, actionName: actionName)
        let masksBefore = putBack(state, for: current)
        selection = current.id
        openFrame()
        isComparingAuto = false
        reconcileMaskSelection(from: masksBefore, for: current)
        reconcileCropTool(for: current)
        saveManualFrame(current)
        if developPhase == .done { developPhase = .idle }
    }

    private func restoreAgentManualUndo(_ state: ManualUndoState, for frame: Frame, actionName: String) {
        registerManualUndo(manualGestures[frame.url] ?? undoState(for: frame), for: frame, actionName: actionName, reveal: false)
        _ = putBack(state, for: frame)
        saveManualFrame(frame)
        if developPhase == .done { developPhase = .idle }
    }

    func putBack(_ state: ManualUndoState, for frame: Frame, gestureAutoPin: AutomaticBaseline? = nil) -> [Mask] {
        let url = frame.url
        let masksBefore = masks(for: frame)
        let gesture = manualGestures[url]
        let lightHeld = gesture != nil && lightAdjusting == url
        var live = lightHeld ? printedEdit(for: frame) : manualEdits[url]
        if lightHeld { takePrintedLight(for: frame, writing: false) }
        manualEdits[url] = state.edit
        heldManualEdits[url] = state.held
        manualErrors[url] = state.issue
        if let edit = state.edit {
            let verified = manualReadySources[url]
            if verified?.sha256 != edit.baseline.sourceSHA256 || verified?.source != SourceStamp.of(url) {
                holdManualForChangedSource(url)
            }
        }
        if let gesture {
            manualGestures[url] = undoState(for: frame)
            let heldCurvePoint = agentEdits.heldCurvePoints[url]
            if live == nil, heldCurvePoint != nil {
                live = manualEdits[url]
                live?.adjustments = .identity
            }
            if let live, let verified = manualReadySources[url],
               verified.sha256 == live.baseline.sourceSHA256, verified.source == SourceStamp.of(url) {
                let baseline = if let gestureAutoPin, gestureAutoPin.sourceSHA256 == verified.sha256 {
                    gestureAutoPin
                } else { agentEdits.originalGestureBaseline(live.baseline, for: url) }
                manualEdits[url] = live.reapplyingGesture(from: gesture.edit, to: manualEdits[url],
                                                         gestureBaseline: baseline, heldCurvePoint: heldCurvePoint)
            }
            if lightHeld { beginLightAdjusting(for: frame) }
        }
        smartMasksRestored(for: frame, before: masksBefore)
        reconcileCropTool(for: frame)
        return masksBefore
    }

    func registerPasteUndo(_ states: [PasteUndoState], actionName: String, reveal: Bool, preserveGestures: Bool = false,
                           autoPins: [URL: AutomaticBaseline] = [:]) {
        let edits = states.flatMap { [$0.edit.edit, $0.edit.held].compactMap { $0 } }
        undoSeeds.formUnion(edits.flatMap(\.adjustments.masks.rasters).map(\.id))
        undoPatches.formUnion(edits.flatMap(\.adjustments.removals).map(\.patch.id))
        guard let manager = manualUndoManager, manager.isUndoRegistrationEnabled else { return }
        manager.registerUndo(withTarget: self) { target in
            MainActor.assumeIsolated {
                target.restorePasteUndo(states, actionName: actionName, reveal: reveal,
                                        preserveGestures: preserveGestures, autoPins: autoPins)
            }
        }
        manager.setActionName(actionName)
    }

    private func restorePasteUndo(_ states: [PasteUndoState], actionName: String, reveal: Bool, preserveGestures: Bool,
                                  autoPins: [URL: AutomaticBaseline]) {
        guard frameMove == nil else { return }
        let current = Dictionary((roll?.frames ?? []).map { ($0.url, $0) }, uniquingKeysWith: { first, _ in first })
        let frames = states.compactMap { state in current[state.frame].map { (state, $0) } }
        guard !frames.isEmpty else { return }
        let held: URL?
        if preserveGestures {
            held = nil
        } else {
            maskEditor.cancelPress()
            cropEditor.canvas?.cancelDrag()
            suspendHalationAdjusting(writing: true)
            held = suspendLightAdjusting(on: reveal ? Set(current.keys) : Set(frames.map(\.1.url)), writing: false)
        }
        defer { resumeLightAdjusting(on: held) }
        let inverse = frames.map { _, frame in
            var state = pasteUndoState(for: frame)
            if preserveGestures, let committed = manualGestures[frame.url] { state.edit = committed }
            return state
        }
        let inversePins = preserveGestures ? agentUndoPins(for: frames.map(\.1)) : [:]
        registerPasteUndo(inverse, actionName: actionName, reveal: reveal,
                          preserveGestures: preserveGestures, autoPins: inversePins)
        var own = overrides, masksBefore: [URL: [Mask]] = [:]
        for (state, frame) in frames {
            masksBefore[frame.url] = putBack(state.edit, for: frame, gestureAutoPin: autoPins[frame.url])
            own[frame.url] = state.own
        }
        let scope = preserveGestures ? AgentChoiceSaves.Scope(frames: Set(frames.map(\.1.url)), callbacks: [:]) : nil
        let choicesSaved = writeOverrides(own, agentSaveScope: scope)
        if reveal, let frame = frames.first?.1 {
            selection = frame.id
            openFrame()
            isComparingAuto = false
            reconcileMaskSelection(from: masksBefore[frame.url] ?? [], for: frame)
        } else if !preserveGestures, let shown = shownFrame, let before = masksBefore[shown.url] {
            isComparingAuto = false
            reconcileMaskSelection(from: before, for: shown)
        }
        for (_, frame) in frames {
            savePasted(frame, choicesSaved: choicesSaved)
        }
        if preserveGestures, let shown = shownFrame, masksBefore[shown.url] != nil, !hasManualAdjustments(shown) {
            isComparingAuto = false
        }
        if developPhase == .done { developPhase = .idle }
    }

    func writeOverrides(_ own: [URL: FrameControls], agentSaveScope: AgentChoiceSaves.Scope? = nil) -> Bool {
        guard own != overrides else { return false }
        let saves = roll != nil && !isScanning && manualRestoreTask == nil
        let agentSaves = agentChoiceSaves
        let previous = agentSaves.scope
        agentSaves.scope = agentSaveScope
        defer { agentSaves.scope = previous }
        overrides = own
        return saves
    }

    func savePasted(_ frame: Frame, choicesSaved: Bool, onSave: ((ManualSaveOutcome) -> Void)? = nil) {
        if choicesSaved && savesWithChoices(frame.url) { recordAgentFrameChange(for: frame) }
        else { saveManualFrame(frame, onSave: onSave) }
    }

    func holdManualForChangedSource(_ url: URL) {
        let released = releasedHeldEdits.removeValue(forKey: url)
        if let edit = manualEdits.removeValue(forKey: url) ?? (heldManualEdits[url] == nil ? released?.edit : nil) {
            heldManualEdits[url] = edit
            manualErrors[url] = "The RAW has changed. Reapply Adjustments to use these values with its new automatic result."
        }
        manualReadySources[url] = nil
        manualPreparationErrors[url] = nil
        visibleAutomatic[url] = nil
        manualRecipes[url] = nil
        if let frame = roll?.frames.first(where: { $0.url == url }) { recordAgentFrameChange(for: frame) }
    }

    private func releaseHeldManual(_ url: URL, sha256: String?) {
        guard manualEdits[url] == nil, let held = heldManualEdits[url], held.baseline.sourceSHA256 == sha256 else { return }
        manualEdits[url] = held
        heldManualEdits[url] = nil
        manualErrors[url] = nil
        if let frame = roll?.frames.first(where: { $0.url == url }) { recordAgentFrameChange(for: frame) }
    }

    func saveManualChoices(finishingRestore: Bool = false) {
        guard (!isScanning || finishingRestore), manualRestoreTask == nil, let roll else { return }
        let scope = agentChoiceSaves.scope
        for frame in roll.frames where scope?.frames.contains(frame.url) ?? true {
            if savesWithChoices(frame.url) { saveManualFrame(frame, onSave: scope?.callbacks[frame.url]) }
            else { recordAgentFrameChange(for: frame) }
        }
    }

    private func savesWithChoices(_ url: URL) -> Bool {
        manualLoaded.contains(url) && (manualEdits[url] != nil || heldManualEdits[url] != nil || manualRecipes[url] != nil
            || overrides[url] != nil || manualSaveTasks[url] != nil)
    }

    func saveManualFrame(_ frame: Frame, onSave: ((ManualSaveOutcome) -> Void)? = nil) {
        recordAgentFrameChange(for: frame)
        guard let stock = stock(for: frame), !movingFrames.contains(frame.url), !SourceStamp.isMissing(frame.url) else {
            onSave?(.failed)
            return
        }
        editRevision &+= 1
        let lineage = manualRecipes[frame.url]?.editLineage ?? manualLineages[frame.url] ?? editLineage
        let revision = editRevision, generation = manualGeneration
        let missingRollID = missingRollStockID, missingRollName = missingRollStockName
        let rollControls = controls, own = frameControls(frame), analysis = analysis(for: frame)
        let rollStock = missingRollID ?? currentStock?.id
        let aim = printAims[frame.url], output = output
        let decoder = films?.decoderChoices.decoderVersion(for: frame)
        var saved = manualGestures[frame.url] ?? undoState(for: frame)
        if var edit = saved.edit, fillArrivals(in: &edit) { saved.edit = edit }
        let edit = saved.edit, hold = saved.held
        let released = releasedHeldEdits[frame.url]?.sha256
        let previous = manualRecipes[frame.url], digest = stockDigests[stockIndex(for: frame)]
        let gamut = outputGamut(for: frame)
        let preceding = manualSaveTasks[frame.url]
        manualSaveMessage = "Saving adjustments…"
        manualSaveTasks[frame.url] = Task {
            var outcome = ManualSaveOutcome.failed
            defer { onSave?(outcome) }
            if let preceding { await preceding.value }
            do {
                let verified = try await Task.detached(priority: .utility) { try SourceDigests.shared.digest(of: frame.url) }.value
                if let released, released != verified.sha256 { throw ManualSaveError.sourceChanged }
                let restored = edit == nil && hold?.baseline.sourceSHA256 == verified.sha256
                let manual = restored ? hold : edit, held = restored ? nil : hold
                let (saveStock, saveDigest) = archivedBaselineStock(for: manual, installed: stock, digest: digest)
                var recipe: Recipe
                do {
                    recipe = try Recipe.make(frame: frame, byteCount: RecipeStore.byteCount(of: frame.url),
                        stock: saveStock, stockDigest: saveDigest, roll: rollControls, own: own, rollStock: rollStock, analysis: analysis, aim: aim,
                        grain: output.grain, halation: output.halation, sharpen: true, previous: previous, manual: manual,
                        editRevision: revision, editLineage: lineage, heldManual: held, sourceSHA256: verified.sha256,
                        decoderVersion: decoder, outputGamut: gamut)
                } catch {
                    guard let manual else { throw error }
                    var recorded = manual.baseline.baseRender.settings
                    if let compiled = previous?.render.manual, compiled.adjustments == manual.adjustments,
                       compiled.version == manual.curveVersion { recorded.manual = compiled }
                    else {
                        recorded.manual = try ManualRenderSettings(adjustments: manual.adjustments,
                            referenceStops: manual.baseline.aim.level, version: manual.curveVersion)
                    }
                    recipe = Recipe(frame: frame, byteCount: RecipeStore.byteCount(of: frame.url),
                        stock: saveStock, stockDigest: saveDigest, roll: rollControls, own: own, rollStock: rollStock, analysis: analysis,
                        aim: manual.baseline.aim,
                        grain: output.grain, halation: output.halation, sharpen: true, previous: previous, manual: manual,
                        editRevision: revision, editLineage: lineage, heldManual: held, resolved: recorded, outputGamut: gamut)
                }
                if let manual, manual.baseline.sourceSHA256 != verified.sha256 { throw ManualSaveError.sourceChanged }
                if own.stock == nil, let missingRollID {
                    if let prevStock = previous?.stock, prevStock.id == missingRollID {
                        recipe.stock = prevStock
                    } else {
                        recipe.stock.id = missingRollID
                        recipe.stock.displayName = missingRollName ?? missingRollID
                        recipe.stock.status = "custom"
                        recipe.stock.digest = ""
                    }
                }
                recipe.raw.sha256 = verified.sha256
                let committed = try await RecipeWriter.shared.commit(recipe: recipe, for: frame, library: recipeLibrary, replacing: released)
                if onSave != nil, committed.editRevision == revision {
                    let sidecar = await Task.detached(priority: .utility) {
                        try? Recipe.decodeStrict(Data(contentsOf: RecipeStore.besideRaw(frame.url)))
                    }.value
                    outcome = .saved(published: sidecar?.editRevision == revision
                        && sidecar?.editLineage == committed.editLineage && sidecar?.raw.sha256 == verified.sha256)
                }
                guard generation == manualGeneration else { return }
                if let release = releasedHeldEdits[frame.url], release.sha256 == verified.sha256, revision >= release.revision {
                    releasedHeldEdits[frame.url] = nil
                }
                manualLineages[frame.url] = committed.editLineage
                maskSeedUnsaved.remove(frame.url)
                if restored, SourceStamp.of(frame.url) == verified.source { releaseHeldManual(frame.url, sha256: verified.sha256) }
                if manualRecipes[frame.url]?.editRevision ?? 0 <= committed.editRevision ?? 0 {
                    manualRecipes[frame.url] = committed
                }
                manualSaveFailures[frame.url] = nil
                manualSaveFailed = !manualSaveFailures.isEmpty
                if let failure = manualSaveFailures.values.first { manualSaveMessage = failure.message }
                else if revision == editRevision { manualSaveMessage = nil }
            } catch RecipeWriter.Failure.missingRaster, RecipeWriter.Failure.missingPatch {
                guard generation == manualGeneration else { return }
                maskSeedUnsaved.insert(frame.url)
                manualSaveFailures[frame.url] = nil
                manualSaveFailed = !manualSaveFailures.isEmpty
                if let failure = manualSaveFailures.values.first { manualSaveMessage = failure.message }
                else if revision == editRevision { manualSaveMessage = nil }
            } catch {
                guard generation == manualGeneration else { return }
                if SourceStamp.isMissing(frame.url) {
                    clearMissingSourceSaveFailures()
                    if revision == editRevision { manualSaveMessage = manualSaveFailures.values.first?.message }
                    return
                }
                manualSaveFailed = true
                let failure = "Could not save adjustments: \(error.localizedDescription)"
                manualSaveFailures[frame.url] = ManualSaveFailure(revision: revision, message: failure)
                manualSaveMessage = failure
            }
        }
    }

    func clearMissingSourceSaveFailures() {
        let missing = manualSaveFailures.keys.filter(SourceStamp.isMissing)
        guard !missing.isEmpty else { return }
        for url in missing { manualSaveFailures[url] = nil }
        manualSaveFailed = !manualSaveFailures.isEmpty
        manualSaveMessage = manualSaveFailures.values.first?.message
    }

    func retryManualSave() {
        clearMissingSourceSaveFailures()
        manualSaveFailed = false
        guard let roll else { return }
        for frame in roll.frames where manualLoaded.contains(frame.url)
            && (manualSaveFailures[frame.url] != nil || maskSeedUnsaved.contains(frame.url)) {
            saveManualFrame(frame)
        }
    }

    func flushManualSaves(validate: (() throws -> Void)? = nil) async throws {
        try validate?()
        if let restoration = manualRestoreTask {
            await restoration.value
            try validate?()
        }
        for frame in roll?.frames ?? [] where maskSeedUnsaved.contains(frame.url) && manualLoaded.contains(frame.url) {
            saveManualFrame(frame)
        }
        while true {
            try validate?()
            for url in Array(manualGestures.keys) {
                if let frame = roll?.frames.first(where: { $0.url == url }) { endManualGesture(for: frame) }
            }
            let revision = editRevision
            let tasks = Array(manualSaveTasks.values)
            for task in tasks {
                await task.value
                try validate?()
            }
            adoptFlushed(try await RecipeWriter.shared.flush(library: recipeLibrary))
            try validate?()
            if revision == editRevision, manualGestures.isEmpty { break }
        }
        clearMissingSourceSaveFailures()
        if manualSaveFailed { throw ManualSaveError.failed(manualSaveMessage ?? "Adjustments could not be saved") }
    }

    private func adoptFlushed(_ persisted: [URL: Recipe]) {
        var cleared = false
        for (url, recipe) in persisted where manualLoaded.contains(url) {
            let saved = recipe.editRevision ?? 0
            if manualRecipes[url]?.editRevision ?? 0 <= saved { manualRecipes[url] = recipe }
            if let release = releasedHeldEdits[url], release.sha256 == recipe.raw.sha256, saved >= release.revision {
                releasedHeldEdits[url] = nil
            }
            if let failure = manualSaveFailures[url], failure.revision <= saved {
                manualSaveFailures[url] = nil
                cleared = true
            }
        }
        guard cleared else { return }
        manualSaveFailed = !manualSaveFailures.isEmpty
        manualSaveMessage = manualSaveFailures.values.first?.message
    }

    func clearManualSession() {
        suspendHalationAdjusting(writing: false)
        manualRestoreTask?.cancel()
        manualRestoreTask = nil
        manualGeneration = UUID()
        endPasteSession()
        manualUndoManager?.removeAllActions(withTarget: self)
        undoSeeds = []; maskSeedDamage = [:]; maskSeedUnsaved = []
        smartMasks.reset()
        clearRemoveSession()
        manualEdits = [:]; heldManualEdits = [:]; manualErrors = [:]
        releasedHeldEdits = [:]
        manualPreparationErrors = [:]
        manualReadySources = [:]; visibleAutomatic = [:]; manualRecipes = [:]; manualLineages = [:]; manualLoaded = []
        manualGestures = [:]; manualSaveTasks = [:]
        agentEdits.reset()
        manualSaveMessage = nil; manualSaveFailed = false; manualSaveFailures = [:]; isComparingAuto = false; isAutoComparisonReady = false
        curveHistogram = nil; curveHistogramFrame = nil
        frameHistogram = nil; frameHistogramFrame = nil
        editRevision = UInt64(Date().timeIntervalSince1970 * 1_000_000); editLineage = UUID().uuidString
        manualChoicesChangedDuringRestore = false
        isRestoringManual = false
    }

    func forgetManual(_ url: URL) {
        for key in smartMasks.runs.keys where key.frame == url { stopSelection(key) }
        manualGestures[url] = nil; manualSaveTasks[url] = nil
        agentEdits.frameLeftOpening(url)
        forgetRemovals(url)
        manualEdits[url] = nil; heldManualEdits[url] = nil; manualErrors[url] = nil; manualPreparationErrors[url] = nil
        releasedHeldEdits[url] = nil
        maskSeedDamage[url] = nil; maskSeedUnsaved.remove(url)
        manualReadySources[url] = nil; visibleAutomatic[url] = nil; manualRecipes[url] = nil; manualLineages[url] = nil
        manualLoaded.remove(url); manualSaveFailures[url] = nil
        if curveHistogramFrame == url { curveHistogram = nil; curveHistogramFrame = nil }
        if frameHistogramFrame == url { frameHistogram = nil; frameHistogramFrame = nil }
    }

    func restoreManualSession(_ roll: Roll) {
        let generation = manualGeneration
        seedAgentFrameChanges(for: roll.frames)
        isRestoringManual = true
        manualRestoreTask = Task {
            var restored: [RecipeStore.Checked?] = []
            for frame in roll.frames {
                guard !Task.isCancelled, generation == manualGeneration else { return }
                switch await loadManualRecipe(for: frame, generation: generation) {
                case .superseded: return
                case .loaded(let checked): restored.append(checked)
                case .unread: restored.append(nil)
                }
            }
            guard !Task.isCancelled, generation == manualGeneration else { return }
            let latest = RestoredRoll(frames: roll.frames, checked: restored)
            isApplyingRestoredChoices = true
            if !manualChoicesChangedDuringRestore {
                applyRestoredRollStock(latest)
                if let controls = latest.controls { self.controls = controls }
            }
            restoreFrameLooks(for: roll.frames, checked: restored)
            isApplyingRestoredChoices = false
            if chosenDevelopFolder == nil, let folder = latest.destination {
                chosenDevelopFolder = restoredDevelopFolder(folder, for: roll)
            }
            for frame in roll.frames {
                guard let analysis = latest.analyses[frame.url], let source = latest.sources[frame.url] else { continue }
                films?.seedAnalysis(analysis, for: frame, source: source)
                recordRestored(FrameMeasurement(analysis: analysis, source: source), for: frame)
            }
            for frame in roll.frames { recordAgentFrameChange(for: frame) }
            manualRestoreTask = nil
            isRestoringManual = false
            if manualChoicesChangedDuringRestore { saveManualChoices(finishingRestore: true) }
            autoControlsChanged()
            balanceIfReady()
        }
    }
}

extension RollModel {
    func loadManualRecipe(for frame: Frame, generation: UUID) async -> ManualLoad {
        defer {
            if generation == manualGeneration, manualLoaded.contains(frame.url) { recordAgentFrameChange(for: frame) }
        }
        do {
            let recipe = try await RecipeWriter.shared.load(for: frame, library: recipeLibrary)
            var restored: SourceDigests.Verified?
            if let recipe, recipe.manual == nil, recipe.heldManual != nil {
                restored = try await Task.detached(priority: .userInitiated) { try SourceDigests.shared.digest(of: frame.url) }.value
            }
            guard generation == manualGeneration else { return .superseded }
            agentEdits.unreadableSavedAdjustments[frame.url] = nil
            manualPreparationErrors[frame.url] = nil
            manualLoaded.insert(frame.url)
            guard let recipe else { return .loaded(nil) }
            manualRecipes[frame.url] = recipe
            manualEdits[frame.url] = recipe.manual
            heldManualEdits[frame.url] = recipe.heldManual
            if recipe.heldManual != nil {
                manualErrors[frame.url] = "These adjustments belong to an earlier RAW. Reapply Adjustments to attach them to this image."
            }
            releaseHeldManual(frame.url, sha256: restored?.sha256)
            verifyMaskSeeds(for: frame)
            editRevision = max(editRevision, recipe.editRevision ?? 0)
            if let lineage = recipe.editLineage {
                manualLineages[frame.url] = lineage
                if !FrameFiles.isIncoming(recipe, for: frame) {
                    editLineage = RecipeWriter.rollLineage(lineage, of: frame)
                }
            }
            guard let verified = SourceDigests.shared.known(frame.url) else { return .loaded(nil) }
            manualReadySources[frame.url] = verified
            return .loaded(RecipeStore.Checked(recipe: recipe, source: verified.source))
        } catch {
            guard !Task.isCancelled, generation == manualGeneration else { return .superseded }
            if error is SourceDigests.Failure || (error as? CocoaError)?.isFileError == true {
                manualPreparationErrors[frame.url] = "Could not read the saved adjustments: \(error.localizedDescription)"
                return .unread
            }
            if case RecipeWriter.Failure.sourceChanged(let old) = error {
                heldManualEdits[frame.url] = old.manual
                manualLineages[frame.url] = old.editLineage
            }
            manualErrors[frame.url] = error.localizedDescription
            agentEdits.unreadableSavedAdjustments[frame.url] = error is Recipe.ReadFailure ? manualErrors[frame.url] : nil
            manualLoaded.insert(frame.url)
            return .loaded(nil)
        }
    }

    func retryUnreadManualRecipes(_ frames: [Frame]) async {
        let generation = manualGeneration
        for frame in frames where !manualLoaded.contains(frame.url) {
            if case .superseded = await loadManualRecipe(for: frame, generation: generation) { return }
        }
    }
}

extension RollModel {
    func masks(for frame: Frame) -> [Mask] { manualAdjustments(for: frame).masks.masks }

    func mask(_ id: UUID, for frame: Frame) -> Mask? { masks(for: frame).first { $0.id == id } }

    func selectedMask(for frame: Frame) -> Mask? { maskEditor.selection.flatMap { mask($0.mask, for: frame) } }

    func maskName(_ id: UUID, for frame: Frame) -> String {
        manualEdits[frame.url]?.maskNotes.names[id.uuidString] ?? "Mask"
    }

    func maskCompilerGate(for frame: Frame) -> MaskCompilerGate {
        let edit = manualEdits[frame.url]
        return .forFirstMask(curveVersion: edit?.curveVersion, adjustments: edit?.adjustments ?? .identity)
    }

    func adjustmentsAddingMask(_ mask: Mask, for frame: Frame) throws -> ManualAdjustments {
        let values = manualAdjustments(for: frame)
        return try values.settingMasks(values.masks.appending(mask))
    }

    func curveVersionAddingMask(for frame: Frame) -> String {
        if maskCompilerGate(for: frame) == .movesToCurrent { return ManualRenderSettings.currentVersion }
        return manualEdits[frame.url]?.curveVersion ?? ManualRenderSettings.currentVersion
    }

    func canAddMask(_ frame: Frame) -> Bool {
        canAdjust(frame) && maskCompilerGate(for: frame) != .needsUpdate && masks(for: frame).count < MaskSet.maximumMasks
    }

    func masksStandDown(_ frame: Frame) -> Bool {
        isComparing || isComparingAuto || lightClipping != nil || !canAdjust(frame)
    }

    func overlayReadsPerPixel(for frame: Frame) -> Bool {
        let editor = maskEditor
        let id: UUID?
        switch MaskOverlayVisibility.shown(MaskOverlayVisibility.Inputs(isPlacing: editor.isPlacing, isHovering: editor.hover != nil,
                                                                        hasSelection: editor.selection != nil,
                                                                        isOn: editor.isOverlayOn, justPlaced: editor.justPlaced)) {
        case .nothing: id = nil
        case .selection: id = editor.selection?.mask
        case .hovered:
            if case .mask(let hovered) = editor.hover { id = hovered } else { id = nil }
        }
        guard let id else { return false }
        let all = masks(for: frame)
        guard let slot = all.firstIndex(where: { $0.id == id }) else { return false }
        return MaskRefiner.perPixelPlan(all).contains { $0.slot == slot }
    }

    func overlayComponents(for frame: Frame) -> [MaskComponent]? {
        let editor = maskEditor
        guard editor.selection != nil || editor.hover != nil else { return nil }
        guard !editor.isAdjusting else { return nil }
        let inputs = MaskOverlayVisibility.Inputs(standsDown: masksStandDown(frame), isAdjusting: editor.isAdjusting, isPlacing: editor.isPlacing,
                                                  isHovering: editor.hover != nil, hasSelection: editor.selection != nil,
                                                  isOn: editor.isOverlayOn, justPlaced: editor.justPlaced)
        switch MaskOverlayVisibility.shown(inputs) {
        case .nothing:
            return nil
        case .selection:
            guard let selection = editor.selection, var components = mask(selection.mask, for: frame)?.components else { return nil }
            if let press = editor.press, let live = press.live, let target = press.target, target.mask == selection.mask,
               components.indices.contains(target.component ?? 0) {
                components[target.component ?? 0].shape = live
            }
            return components
        case .hovered:
            switch editor.hover {
            case .mask(let id): return mask(id, for: frame)?.components
            case .component(let id, let index):
                guard let components = mask(id, for: frame)?.components, components.indices.contains(index) else { return nil }
                return [MaskComponent(shape: components[index].shape, invert: components[index].invert)]
            case nil: return nil
            }
        }
    }

    private func maskExtent(for frame: Frame) -> MaskPoint {
        frame.info.isPortrait ? MaskPoint(x: 2.0 / 3, y: 1) : MaskPoint(x: 1, y: 2.0 / 3)
    }

    func lensSettings(for frame: Frame) -> LensSettings { printedEdit(for: frame)?.adjustments.lens ?? .default }

    func canSetDistortion(_ frame: Frame) -> Bool {
        canAdjust(frame) && films?.lensCorrection(for: frame, settings: .default)?.status.distortion == .file
    }

    func setDistortion(_ isOn: Bool, for frame: Frame) {
        let held = suspendLightAdjusting(on: [frame.url])
        defer { resumeLightAdjusting(on: held) }
        setManualAdjustments(manualAdjustments(for: frame).settingLens(lensSettings(for: frame).settingDistortion(isOn: isOn)), for: frame)
    }

    func geometrySettings(for frame: Frame) -> GeometrySettings { printedEdit(for: frame)?.adjustments.geometry ?? .identity }

    func beginCropAdjusting(for frame: Frame) { beginLightAdjusting(for: frame) }

    func endCropAdjusting(for frame: Frame, actionName: String = "Crop & Transform") {
        endLightAdjusting(for: frame, actionName: actionName)
    }

    func cancelCropAdjusting(for frame: Frame) { cancelManualGesture(for: frame) }

    func moveGeometrySlider(_ control: GeometrySettings.Control, to value: Float, for frame: Frame, nativeLongSide: Int? = nil) {
        if cropEditor.activeTool == .quad { cropEditor.activeTool = .crop }
        let size = cropSourceSize(for: frame, nativeLongSide: nativeLongSide)
        let (width, height) = (size.width, size.height)
        do {
            let settings = geometrySettings(for: frame)
            let next = try control == .straighten
                ? settings.straightened(to: value, sourceWidth: width, sourceHeight: height)
                : settings.setting(control, to: value).constrained(sourceWidth: width, sourceHeight: height)
            _ = try ResolvedGeometry(next, sourceWidth: width, sourceHeight: height, applyCrop: false)
            cropEditor.validationMessage = nil
            moveGeometry(next, for: frame)
        } catch {
            cropEditor.validationMessage = error.localizedDescription
        }
    }

    func setGeometry(_ geometry: GeometrySettings, for frame: Frame, actionName: String = "Crop & Transform") {
        guard canAdjust(frame) else { return }
        let held = suspendLightAdjusting(on: [frame.url])
        defer { resumeLightAdjusting(on: held) }
        beginManualGesture(for: frame)
        setManualAdjustments(manualAdjustments(for: frame).settingGeometry(geometry), for: frame)
        endManualGesture(for: frame, actionName: actionName)
        reconcileCropTool(for: frame)
    }

    func reconcileCropTool(for frame: Frame) {
        guard shownFrame?.url == frame.url, cropEditor.activeTool == .quad else { return }
        if case .quad = geometrySettings(for: frame).warpMode { return }
        cropEditor.activeTool = .crop
    }

    func rotateCropClockwise(for frame: Frame) {
        setOrientedGeometry(geometrySettings(for: frame).orientation.rotatedClockwise(), for: frame, actionName: "Rotate Right")
    }

    func rotateCropCounterClockwise(for frame: Frame) {
        setOrientedGeometry(geometrySettings(for: frame).orientation.rotatedCounterClockwise(), for: frame, actionName: "Rotate Left")
    }

    func flipCropHorizontal(for frame: Frame) {
        setOrientedGeometry(geometrySettings(for: frame).orientation.flippedHorizontally(), for: frame, actionName: "Flip Horizontal")
    }

    func flipCropVertical(for frame: Frame) {
        setOrientedGeometry(geometrySettings(for: frame).orientation.flippedVertically(), for: frame, actionName: "Flip Vertical")
    }

    private func setOrientedGeometry(_ orientation: GeometrySettings.Orientation, for frame: Frame, actionName: String) {
        let current = geometrySettings(for: frame)
        let size = cropSourceSize(for: frame)
        let (width, height) = (size.width, size.height)
        var next = current.settingOrientation(orientation)
        do {
            let uncropped = try ResolvedGeometry(next, sourceWidth: width, sourceHeight: height, applyCrop: false)
            if next.constrainToImage, !uncropped.containsCrop(next.crop) {
                next = next.constrained(sourceWidth: width, sourceHeight: height)
            }
            _ = try ResolvedGeometry(next, sourceWidth: width, sourceHeight: height, applyCrop: true)
            cropEditor.validationMessage = nil
            setGeometry(next, for: frame, actionName: actionName)
        } catch {
            cropEditor.validationMessage = error.localizedDescription
        }
    }

    func setConstrainToImage(_ constrain: Bool, for frame: Frame, nativeLongSide: Int? = nil) {
        if cropEditor.activeTool == .quad { cropEditor.activeTool = .crop }
        var next = geometrySettings(for: frame).settingConstrainToImage(constrain)
        if constrain {
            let size = cropSourceSize(for: frame, nativeLongSide: nativeLongSide)
            do {
                next = try next.straightened(to: next.straighten, sourceWidth: size.width, sourceHeight: size.height)
            } catch {
                cropEditor.validationMessage = error.localizedDescription
                return
            }
        }
        setGeometry(next, for: frame, actionName: "Constrain to Image")
    }

    func exitCropTab(for frame: Frame) {
        endCropAdjusting(for: frame)
        inspectorNavigation.leave(.crop)
    }

    func maskLens(for frame: Frame, settings: LensSettings, picture: FilmPreviews.FilmPicture? = nil) -> MaskLens? {
        if let picture {
            return MaskLens(picture.correction, extent: maskExtent(for: picture.frame))
        }
        guard let films, let snapshot = FrameHeaders.shared.current(frame) else { return nil }
        let correction = films.lensCorrection(for: snapshot, settings: settings)
        return MaskLens(correction, extent: maskExtent(for: snapshot.frame))
    }

    func inPicture(_ mask: Mask, lens: MaskLens?) -> Mask {
        guard let lens else { return mask }
        var moved = mask
        let store = maskSeedStore
        for i in moved.components.indices {
            if let shape = try? moved.components[i].shape.moved(in: lens, remeasure: { measured, toMask in
                let made = try measured.moved(try store.load(measured.raster), by: toMask)
                _ = try store.store(made.raster)
                return made.measured
            }) { moved.components[i].shape = shape }
        }
        return moved
    }

    func moveMaskToPicture(_ id: UUID, for frame: Frame) {
        guard let mask = mask(id, for: frame) else { return }
        let moved = inPicture(mask, lens: maskEditor.lens(on: frame) ?? maskLens(for: frame, settings: lensSettings(for: frame)))
        if moved != mask { replaceMask(moved, for: frame) }
    }

    func placedShape(_ tool: MaskEditor.Tool, for frame: Frame) -> MaskShape? {
        let geometry = geometrySettings(for: frame)
        let resolved: ResolvedGeometry?
        if !geometry.isIdentity {
            let (width, height) = FrameAspect.sourceDimensions(for: frame)
            resolved = try? ResolvedGeometry(geometry, sourceWidth: width, sourceHeight: height, applyCrop: true)
        } else {
            resolved = nil
        }
        return MaskHandleModel.placed(tool, extent: maskExtent(for: frame), resolved: resolved)
    }

    func armMaskTool(_ tool: MaskEditor.Tool, adding operation: MaskOperation? = nil) {
        guard let frame = shownFrame else { return }
        showInspector(tab: .masks)
        guard operation == nil ? canAddMask(frame) : canAddComponent(for: frame) else { return }
        maskEditor.arm(tool, operation: operation)
        maskEditor.requestPhotographFocus()
    }

    func canAddComponent(for frame: Frame) -> Bool {
        guard canAdjust(frame), let mask = selectedMask(for: frame) else { return false }
        return mask.components.count < MaskSet.maximumComponents
    }

    func armToolLikeSelected() {
        guard let frame = shownFrame, let last = selectedMask(for: frame)?.components.last else { return }
        switch last.shape {
        case .linear: armMaskTool(.linear)
        case .radial: armMaskTool(.radial)
        case .brush: armBrush()
        case .smart: break
        }
    }

    func beginDrawnShape(_ shape: MaskShape, tool: MaskEditor.Tool, operation: MaskOperation?, for frame: Frame) -> MaskEditor.Selection? {
        let shape = shape.geometry == nil ? shape.stamped((maskEditor.lens(on: frame) ?? maskLens(for: frame, settings: lensSettings(for: frame)))?.picture) : shape
        if let operation {
            guard canAddComponent(for: frame), let selected = selectedMask(for: frame) else { return nil }
            beginManualGesture(for: frame)
            var mask = inPicture(selected, lens: maskEditor.lens(on: frame) ?? maskLens(for: frame, settings: lensSettings(for: frame)))
            mask.components.append(MaskComponent(operation: operation, shape: shape))
            guard replaceMask(mask, for: frame) else {
                cancelManualGesture(for: frame)
                return nil
            }
            return MaskEditor.Selection(mask: mask.id, component: mask.components.count - 1)
        }
        guard canAddMask(frame) else { return nil }
        beginManualGesture(for: frame)
        let mask = Mask(components: [MaskComponent(shape: shape)]), name = nextMaskName(tool.title, for: frame)
        guard placeMask(mask, name: name, for: frame) else {
            cancelManualGesture(for: frame)
            return nil
        }
        return MaskEditor.Selection(mask: mask.id, component: nil)
    }

    func placeMask(_ mask: Mask, name: String, for frame: Frame) -> Bool {
        guard let values = try? adjustmentsAddingMask(mask, for: frame) else { return false }
        let version = curveVersionAddingMask(for: frame)
        guard setManualAdjustments(values, for: frame), self.mask(mask.id, for: frame) != nil else { return false }
        manualEdits[frame.url]?.curveVersion = version
        manualEdits[frame.url]?.maskNotes.names[mask.id.uuidString] = name
        return true
    }

    @discardableResult func placeArmedGradient() -> Bool {
        let editor = maskEditor
        guard let frame = shownFrame, let tool = editor.tool, !masksStandDown(frame), let shape = placedShape(tool, for: frame) else { return false }
        let operation = editor.pendingOperation
        guard let target = beginDrawnShape(shape, tool: tool, operation: operation, for: frame) else { return false }
        endManualGesture(for: frame, actionName: tool.actionName(adding: operation))
        editor.didPlace(target)
        announce("\(tool.title) gradient placed")
        return true
    }

    func nextMaskName(_ title: String, for frame: Frame) -> String {
        let names = Set(masks(for: frame).map { maskName($0.id, for: frame) })
        var number = 1
        while names.contains("\(title) \(number)") { number += 1 }
        return "\(title) \(number)"
    }

    @discardableResult private func replaceMask(_ mask: Mask, for frame: Frame) -> Bool {
        let values = manualAdjustments(for: frame)
        guard let set = try? values.masks.replacing(mask) else { return false }
        setManualAdjustments(values.settingMasks(set), for: frame)
        return self.mask(mask.id, for: frame) == mask
    }

    private func maskStep(for frame: Frame, _ actionName: String, _ change: () -> Void) {
        maskEditor.finishPress()
        guard canAdjust(frame) else { return }
        beginManualGesture(for: frame)
        change()
        endManualGesture(for: frame, actionName: actionName)
    }

    private func maskStep(for frame: Frame, _ actionName: String, changing id: UUID, _ change: (inout Mask) -> Void) {
        maskStep(for: frame, actionName) {
            guard var mask = mask(id, for: frame) else { return }
            change(&mask)
            replaceMask(mask, for: frame)
        }
    }

    func setMaskValue(_ control: ManualAdjustments.Control, to value: Float, mask id: UUID, for frame: Frame) {
        guard var mask = mask(id, for: frame), let values = try? mask.adjustments.setting(control, to: value) else { return }
        mask.adjustments = values
        replaceMask(mask, for: frame)
    }

    func setMaskAmount(_ amount: Float, mask id: UUID, for frame: Frame) {
        guard var mask = mask(id, for: frame), amount.isFinite, Mask.amountRange.contains(amount) else { return }
        mask.amount = amount
        replaceMask(mask, for: frame)
    }

    func setMaskBalance(_ control: MaskBalanceControl, to value: Float, mask id: UUID, for frame: Frame) {
        guard var mask = mask(id, for: frame), MaskBalance.range.contains(value) else { return }
        mask.balance = control.setting(value, in: mask.balance)
        replaceMask(mask, for: frame)
    }

    func beginMaskAdjusting(for frame: Frame) {
        beginManualGesture(for: frame)
        maskEditor.sliderBegan()
    }

    func moveMaskValue(_ control: ManualAdjustments.Control, to value: Float, mask id: UUID, for frame: Frame) {
        guard maskEditor.isAdjusting else { return setMaskValue(control, to: value, mask: id, for: frame) }
        guard var values = movingValues(of: id, for: frame), let adjusted = try? values.adjustments.setting(control, to: value) else { return }
        values.adjustments = adjusted
        maskEditor.print(values)
    }

    func moveMaskAmount(_ amount: Float, mask id: UUID, for frame: Frame) {
        guard maskEditor.isAdjusting else { return setMaskAmount(amount, mask: id, for: frame) }
        guard var values = movingValues(of: id, for: frame), amount.isFinite, Mask.amountRange.contains(amount) else { return }
        values.amount = amount
        maskEditor.print(values)
    }

    func moveMaskBalance(_ control: MaskBalanceControl, to value: Float, mask id: UUID, for frame: Frame) {
        guard maskEditor.isAdjusting else { return setMaskBalance(control, to: value, mask: id, for: frame) }
        guard var values = movingValues(of: id, for: frame), MaskBalance.range.contains(value) else { return }
        values.balance = control.setting(value, in: values.balance)
        maskEditor.print(values)
    }

    private func movingValues(of id: UUID, for frame: Frame) -> MaskEditor.PrintedValues? {
        if let printed = maskEditor.printedValues, printed.frame == frame.url, printed.mask == id { return printed }
        guard canAdjust(frame), let mask = mask(id, for: frame) else { return nil }
        return MaskEditor.PrintedValues(frame: frame.url, mask: id, amount: mask.amount, adjustments: mask.adjustments, balance: mask.balance)
    }

    func endMaskAdjusting(for frame: Frame) {
        if let values = maskEditor.printedValues, values.frame == frame.url, var mask = mask(values.mask, for: frame) {
            mask.amount = values.amount
            mask.adjustments = values.adjustments
            mask.balance = values.balance
            replaceMask(mask, for: frame)
        }
        maskEditor.sliderEnded()
        endManualGesture(for: frame, actionName: "Adjust Mask")
    }

    func setComponentShape(_ shape: MaskShape, of id: UUID, component: Int, for frame: Frame) {
        guard var mask = mask(id, for: frame), mask.components.indices.contains(component),
              mask.components[component].shape != shape else { return }
        mask.components[component].shape = shape
        replaceMask(inPicture(mask, lens: maskEditor.lens(on: frame) ?? maskLens(for: frame, settings: lensSettings(for: frame))), for: frame)
    }

    @discardableResult func appendMaskComponent(_ component: MaskComponent, to id: UUID, for frame: Frame) -> Bool {
        guard var mask = mask(id, for: frame) else { return false }
        mask.components.append(component)
        return replaceMask(inPicture(mask, lens: maskEditor.lens(on: frame) ?? maskLens(for: frame, settings: lensSettings(for: frame))), for: frame)
    }

    func renameMask(_ id: UUID, to name: String, for frame: Frame) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, mask(id, for: frame) != nil, name != maskName(id, for: frame) else { return }
        maskStep(for: frame, "Rename Mask") { manualEdits[frame.url]?.maskNotes.names[id.uuidString] = name }
    }

    func duplicateMask(_ id: UUID, for frame: Frame) {
        guard canAddMask(frame), mask(id, for: frame) != nil else { return }
        var made: UUID?
        maskStep(for: frame, "Duplicate Mask") {
            let values = manualAdjustments(for: frame)
            guard let index = values.masks.masks.firstIndex(where: { $0.id == id }) else { return }
            let copy = values.masks.masks[index].copy()
            var all = values.masks.masks
            all.insert(copy, at: index + 1)
            guard let set = try? MaskSet(masks: all, version: values.masks.version) else { return }
            let name = "\(maskName(id, for: frame)) copy"
            setManualAdjustments(values.settingMasks(set), for: frame)
            guard mask(copy.id, for: frame) != nil else { return }
            manualEdits[frame.url]?.maskNotes.names[copy.id.uuidString] = name
            made = copy.id
        }
        guard let made else { return }
        joinSelection(of: id, as: made, for: frame)
        maskEditor.selection = MaskEditor.Selection(mask: made, component: nil)
    }

    func setMaskEnabled(_ isEnabled: Bool, mask id: UUID, for frame: Frame) {
        guard let mask = mask(id, for: frame), mask.isEnabled != isEnabled else { return }
        maskStep(for: frame, isEnabled ? "Turn Mask On" : "Turn Mask Off", changing: id) { $0.isEnabled = isEnabled }
    }

    func deleteMask(_ id: UUID, for frame: Frame) {
        guard mask(id, for: frame) != nil else { return }
        maskStep(for: frame, "Delete Mask") {
            let values = manualAdjustments(for: frame)
            guard let set = try? values.masks.removing(id) else { return }
            setManualAdjustments(values.settingMasks(set), for: frame)
        }
    }

    func deleteSelection(for frame: Frame) -> Bool {
        guard canAdjust(frame), let selection = maskEditor.selection, let mask = mask(selection.mask, for: frame) else { return false }
        if let component = selection.component, mask.components.count > 1 {
            removeComponent(component, of: mask.id, for: frame)
        } else {
            deleteMask(mask.id, for: frame)
        }
        return true
    }

    func invertSelectedComponent(for frame: Frame) {
        guard let selection = maskEditor.selection, let mask = mask(selection.mask, for: frame) else { return }
        let index = selection.component ?? 0
        guard mask.components.indices.contains(index) else { return }
        maskStep(for: frame, "Invert Mask", changing: selection.mask) { mask in
            guard mask.components.indices.contains(index) else { return }
            mask.components[index].invert.toggle()
        }
    }

    func setComponentOperation(_ operation: MaskOperation, component: Int, of id: UUID, for frame: Frame) {
        guard let mask = mask(id, for: frame), component > 0, mask.components.indices.contains(component),
              mask.components[component].operation != operation else { return }
        maskStep(for: frame, "\(operation.title) in Mask", changing: id) { mask in
            guard mask.components.indices.contains(component) else { return }
            mask.components[component].operation = operation
        }
    }

    func removeComponent(_ component: Int, of id: UUID, for frame: Frame) {
        guard let mask = mask(id, for: frame), mask.components.indices.contains(component) else { return }
        guard mask.components.count > 1 else {
            deleteMask(id, for: frame)
            return
        }
        maskStep(for: frame, "Remove from Mask", changing: id) { mask in
            guard mask.components.count > 1, mask.components.indices.contains(component) else { return }
            mask.components.remove(at: component)
            mask.components[0].operation = .add
        }
    }

    func resetMasks(for frame: Frame) {
        guard !manualAdjustments(for: frame).masks.isEmpty else { return }
        maskStep(for: frame, "Reset Masks") { setManualAdjustments(manualAdjustments(for: frame).settingMasks(.empty), for: frame) }
        if manualEdits[frame.url] == nil { isComparingAuto = false }
    }

    func selectMask(by offset: Int, for frame: Frame) {
        let all = masks(for: frame)
        guard !all.isEmpty else { return }
        let index = all.firstIndex { $0.id == maskEditor.selection?.mask }
        let next = index.map { ($0 + offset + all.count) % all.count } ?? (offset < 0 ? all.count - 1 : 0)
        maskEditor.selection = MaskEditor.Selection(mask: all[next].id, component: nil)
    }

    private func reconcileMaskSelection(from old: [Mask], for frame: Frame) {
        guard openAdjustSection == .masks, isAdjustmentsShown, frame.url == shownFrame?.url else {
            maskEditor.selection = nil
            return
        }
        maskEditor.selection = MaskEditor.reconciled(maskEditor.selection, from: old, to: masks(for: frame))
    }
}

struct UnsavedAdjustments {
    enum Answer { case retry, keep, discard }

    var error: any Error
    var keep: String
    var discard: String

    @MainActor static func alert(_ unsaved: UnsavedAdjustments) -> Answer {
        if ProcessInfo.isRunningTests {
            fatalError("A test reached the unsaved adjustments alert: give the model its own askAboutUnsavedAdjustments")
        }
        let alert = NSAlert()
        alert.messageText = "Adjustments have not been saved"
        alert.informativeText = unsaved.error.localizedDescription
        alert.addButton(withTitle: "Retry")
        alert.addButton(withTitle: unsaved.keep)
        alert.addButton(withTitle: unsaved.discard)
        switch alert.runModal() {
        case .alertFirstButtonReturn: return .retry
        case .alertThirdButtonReturn: return .discard
        default: return .keep
        }
    }
}

enum ManualSaveError: LocalizedError {
    case sourceChanged, missingSource, failed(String)
    var errorDescription: String? {
        switch self {
        case .sourceChanged: "The RAW changed while adjustments were saving. Reapply the adjustments to its new version."
        case .missingSource: "A RAW with unsaved adjustments is missing. Put it back and retry."
        case .failed(let message): message
        }
    }
}

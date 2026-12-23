import AppKit
import ArgentCore
import ArgentRoll
import Foundation
import os
import SwiftUI

extension RollModel {
    func makeRemovalSteps() -> (any RemovalSteps)? {
        guard let films else { return nil }
        return LiveRemovalSteps(films: films, library: recipeLibrary, models: removeModelFolders)
    }

    private func actsOnRemove(_ frame: Frame) -> Bool { frame.url == selectedFrame?.url }

    var isRemoveTabShown: Bool { removalRuns.showsTab && shownFrame != nil && openAdjustSection == .remove && isAdjustmentsShown }

    func removalRows(for frame: Frame) -> [RemovalRowState] {
        let removals = manualAdjustments(for: frame).removals
        readPatchFacts(for: removals.map(\.patch))
        let decoder = removals.isEmpty ? nil : removalRuns.decoder(for: frame)
        var rows = removals.enumerated().map { index, removal -> RemovalRowState in
            let facts = removalRuns.facts[removal.patch.id]
            let older = facts?.decoder != nil && decoder != nil && facts?.decoder != decoder
            let caption = RemovalRowState.caption(run: remove.remaking[removal.id], isMissing: facts?.isMissing == true,
                                                  redrewFace: facts?.face != nil, olderDecode: older, isSoft: facts?.isSoft == true,
                                                  isHealed: facts?.isHealed == true)
            return RemovalRowState(id: removal.id, number: index + 1, isOn: removal.isOn, includesEffects: removal.includesEffects,
                                   caption: caption)
        }
        for var row in remove.pending[frame.url] ?? [] {
            row.number = rows.count + 1
            rows.append(row)
        }
        return rows
    }

    func canResetRemovals(_ frame: Frame) -> Bool {
        (!manualAdjustments(for: frame).removals.isEmpty && canAdjust(frame)) || !removalRuns.runs(on: frame.url).isEmpty
    }

    func removalOutline(_ id: UUID, on frame: Frame) -> RemoveCoverage? {
        if let run = removalRuns.run(id), !run.isRemake { return run.frame == frame.url ? run.outline : nil }
        guard let removal = manualAdjustments(for: frame).removals.first(where: { $0.id == id }) else { return nil }
        guard let facts = removalRuns.facts[removal.patch.id], let outline = removalRuns.outlines[removal.patch.id] else {
            readPatchFacts(for: [removal.patch], wantsOutline: true)
            return nil
        }
        guard let box = facts.box, let width = facts.frameWidth, let height = facts.frameHeight, width > 0, height > 0 else { return nil }
        return RemoveCoverage(width: outline.width, height: outline.height, values: outline.values,
                              frame: pictureRect(of: box, frameWidth: width, frameHeight: height, on: frame))
    }

    private func pictureRect(of box: RemovalPatch.Box, frameWidth: Int, frameHeight: Int, on frame: Frame) -> CGRect {
        let plain = CGRect(x: Double(box.x) / Double(frameWidth), y: Double(box.y) / Double(frameHeight),
                           width: Double(box.width) / Double(frameWidth), height: Double(box.height) / Double(frameHeight))
        guard let space = try? MaskSpace(width: frameWidth, height: frameHeight),
              let geometry = removalRuns.work?.geometry(for: frame, lens: lensSettings(for: frame)),
              let remap = LensRemap(from: ResolvedLensCorrection.identity.geometry, to: geometry, extent: space.extent) else { return plain }
        let long = Float(space.longSide), places: [(Float, Float)] = [(0, 0), (0.5, 0), (1, 0), (0, 0.5), (1, 0.5), (0, 1), (0.5, 1), (1, 1)]
        let carried = places.map { place in
            remap.point(MaskPoint(x: (Float(box.x) + place.0 * Float(box.width)) / long, y: (Float(box.y) + place.1 * Float(box.height)) / long))
        }
        let xs = carried.map { CGFloat($0.x / space.extent.x) }, ys = carried.map { CGFloat($0.y / space.extent.y) }
        guard let left = xs.min(), let right = xs.max(), let top = ys.min(), let bottom = ys.max() else { return plain }
        return CGRect(x: left, y: top, width: right - left, height: bottom - top)
    }

    private func readPatchFacts(for refs: [PatchRef], again: Bool = false, wantsOutline: Bool = false) {
        guard !refs.isEmpty, let steps = removalRuns.work else { return }
        let generation = manualGeneration
        for ref in refs where !removalRuns.isReading(ref.id) {
            let known = removalRuns.facts[ref.id]
            guard known == nil || (again && known?.isMissing == true)
                    || (wantsOutline && known?.isMissing != true && removalRuns.outlines[ref.id] == nil) else { continue }
            removalRuns.setReading(Task { [weak self] in
                let patch = await Self.loadPatch(ref, with: steps)
                guard let self, generation == self.manualGeneration else { return }
                self.removalRuns.setReading(nil, for: ref.id)
                if let patch { self.removalRuns.note(patch) } else { self.removalRuns.set(.missing, for: ref.id) }
            }, for: ref.id)
        }
    }

    nonisolated private static func loadPatch(_ ref: PatchRef, with steps: any RemovalSteps) async -> RemovalPatch? {
        try? steps.load(ref)
    }

    func removeTabShown(for frame: Frame) {
        guard actsOnRemove(frame) else { return }
        if remove.frame != frame.url {
            dropRemoveSelection()
            remove.frame = frame.url
        }
        removalRuns.forgetDecoder(for: frame.url)
        guard let steps = removalRuns.work else {
            let none = RemovalEngineState.absent("Remove needs the film previews, which need a stock.")
            if remove.engine != none { remove.engine = none }
            return
        }
        steps.noteUse()
        noteRemoveEngine()
        let generation = manualGeneration
        removalRuns.availabilityTask = Task { [weak self] in
            let availability = await steps.snapAvailability()
            guard let self, !Task.isCancelled, generation == self.manualGeneration else { return }
            if self.remove.selection.snap != availability {
                self.remove.selection.snap = availability
                if availability == .ready { self.readiness.readyFrameAgain() }
            }
        }
        readPatchFacts(for: manualAdjustments(for: frame).removals.map(\.patch), again: true)
    }

    func removeTabHidden() {
        dropRemoveSelection()
        remove.reset()
    }

    private func noteRemoveEngine() {
        guard let steps = removalRuns.work else { return }
        let state = steps.engineState, needsModel = steps.needsModel
        if remove.engine != state { remove.engine = state }
        if remove.needsModel != needsModel { remove.needsModel = needsModel }
    }

    private func writeRemoveSelection(_ change: (inout RemoveSelectionState) -> Void) {
        var selection = remove.selection
        change(&selection)
        if selection != remove.selection { remove.selection = selection }
        removalRuns.noteSelection(canRemove: selection.canRemove)
    }

    private func dropRemoveSelection() {
        removalRuns.sizeTask?.cancel()
        removalRuns.sizeTask = nil
        removalRuns.snapGeneration += 1
        removalRuns.snapTask?.cancel()
        removalRuns.snapTask = nil
        removalRuns.snapsWaiting = 0
        removalRuns.stroke = nil
        removalRuns.snapped = nil
        writeRemoveSelection { selection in
            selection.coverage = nil
            selection.stroke = []
            selection.strokeSubtracts = false
            selection.isSnapping = false
        }
    }

    func removeBrush(_ event: MaskCanvasEvent, on frame: Frame) {
        guard actsOnRemove(frame) else { return }
        switch event.phase {
        case .press:
            if remove.frame != frame.url {
                dropRemoveSelection()
                remove.frame = frame.url
            }
            removalRuns.work?.noteUse()
            removalRuns.stroke = RemovalRuns.Stroke(start: event.point)
            writeRemoveSelection { selection in
                selection.stroke = [event.fractions]
                selection.strokeSubtracts = event.modifiers.contains(RemoveKeys.subtracts)
            }
        case .drag, .release:
            guard var stroke = removalRuns.stroke, remove.frame == frame.url else { return }
            stroke.travel = max(stroke.travel, hypot(event.point.x - stroke.start.x, event.point.y - stroke.start.y))
            if remove.selection.stroke.last != event.fractions { remove.selection.stroke.append(event.fractions) }
            guard event.phase == .release else {
                removalRuns.stroke = stroke
                return
            }
            removalRuns.stroke = nil
            finishRemoveStroke(isClick: stroke.travel <= RemoveKeys.clickTravel, on: frame)
        }
    }

    private func finishRemoveStroke(isClick: Bool, on frame: Frame) {
        let points = remove.selection.stroke, subtracts = remove.selection.strokeSubtracts
        guard let first = points.first else { return }
        let size = RemoveCoverage.paintedSize(for: frame)
        let painted = RemoveCoverage.painted(isClick ? [first] : points, brushSize: remove.brushSize, width: size.width, height: size.height)
        guard remove.selection.snapsToObject, remove.selection.snap == .ready, let steps = removalRuns.work else {
            removalRuns.snapped = nil
            writeRemoveSelection { selection in
                Self.paint(painted, subtracts: subtracts, in: &selection)
                selection.stroke = []
                selection.strokeSubtracts = false
            }
            announceRemoveSize(on: frame)
            return
        }
        let generation = removalRuns.snapGeneration, previous = removalRuns.snapTask, lens = lensSettings(for: frame)
        removalRuns.snapsWaiting += 1
        writeRemoveSelection { $0.isSnapping = true }
        removalRuns.snapTask = Task { [weak self] in
            await previous?.value
            guard let self, generation == self.removalRuns.snapGeneration else { return }
            var asked: RemovalRuns.Snapped?
            if !subtracts {
                let prompt: ObjectSelector.Prompt? = isClick ? .point(x: Float(first.x), y: Float(first.y))
                    : painted.map { .scribble(width: $0.width, height: $0.height, coverage: $0.values) }
                asked = prompt.map { RemovalRuns.Snapped(prompt: $0, before: self.remove.selection.coverage) }
            } else if var last = self.removalRuns.snapped {
                last.excluded += isClick ? [first] : Self.sampled(points, count: RemoveKeys.excludedPoints)
                asked = last
            }
            var found: RemoveCoverage?
            if let asked {
                found = (try? await steps.snap(asked.prompt, excluded: asked.excluded, on: frame, lens: lens)).map { RemoveCoverage($0) }
                guard generation == self.removalRuns.snapGeneration else { return }
            }
            self.removalRuns.snapsWaiting -= 1
            let last = self.removalRuns.snapsWaiting == 0
            self.writeRemoveSelection { selection in
                if let asked, let found, !found.isEmpty {
                    selection.coverage = asked.before.map { $0.adding(found) } ?? found
                    self.removalRuns.snapped = asked
                } else {
                    Self.paint(painted, subtracts: subtracts, in: &selection)
                    self.removalRuns.snapped = nil
                }
                if last {
                    selection.isSnapping = false
                    if self.removalRuns.stroke == nil {
                        selection.stroke = []
                        selection.strokeSubtracts = false
                    }
                }
            }
            if last { self.announceRemoveSize(on: frame) }
        }
    }

    private func announceRemoveSize(on frame: Frame) {
        removalRuns.sizeTask?.cancel()
        removalRuns.sizeTask = nil
        guard let selection = remove.selection.coverage?.selection, let steps = removalRuns.work else { return }
        let lens = lensSettings(for: frame)
        removalRuns.sizeTask = Task.detached(priority: .utility) {
            guard let picture = try? await steps.frame(frame, lens: lens), !Task.isCancelled,
                  let plan = try? steps.plan(selection, on: picture), !Task.isCancelled else { return }
            let size = RemovalPipeline.workingSize(width: plan.box.width, height: plan.box.height)
            steps.prepareSize(width: size.width, height: size.height)
        }
    }

    private static func paint(_ painted: RemoveCoverage?, subtracts: Bool, in selection: inout RemoveSelectionState) {
        guard let painted else { return }
        if subtracts {
            selection.coverage = selection.coverage?.subtracting(painted)
        } else {
            selection.coverage = selection.coverage?.adding(painted) ?? painted
        }
    }

    private static func sampled(_ points: [CGPoint], count: Int) -> [CGPoint] {
        guard points.count > count, count > 1 else { return points }
        return (0..<count).map { points[$0 * (points.count - 1) / (count - 1)] }
    }

    func clearRemoveSelection() {
        dropRemoveSelection()
    }

    func setRemoveSnapsToObject(_ snaps: Bool) {
        if !snaps { removalRuns.snapped = nil }
        writeRemoveSelection { $0.snapsToObject = snaps }
    }

    func commitRemoval(on frame: Frame) {
        guard actsOnRemove(frame), remove.frame == frame.url, remove.selection.canRemove, canAdjust(frame),
              let coverage = remove.selection.coverage, let steps = removalRuns.work else { return }
        guard let selection = coverage.selection else {
            dropRemoveSelection()
            return
        }
        if case .absent(let why) = steps.engineState {
            noteRemoveEngine()
            if steps.needsModel { showRemoveModel() } else { sayRemovalFailed(why) }
            return
        }
        guard manualAdjustments(for: frame).removals.count + (remove.pending[frame.url]?.count ?? 0) < Removal.limit else {
            sayRemovalFailed("A frame holds at most \(Removal.limit) removals.")
            return
        }
        startRemovalRun(.selection(selection), id: UUID(), outline: coverage, better: false, on: frame)
        dropRemoveSelection()
    }

    func remakeRemoval(_ id: UUID, better: Bool, on frame: Frame) {
        guard actsOnRemove(frame), canAdjust(frame), removalRuns.run(id) == nil, let steps = removalRuns.work,
              let removal = manualAdjustments(for: frame).removals.first(where: { $0.id == id }),
              removalRuns.facts[removal.patch.id]?.isMissing != true else { return }
        if case .absent(let why) = steps.engineState {
            noteRemoveEngine()
            if steps.needsModel { showRemoveModel() } else { remove.remaking[id] = .failed(why) }
            return
        }
        startRemovalRun(.retrying(removal.patch), id: id, outline: nil, better: better, on: frame)
    }

    private func openingCaption(behindAnother: Bool, steps count: Int) -> RemovalRowState.Caption {
        guard !behindAnother, let state = removalRuns.work?.engineState else { return .queued }
        switch state {
        case .ready: return isDeveloping ? .waitingForDevelop : .removing(step: 0, of: count)
        case .running: return .queued
        default: return RemovalRowState.caption(for: .waiting(state, forDevelop: isDeveloping))
        }
    }

    private func setRemovalCaption(_ caption: RemovalRowState.Caption, for run: RemovalRuns.Run) {
        if run.isRemake {
            if remove.remaking[run.id] != caption { remove.remaking[run.id] = caption }
        } else if var rows = remove.pending[run.frame], let index = rows.firstIndex(where: { $0.id == run.id }), rows[index].caption != caption {
            rows[index].caption = caption
            remove.pending[run.frame] = rows
        }
    }

    private func endRemovalRun(_ run: RemovalRuns.Run) {
        guard removalRuns.isCurrent(run.id, run.token) else { return }
        removalRuns.end(run.id)
        if run.isRemake {
            remove.remaking[run.id] = nil
        } else if let rows = remove.pending[run.frame] {
            let left = rows.filter { $0.id != run.id }
            remove.pending[run.frame] = left.isEmpty ? nil : left
        }
        noteRemoveEngine()
    }

    private func startRemovalRun(_ source: RemovalRequest.Source, id: UUID, outline: RemoveCoverage?, better: Bool, on frame: Frame) {
        guard let steps = removalRuns.work, let stamp = manualReadySources[frame.url]?.source else { return }
        let isRemake = if case .retrying = source { true } else { false }
        let count = better ? RemovalJob.betterSteps : RemovalJob.defaultSteps
        let guidance = better ? RemovalJob.betterGuidance : RemovalJob.defaultGuidance
        let previous = removalRuns.last(on: frame.url), behind = !removalRuns.runs(on: frame.url).isEmpty
        let selectionLens = isRemake ? nil : lensSettings(for: frame)
        let run = RemovalRuns.Run(id: id, frame: frame.url, stamp: stamp, isRemake: isRemake, selectionLens: selectionLens, outline: outline)
        removalRuns.begin(run)
        let caption = openingCaption(behindAnother: behind, steps: count)
        if isRemake {
            remove.remaking[id] = caption
        } else {
            remove.pending[frame.url, default: []].append(RemovalRowState(id: id, number: 0, isPending: true, caption: caption))
        }
        let generation = manualGeneration
        let task = Task { [weak self] in
            await previous?.value
            guard let self else { return }
            defer { self.removalRuns.finished(run.token, on: frame.url) }
            guard generation == self.manualGeneration, self.removalRuns.isCurrent(id, run.token) else { return }
            await self.makeRemoval(run, source: source, steps: count, guidance: guidance, better: better, with: steps, generation: generation)
        }
        removalRuns.setTask(task, for: id)
    }

    private func makeRemoval(_ run: RemovalRuns.Run, source: RemovalRequest.Source, steps count: Int, guidance: Float, better: Bool,
                             with steps: any RemovalSteps, generation: UUID) async {
        func isCurrent() -> Bool { generation == manualGeneration && removalRuns.isCurrent(run.id, run.token) }
        guard let frame = roll?.frames.first(where: { $0.url == run.frame }) else { return endRemovalRun(run) }
        let lens = manualAdjustments(for: frame).lens
        var earlier = lens
        if run.isRemake {
            guard let index = lens.removals.firstIndex(where: { $0.id == run.id }),
                  let before = try? lens.settingRemovals(Array(lens.removals[..<index])) else { return endRemovalRun(run) }
            earlier = before
        }
        setRemovalCaption(openingCaption(behindAnother: false, steps: count), for: run)
        guard SourceStamp.of(frame.url) == run.stamp else {
            return removalFailed(run, why: "The RAW changed while the object was being removed.")
        }
        let request = RemovalRequest(frame: frame, stamp: run.stamp, shown: run.selectionLens ?? lensSettings(for: frame), lens: earlier,
                                     source: source, steps: count, guidance: guidance,
                                     seed: UInt64.random(in: 0...UInt64.max), faces: analysis(for: frame)?.faces ?? [])
        let patch: RemovalPatch
        do {
            patch = try await steps.patch(for: request) { [weak self] progress in
                await self?.removalProgressed(progress, run: run)
            }
        } catch {
            guard isCurrent() else { return }
            if error is CancellationError || Task.isCancelled { return endRemovalRun(run) }
            return removalFailed(run, why: error.localizedDescription)
        }
        guard isCurrent(), !Task.isCancelled else { return }
        removalRuns.note(patch)
        while manualGestures[frame.url] != nil {
            await removalRuns.waitForGesture(on: frame.url)
            guard isCurrent(), !Task.isCancelled else { return }
        }
        guard let current = roll?.frames.first(where: { $0.url == run.frame }) else { return endRemovalRun(run) }
        guard SourceStamp.of(run.frame) == run.stamp else { return removalFailed(run, why: "The RAW changed while the object was being removed.") }
        takeRemoval(patch.ref, from: run, better: better, on: current)
    }

    private func removalProgressed(_ progress: RemovalQueue.Progress, run: RemovalRuns.Run) {
        guard removalRuns.isCurrent(run.id, run.token) else { return }
        setRemovalCaption(RemovalRowState.caption(for: progress), for: run)
        noteRemoveEngine()
    }

    private func takeRemoval(_ patch: PatchRef, from run: RemovalRuns.Run, better: Bool, on frame: Frame) {
        let removals = manualAdjustments(for: frame).removals
        var next = removals
        let actionName: String
        if run.isRemake {
            guard let index = removals.firstIndex(where: { $0.id == run.id }) else { return endRemovalRun(run) }
            next[index] = removals[index].replacingPatch(patch)
            actionName = better ? "Remove Object Better" : "Remove Object Again"
        } else {
            next.append(Removal(id: run.id, patch: patch))
            actionName = "Remove Object"
        }
        guard next != removals else { return endRemovalRun(run) }
        guard canAdjust(frame) else { return removalFailed(run, why: "The frame cannot be adjusted now.") }
        guard setRemovals(next, for: frame, actionName: actionName) else {
            return removalFailed(run, why: "The removal could not be added to the frame’s adjustments.")
        }
        endRemovalRun(run)
        announce(run.isRemake ? "Object removed again" : "Object removed")
    }

    private func removalFailed(_ run: RemovalRuns.Run, why: String) {
        guard removalRuns.isCurrent(run.id, run.token) else { return }
        endRemovalRun(run)
        if run.isRemake {
            remove.remaking[run.id] = .failed(why)
            announce(RemovalRowState.Caption.failed(why).text)
            return
        }
        if let outline = run.outline, remove.frame == run.frame, remove.selection.coverage == nil, remove.selection.stroke.isEmpty,
           !remove.selection.isSnapping, removalRuns.stroke == nil {
            writeRemoveSelection { $0.coverage = outline }
        }
        sayRemovalFailed(why)
    }

    private func sayRemovalFailed(_ why: String) {
        showClipboardNotice(ClipboardNotice(kind: .failed, text: "Could not remove the object", details: [why]))
    }

    func cancelRemoval(_ id: UUID, on frame: Frame) {
        guard let run = removalRuns.run(id), run.frame == frame.url else { return }
        run.task?.cancel()
        endRemovalRun(run)
    }

    @discardableResult
    func cancelNewestRemoval(on frame: Frame) -> Bool {
        guard let newest = removalRuns.runs(on: frame.url).last else { return false }
        cancelRemoval(newest.id, on: frame)
        return true
    }

    func cancelRemovals(on frame: URL) {
        for run in removalRuns.runs(on: frame) {
            run.task?.cancel()
            endRemovalRun(run)
        }
    }

    func removalsSettled(on frames: Set<URL>? = nil) async {
        var awaited: [Task<Void, Never>] = []
        while true {
            let tasks = removalRuns.tasks(on: frames).filter { !awaited.contains($0) }
            guard !tasks.isEmpty else { return }
            for task in tasks { await task.value }
            awaited += tasks
        }
    }

    @discardableResult
    private func setRemovals(_ removals: [Removal], for frame: Frame, actionName: String) -> Bool {
        guard let values = try? manualAdjustments(for: frame).settingRemovals(removals), canAdjust(frame) else { return false }
        let light = withClosedManualUndoGroup {
            let light = manualGestures[frame.url] != nil ? endGestures(on: [frame], resumingLight: false) : nil
            beginManualGesture(for: frame)
            setManualAdjustments(values, for: frame)
            endManualGesture(for: frame, actionName: actionName)
            return light
        }
        resumeLightAdjusting(on: light)
        if manualEdits[frame.url] == nil { isComparingAuto = false }
        return manualAdjustments(for: frame).removals == removals
    }

    private func changeRemoval(_ id: UUID, on frame: Frame, actionName: String, _ change: (Removal) -> Removal) {
        guard actsOnRemove(frame) else { return }
        let removals = manualAdjustments(for: frame).removals
        guard let index = removals.firstIndex(where: { $0.id == id }) else { return }
        var next = removals
        next[index] = change(removals[index])
        guard next != removals else { return }
        setRemovals(next, for: frame, actionName: actionName)
    }

    func setRemoval(_ id: UUID, isOn: Bool, on frame: Frame) {
        changeRemoval(id, on: frame, actionName: isOn ? "Turn Removal On" : "Turn Removal Off") { $0.setting(isOn: isOn) }
    }

    func setRemoval(_ id: UUID, includesEffects: Bool, on frame: Frame) {
        changeRemoval(id, on: frame, actionName: includesEffects ? "Include Shadow and Reflections" : "Exclude Shadow and Reflections") {
            $0.setting(includesEffects: includesEffects)
        }
    }

    func deleteRemoval(_ id: UUID, on frame: Frame) {
        guard actsOnRemove(frame) else { return }
        let removals = manualAdjustments(for: frame).removals
        guard removals.contains(where: { $0.id == id }) else { return }
        guard setRemovals(removals.filter { $0.id != id }, for: frame, actionName: "Delete Removal") else { return }
        cancelRemoval(id, on: frame)
        remove.remaking[id] = nil
        if remove.hovered == id { remove.hovered = nil }
    }

    func resetRemovals(for frame: Frame) {
        guard actsOnRemove(frame) else { return }
        cancelRemovals(on: frame.url)
        let removals = manualAdjustments(for: frame).removals
        guard !removals.isEmpty, setRemovals([], for: frame, actionName: "Reset Removals") else { return }
        for removal in removals { remove.remaking[removal.id] = nil }
        remove.hovered = nil
    }

    func showRemovalFace(_ id: UUID, on frame: Frame) {
        guard frame.url == shownFrame?.url, let room = frameZoomRoom,
              let removal = manualAdjustments(for: frame).removals.first(where: { $0.id == id }),
              let face = removalRuns.facts[removal.patch.id]?.face, face.count == 4, face.allSatisfy(\.isFinite) else { return }
        var zoom = frameZoom.actualSize(around: CGPoint(x: room.area.width / 2, y: room.area.height / 2), in: room)
        var center = CGPoint(x: CGFloat(face[0] + face[2] / 2), y: CGFloat(face[1] + face[3] / 2))
        let geometry = geometrySettings(for: frame)
        if !geometry.isIdentity {
            let (width, height) = FrameAspect.sourceDimensions(for: frame)
            if let resolved = try? ResolvedGeometry(geometry, sourceWidth: width, sourceHeight: height, applyCrop: true), !resolved.isIdentity {
                let mapped = GeometryCoverageWarp.outputNormalized(forSourceNormalized: center, resolved: resolved)
                if mapped.x.isFinite && mapped.y.isFinite { center = mapped }
            }
        }
        let x = center.x - 0.5, y = center.y - 0.5
        zoom.offset = CGSize(width: -x * room.fitted.width * zoom.scale, height: -y * room.fitted.height * zoom.scale)
        zoom = zoom.clamped(in: room).settled(in: room)
        withAnimation(NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? nil : Graphite.Motion.glide) { frameZoom = zoom }
    }

    var removeModelFolders: RemoveModelFolders {
        RemoveModelFolders(bundled: MaskModels.bundledDirectory, downloaded: downloadedModelsFolder)
    }

    var removeModelInstallState: RemoveModelInstallState {
        let version = removalRuns.modelsVersion
        if let override = removeModelInstallStateOverride { return override() }
        if let cached = cachedRemoveModelInstallState, cached.version == version { return cached.state }
        let state = removeModelFolders.state
        cachedRemoveModelInstallState = (version, state)
        return state
    }

    func showRemoveModel() {
        quickDevelop = nil
        endMerge()
        maskEditor.isPickerOpen = false
        maskModels.close()
        removeModel.show()
    }

    func showRemoveModelLicences() {
        quickDevelop = nil
        endMerge()
        maskEditor.isPickerOpen = false
        maskModels.close()
        removeModel.showLicences()
    }

    func removeModelChanged() {
        removalRuns.modelsChanged()
        guard let steps = removalRuns.steps else { return }
        let generation = manualGeneration
        removalRuns.modelTask = Task { [weak self] in
            await steps.forgetEngine()
            self?.readiness.engineForgotten()
            guard let self, generation == self.manualGeneration else { return }
            if self.isRemoveTabShown { steps.noteUse() }
            self.noteRemoveEngine()
        }
    }

    func sweepRemoveModelStaging() async {
        guard !removeModel.isRunning else { return }
        let folder = downloadedModelsFolder
        let task = Task.detached(priority: .utility) { RemoveModelPack.sweepStaging(in: folder) }
        removeModelStagingSweep = task
        await task.value
        removeModelStagingSweep = nil
    }

    var canRemoveRemoveModel: Bool {
        removeModelInstallState.canRemove && !removeModel.isRunning && !isRemovingRemoveModel && removalRuns.busyFrames.isEmpty
    }

    func removeDownloadedRemoveModel() async {
        guard canRemoveRemoveModel else { return }
        isRemovingRemoveModel = true
        removeModelRemovalError = nil
        readiness.refresh()
        let task = Task { @MainActor in
            await removeModelStagingSweep?.value
            guard !removeModel.isRunning else { return }
            let folders = removeModelFolders, support = recipeLibrary.deletingLastPathComponent(), remover = removeModelRemover
            await removalRuns.steps?.forgetEngine()
            do {
                try await Task.detached(priority: .userInitiated) { try await remover(folders, support) }.value
                removeModel.resetAfterRemoval()
            } catch {
                removeModelRemovalError = "Could not delete Remove’s model: \(error.localizedDescription)"
            }
            removeModelChanged()
        }
        removeModelRemovalTask = task
        await task.value
        removeModelRemovalTask = nil
        isRemovingRemoveModel = false
    }

    func clearRemoveSession() {
        removalRuns.reset()
        undoPatches = []
        remove.pending = [:]
        remove.remaking = [:]
        remove.reset()
    }

    func forgetRemovals(_ url: URL) {
        cancelRemovals(on: url)
        removalRuns.gestureEnded(on: url)
        remove.pending[url] = nil
        if remove.frame == url { removeTabHidden() }
    }

    func removalsYieldToDevelop() async {
        readiness.letGo()
        await removalRuns.steps?.developWillStart()
    }

    func removalsResumeAfterDevelop() {
        removalRuns.steps?.developDidEnd()
    }

    private static let removeLog = Logger(subsystem: "camera.argent.Argent", category: "remove")

    func missingPatchIssue(for frame: Frame) -> String? {
        removalRows(for: frame).contains { $0.caption == .missing }
            ? "This frame’s adjustments are not saved: a removal’s pixels are missing. Delete the removal, or put its .argentpatches pack back beside the RAW."
            : nil
    }

    var isUnsavedForMissingPatches: Bool {
        (roll?.frames ?? []).contains { maskSeedUnsaved.contains($0.url) && missingPatchIssue(for: $0) != nil }
    }

    var patchesInUse: Set<PatchID> {
        let edits = Array(manualEdits.values) + Array(heldManualEdits.values)
        return undoPatches.union(edits.flatMap(\.adjustments.removals).map(\.patch.id))
    }

    @discardableResult
    func sweepPatches(now: Date = Date()) async -> PatchStore.Sweep {
        let keeping = patchesInUse, library = recipeLibrary
        let sweep = await Task.detached(priority: .utility) { PatchStore.sweep(library: library, keeping: keeping, now: now) }.value
        if let skipped = sweep.skipped {
            Self.removeLog.error("removals' patches not swept: \(skipped, privacy: .public)")
        } else if !sweep.removed.isEmpty {
            Self.removeLog.info("removals' patches swept: \(sweep.removed.count) files no edit names")
        }
        return sweep
    }
}

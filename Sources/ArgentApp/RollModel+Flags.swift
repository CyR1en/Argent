import AppKit
import ArgentRoll
import Foundation
import Observation
import os

enum FlagFilter: String, CaseIterable, Identifiable, Sendable {
    case all, flagged, unflagged

    var id: Self { self }

    var title: String {
        switch self {
        case .all: "All Frames"
        case .flagged: "Flagged"
        case .unflagged: "Unflagged"
        }
    }

    var symbol: String {
        switch self {
        case .all: "line.3.horizontal.decrease.circle"
        case .flagged: "flag.fill"
        case .unflagged: "flag.slash"
        }
    }

    func shows(flagged: Bool) -> Bool {
        switch self {
        case .all: true
        case .flagged: flagged
        case .unflagged: !flagged
        }
    }
}

struct SelectionFlag: Equatable {
    var isSelected = false
    var isSeveral = false
    var canChangeFrames = false
    var isKnown = false
    var isFlagged = false
    var canCopy = false
    var canPaste = false
    var canMatchSceneColor = false
    var canClearSceneColorMatch = false
    var pasteOnly: AdjustmentParts = []
    var canDevelopFrame = false
    var hasDevelopedFile = false
}

struct FrameFlagUpdate {
    let frame: Frame
    let identity: FlagRecord.Entry
    let isOn: Bool

    var reversed: Self { Self(frame: frame, identity: identity, isOn: !isOn) }
}

extension RollModel {
    nonisolated private static let flagLog = Logger(subsystem: "camera.argent.Argent", category: "flags")

    nonisolated static let unsavedFlagsLine = "This roll’s flags cannot be saved: its flags file is not one this version of Argent can read. Flags change until the roll closes."

    func isFlagged(_ frame: Frame) -> Bool { flagged[frame.url] != nil }

    func isShown(_ frame: Frame) -> Bool { flagFilter.shows(flagged: isFlagged(frame)) }

    var shownFrames: [Frame] {
        guard let roll else { return [] }
        return flagFilter == .all ? roll.frames : roll.frames.filter(isShown)
    }

    var flaggedCount: Int { roll?.frames.count(where: isFlagged) ?? 0 }

    func flagIdentity(_ frame: Frame) -> FlagRecord.Entry? {
        sourceStamp(for: frame).map { FlagRecord.Entry(frame, byteCount: Int($0.size)) }
    }

    var canChangeFlags: Bool { !isScanning && !isQuitting && frameMove == nil }

    func areAllFlagged(_ frames: [Frame]) -> Bool {
        let flaggable = frames.filter { flagIdentity($0) != nil }
        return !flaggable.isEmpty && flaggable.allSatisfy(isFlagged)
    }

    func canFlag(_ frame: Frame) -> Bool { canChangeFlags && flagIdentity(frame) != nil }

    func flagSelection(_ event: NSEvent?) {
        if let event, event.type == .keyDown, event.isARepeat { return }
        let frames = selectedFrames
        guard frames.count > 1 else {
            frames.first.map(toggleFlag)
            return
        }
        setFlag(!areAllFlagged(frames), for: frames)
    }

    func toggleFlag(_ frame: Frame) { setFlag(!isFlagged(frame), for: frame) }

    func setFlag(_ isOn: Bool, for frame: Frame) {
        guard let current = roll?.frames.first(where: { $0.url == frame.url }), canFlag(current), isOn != isFlagged(current),
              let identity = flagIdentity(current) else { return }
        withClosedManualUndoGroup {
            registerFlagUndo(!isOn, for: current)
            writeFlags([FrameFlagUpdate(frame: current, identity: identity, isOn: isOn)])
        }
    }

    func setFlag(_ isOn: Bool, for frames: [Frame]) {
        guard frames.count != 1 else { return setFlag(isOn, for: frames[0]) }
        guard let roll, canChangeFlags else { return }
        let wanted = Set(frames.map(\.url))
        let changing = roll.frames.filter { wanted.contains($0.url) && isOn != isFlagged($0) }
            .compactMap { frame in flagIdentity(frame).map { FrameFlagUpdate(frame: frame, identity: $0, isOn: isOn) } }
        guard !changing.isEmpty else { return }
        withClosedManualUndoGroup {
            registerFlagsUndo(!isOn, for: changing.map(\.frame.url))
            writeFlags(changing)
        }
    }

    func flagChangesWouldMoveSelection(_ updates: [FrameFlagUpdate]) -> Bool {
        guard !updates.isEmpty, flagFilter != .all, !isFrameOpen else { return false }
        if selection != nil {
            return updates.contains { selected.contains($0.frame.id) && !flagFilter.shows(flagged: $0.isOn) }
        }
        let proposed = Dictionary(uniqueKeysWithValues: updates.map { ($0.frame.url, $0.isOn) })
        return roll?.frames.contains { flagFilter.shows(flagged: proposed[$0.url] ?? isFlagged($0)) } == true
    }

    func writeFlags(_ updates: [FrameFlagUpdate], onSave: (@Sendable (Bool) -> Void)? = nil) {
        let changing = updates.filter { isFlagged($0.frame) != $0.isOn }
        guard !changing.isEmpty else {
            onSave?(true)
            return
        }
        var flags = flagged
        for update in changing {
            flags[update.frame.url] = update.isOn ? update.identity : nil
            otherFlags.removeAll { $0.matches(update.identity) }
        }
        flagged = flags
        for update in changing { recordAgentFrameChange(for: update.frame) }
        if flagFilter != .all { shownFramesChanged() }
        saveFlags(onSave: onSave)
    }

    private func registerFlagsUndo(_ wasOn: Bool, for urls: [URL]) {
        guard let undo = manualUndoManager, undo.isUndoRegistrationEnabled, let folder = roll?.folder else { return }
        undo.registerUndo(withTarget: self) { target in
            MainActor.assumeIsolated {
                guard target.roll?.folder == folder, let frames = target.roll?.frames.filter({ urls.contains($0.url) }) else { return }
                target.setFlag(wasOn, for: frames)
            }
        }
        if !undo.isUndoing, !undo.isRedoing { undo.setActionName("\(wasOn ? "Unflag" : "Flag") \(Self.framesTitle(urls.count))") }
    }

    private func registerFlagUndo(_ wasOn: Bool, for frame: Frame) {
        guard let undo = manualUndoManager, undo.isUndoRegistrationEnabled, let folder = roll?.folder else { return }
        let url = frame.url
        undo.registerUndo(withTarget: self) { target in
            MainActor.assumeIsolated { target.restoreFlag(wasOn, url: url, folder: folder) }
        }
        if !undo.isUndoing, !undo.isRedoing { undo.setActionName(wasOn ? "Unflag" : "Flag") }
    }

    private func restoreFlag(_ isOn: Bool, url: URL, folder: URL) {
        guard roll?.folder == folder, let frame = roll?.frames.first(where: { $0.url == url }) else { return }
        setFlag(isOn, for: frame)
        guard !isFrameOpen, isFlagged(frame) == isOn, isShown(frame) else { return }
        selection = frame.id
        selectionAnchor = nil
    }

    var canChangeFilter: Bool { roll != nil }

    func showFrames(_ filter: FlagFilter) {
        guard canChangeFilter else { return }
        flagFilter = filter
    }

    var paletteFrame: Frame? {
        if let selectedFrame { return selectedFrame }
        guard let roll else { return nil }
        if let anchor = selectionAnchor, roll.frames.indices.contains(anchor) { return roll.frames[anchor] }
        return roll.frames.first
    }

    func framesAround(_ frame: Frame) -> (ahead: Frame?, behind: Frame?) {
        guard let roll else { return (nil, nil) }
        func neighbour(_ offset: Int) -> Frame? {
            guard let id = shownFrame(from: frame.id, by: offset), id != frame.id, roll.frames.indices.contains(id) else { return nil }
            return roll.frames[id]
        }
        return (neighbour(travel), neighbour(-travel))
    }

    func noteSelectionFlag() {
        let now = selectionFacts()
        if now != selectionFlag { selectionFlag = now }
    }

    func followSelectionFlag() {
        let now = withObservationTracking { selectionFacts() } onChange: { [weak self] in
            Task { @MainActor [weak self] in self?.followSelectionFlag() }
        }
        if now != selectionFlag { selectionFlag = now }
    }

    private func selectionFacts() -> SelectionFlag {
        guard let frame = selectedFrame else { return SelectionFlag() }
        let frames = selectedFrames
        guard frames.count > 1 else {
            return SelectionFlag(isSelected: true, canChangeFrames: canChangeFrames([frame]),
                                 isKnown: flagIdentity(frame) != nil, isFlagged: isFlagged(frame),
                                 canCopy: canCopyAdjustments(from: frame), canPaste: canPasteAdjustments(to: frame),
                                 canClearSceneColorMatch: canClearSceneColorMatch([frame]),
                                 pasteOnly: AdjustmentParts(AdjustmentParts.each.filter { canPasteAdjustments(to: frame, parts: $0) }),
                                 canDevelopFrame: canDevelopFrame(frame), hasDevelopedFile: hasDevelopedRecord(for: frame))
        }
        return SelectionFlag(isSelected: true, isSeveral: true, canChangeFrames: canChangeFrames(frames),
                             isKnown: frames.contains { flagIdentity($0) != nil }, isFlagged: areAllFlagged(frames),
                             canCopy: canCopyAdjustments(from: frame), canPaste: canPasteAdjustments(to: frames),
                             canMatchSceneColor: canMatchSceneColor(frames), canClearSceneColorMatch: canClearSceneColorMatch(frames),
                             pasteOnly: AdjustmentParts(AdjustmentParts.each.filter { canPasteAdjustments(to: frames, parts: $0) }),
                             canDevelopFrame: canDevelop(frames), hasDevelopedFile: frames.contains(where: hasDevelopedRecord))
    }

    func restoreFlags(_ stored: FlagStore.Stored, identities: [URL: FlagRecord.Entry]) {
        switch stored {
        case .record(let record):
            (flagged, otherFlags) = record.matched(to: identities)
            areFlagsUnsaved = false
        case .none:
            (flagged, otherFlags) = ([:], [])
            areFlagsUnsaved = false
        case .unreadable, .future:
            (flagged, otherFlags) = ([:], [])
            areFlagsUnsaved = true
            message = Self.unsavedFlagsLine
        }
    }

    func refreshFlags(_ urls: some Collection<URL>) {
        guard let roll, !(flagged.isEmpty && otherFlags.isEmpty) else { return }
        var changed = false
        for url in urls {
            guard let frame = roll.frames.first(where: { $0.url == url }) else { continue }
            let before = flagged[url]
            let identity = flagIdentity(frame)
            if let entry = flagged[url], identity.map(entry.matches) != true {
                flagged[url] = nil
                otherFlags.append(entry)
                changed = true
            }
            if flagged[url] == nil, let identity, let kept = otherFlags.firstIndex(where: { $0.matches(identity) }) {
                flagged[url] = otherFlags.remove(at: kept)
                changed = true
            }
            if flagged[url] != before { recordAgentFrameChange(for: frame) }
        }
        if changed, flagFilter != .all { shownFramesChanged() }
    }

    func saveFlags(onSave: (@Sendable (Bool) -> Void)? = nil) {
        guard let roll else {
            onSave?(false)
            return
        }
        guard !areFlagsUnsaved else {
            message = Self.unsavedFlagsLine
            onSave?(false)
            return
        }
        let record = FlagRecord(frames: otherFlags + roll.frames.compactMap { flagged[$0.url] })
        let store = flagStore, folder = roll.folder, previous = flagSave
        flagSave = Task.detached(priority: .utility) {
            await previous?.value
            var saved = false
            defer { onSave?(saved) }
            do {
                guard try store.save(record, for: folder) else {
                    Self.flagLog.notice("left a flags file this build cannot read for \(folder.lastPathComponent, privacy: .public)")
                    await self.flagsNotSaved(Self.unsavedFlagsLine, folder: folder, refused: true)
                    return
                }
                saved = true
            } catch {
                Self.flagLog.error("flags not kept: \(error.localizedDescription, privacy: .public)")
                await self.flagsNotSaved("Could not save this roll’s flags: \(error.localizedDescription)", folder: folder, refused: false)
            }
        }
    }

    private func flagsNotSaved(_ line: String, folder: URL, refused: Bool) {
        guard roll?.folder == folder else { return }
        if refused { areFlagsUnsaved = true }
        message = line
    }

    func shownFramesChanged() {
        keepSelectionShown()
        if developPhase == .done { developPhase = .idle }
    }

    func keepSelectionShown(nearest: Bool = false) {
        guard !isFrameOpen, let roll else { return }
        let shown = shownFrames
        guard let anchor = selection ?? selectionAnchor else {
            selection = shown.first?.id
            return
        }
        if roll.frames.indices.contains(anchor), isShown(roll.frames[anchor]) {
            if selection != anchor { selection = anchor }
            selectionAnchor = nil
            keepSelectedShown()
            return
        }
        let after = shown.first { $0.id > anchor }, before = shown.last { $0.id < anchor }
        var target = after ?? before
        if nearest, let after, let before, anchor - before.id < after.id - anchor { target = before }
        selection = target?.id
        selectionAnchor = target == nil ? anchor : nil
    }

    func shownFrame(from id: Frame.ID?, by offset: Int) -> Frame.ID? {
        let shown = shownFrames
        guard !shown.isEmpty else { return nil }
        let current = id ?? shown[0].id
        let index: Int
        if let position = shown.firstIndex(where: { $0.id == current }) {
            index = position + offset
        } else if offset > 0, let after = shown.firstIndex(where: { $0.id > current }) {
            index = after + offset - 1
        } else if offset < 0, let before = shown.lastIndex(where: { $0.id < current }) {
            index = before + offset + 1
        } else {
            return nil
        }
        return shown[min(max(index, 0), shown.count - 1)].id
    }

    func canStep(by offset: Int) -> Bool {
        guard let target = shownFrame(from: selection, by: offset) else { return false }
        return target != selection
    }

    func shownPosition(of frame: Frame) -> String {
        guard let roll else { return "" }
        guard flagFilter != .all else { return "\(frame.id + 1) of \(roll.frames.count)" }
        let shown = shownFrames
        guard let position = shown.firstIndex(where: { $0.id == frame.id }) else { return isFlagged(frame) ? "Flagged" : "Not flagged" }
        return "\(position + 1) of \(shown.count)"
    }

    var shownCountText: String {
        let total = roll?.frames.count ?? 0
        let frames = total == 1 ? "1 frame" : "\(total) frames"
        let selected = selectedCountText.map { " · \($0)" } ?? ""
        guard flagFilter != .all else { return frames + selected }
        return "\(flagFilter.title) · \(shownFrames.count) of \(frames)" + selected
    }
}

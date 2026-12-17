import AppKit
import ArgentRoll
import Foundation

extension RollModel {
    var selectedFrames: [Frame] {
        guard selected.count > 1, let roll else { return selectedFrame.map { [$0] } ?? [] }
        return roll.frames.filter { selected.contains($0.id) }
    }

    var hasSeveralSelected: Bool { selected.count > 1 }

    func isSelected(_ frame: Frame) -> Bool { selected.contains(frame.id) }

    func framesActedOn(from frame: Frame) -> [Frame] {
        selected.count > 1 && selected.contains(frame.id) ? selectedFrames : [frame]
    }

    private var shownIDs: [Frame.ID] { shownFrames.map(\.id) }

    func select(_ frame: Frame, _ click: SelectionClick = .alone) {
        guard !isFrameOpen, click != .alone, isShown(frame), selection != nil else {
            selection = frame.id
            return
        }
        let shown = shownIDs
        changeSelection { click == .toggle ? $0.toggle(frame.id, in: shown) : $0.selectRange(to: frame.id, in: shown) }
    }

    func extendSelection(by offset: Int) {
        guard !isFrameOpen, let target = shownFrame(from: selection, by: offset) else { return }
        let shown = shownIDs
        changeSelection { $0.selectRange(to: target, in: shown) }
    }

    func extendSelection(toLast last: Bool) {
        let shown = shownIDs
        guard !isFrameOpen, let target = last ? shown.last : shown.first else { return }
        changeSelection { $0.selectRange(to: target, in: shown) }
    }

    var canSelectAll: Bool {
        !isFrameOpen && (workspacePage == .roll || workspacePage == .develop) && !shownFrames.isEmpty
    }

    func selectAllShown() {
        guard canSelectAll else { return }
        let shown = shownIDs
        changeSelection { $0.selectAll(in: shown) }
    }

    func collapseSelection() {
        changeSelection { $0.collapse() }
    }

    func keepSelectedShown() {
        guard selected.count > 1 else { return }
        let shown = shownIDs
        changeSelection { $0.keep(in: shown) }
    }

    var selectedCountText: String? {
        selected.count > 1 ? "\(selected.count) selected" : nil
    }

    func pasteAdjustments(to frames: [Frame], parts: AdjustmentParts = .all) {
        guard frames.count > 1 else {
            frames.first.map { pasteAdjustments(to: $0, parts: parts) }
            return
        }
        guard canPasteAdjustments(to: frames, parts: parts), let clipboard = adjustmentsClipboard else { return }
        let targets = frames.filter { $0.url != clipboard.source }
        guard !targets.isEmpty else { return }
        paste(clipboard, parts: parts, to: targets, batch: true)
    }

    func canPasteAdjustments(to frames: [Frame], parts: AdjustmentParts = .all) -> Bool {
        guard let first = frames.first, canPasteAdjustments(to: first, parts: parts) else { return false }
        return frames.count == 1 || frames.contains { $0.url != adjustmentsClipboard?.source }
    }

    func canDevelop(_ frames: [Frame]) -> Bool {
        guard canStartDevelop, developAsksSettings || developDestination != nil, !frames.isEmpty, let all = roll?.frames else { return false }
        return frames.allSatisfy { all.indices.contains($0.id) && all[$0.id].url == $0.url }
    }

    func developFrames(_ frames: [Frame]) {
        guard canDevelop(frames) else { return }
        chosenDevelop = Set(frames.map(\.url))
        develop(frames: frames.map(\.url))
    }

    func developSelection() {
        askToDevelop(selectedFrames)
    }

    func showSelectionInFinder() {
        let frames = selectedFrames
        if frames.count > 1 { showInFinder(frames) } else { frames.first.map { showInFinder($0) } }
    }

    func showSelectionDevelopedInFinder() {
        let frames = selectedFrames
        if frames.count > 1 { showDevelopedInFinder(frames) } else { frames.first.map { showDevelopedInFinder($0) } }
    }

    func showInFinder(_ frames: [Frame]) {
        guard !frames.isEmpty else { return }
        FinderReveal.show(frames.flatMap(\.rawURLs))
    }

    func showDevelopedInFinder(_ frames: [Frame]) {
        let files = frames.compactMap { developedFile(for: $0) }
        guard !files.isEmpty else {
            NSSound.beep()
            announce(frames.count == 1 ? "\(frames[0].name)'s developed file is no longer where it was written"
                     : "The frames' developed files are no longer where they were written")
            return
        }
        FinderReveal.show(files)
    }
}

import AppKit
import ArgentRoll
import SwiftUI

@MainActor enum FrameMenu {
    enum Surface: Sendable {
        case sheet, filmstrip, photograph
    }

    #if DEBUG
    static var made: [URL: Int] = [:]
    #endif

    static func entries(for frame: Frame, on surface: Surface, model: RollModel) -> [MenuEntry] {
        #if DEBUG
        made[frame.url, default: 0] += 1
        #endif
        return MenuEntry.sections([
            lead(for: frame, on: surface, model: model),
            adjustments(for: frame, on: surface, model: model),
            model.canClearSceneColorMatch([frame]) ? sceneColor(for: [frame], model: model) : [],
            merged(frame, model: model),
            [reset(for: frame, model: model)],
            files(for: frame, model: model),
            surface == .sheet ? roll(for: [frame], model: model) : [],
        ])
    }

    static func entries(for frames: [Frame], on surface: Surface, model: RollModel) -> [MenuEntry] {
        guard frames.count > 1 else { return frames.first.map { entries(for: $0, on: surface, model: model) } ?? [] }
        #if DEBUG
        for frame in frames { made[frame.url, default: 0] += 1 }
        #endif
        return MenuEntry.sections([
            [flag(for: frames, model: model)],
            adjustments(for: frames, model: model),
            sceneColor(for: frames, model: model),
            files(for: frames, model: model),
            roll(for: frames, model: model),
        ])
    }

    static func sceneColor(for frames: [Frame], model: RollModel) -> [MenuEntry] {
        var entries: [MenuEntry] = []
        if frames.count > 1 {
            entries.append(.action("frames.matchSceneColor", "Match Scene Color",
                                   isEnabled: model.canMatchSceneColor(frames)) { model.matchSceneColor(frames) })
            entries.append(merge(frames, model: model))
        }
        if model.canClearSceneColorMatch(frames) {
            entries.append(.action("frames.clearSceneColorMatch", "Clear Scene Color Match") { model.clearSceneColorMatch(frames) })
        }
        return entries
    }

    static func merge(_ frames: [Frame], model: RollModel) -> MenuEntry {
        let refusal = model.mergeRefusal(frames)
        return .action("frames.merge", "Merge \(RollModel.framesTitle(frames.count))…", chord: MergeKeys.merge, isEnabled: refusal == nil,
                       help: refusal) { model.beginMerge(frames) }
    }

    static func merged(_ frame: Frame, model: RollModel) -> [MenuEntry] {
        guard frame.isMerged else { return [] }
        let edit = model.editMergeRefusal(frame), separate = model.separateRefusal(frame)
        return [
            .action("frame.editMerge", "Edit Merge…", isEnabled: edit == nil, help: edit) { model.beginEditMerge(frame) },
            .action("frame.separate", "Separate Frames", isEnabled: separate == nil, help: separate) { model.separateFrames(frame) },
        ]
    }

    static func flag(for frames: [Frame], model: RollModel) -> MenuEntry {
        let unflags = model.areAllFlagged(frames)
        return .action("frames.flag", "\(unflags ? "Unflag" : "Flag") \(RollModel.framesTitle(frames.count))", chord: KeyChord("f"),
                       isEnabled: frames.contains(where: model.canFlag)) { model.setFlag(!unflags, for: frames) }
    }

    static func adjustments(for frames: [Frame], model: RollModel) -> [MenuEntry] {
        let parts = AdjustmentParts.each.map { part in
            MenuEntry.action("frames.pasteOnly.\(part.name)", part.title, isEnabled: model.canPasteAdjustments(to: frames, parts: part)) {
                model.pasteAdjustments(to: frames, parts: part)
            }
        }
        return [
            .action("frames.paste", "Paste Adjustments to \(RollModel.framesTitle(frames.count))", chord: ClipboardKeys.paste,
                    isEnabled: model.canPasteAdjustments(to: frames)) { model.pasteAdjustments(to: frames) },
            .submenu("frames.pasteOnly", "Paste Only", isEnabled: model.canPasteAdjustments(to: frames), parts),
        ]
    }

    static func files(for frames: [Frame], model: RollModel) -> [MenuEntry] {
        [
            .action("frames.develop", model.developTitle("Develop \(RollModel.framesTitle(frames.count))"),
                    isEnabled: model.canDevelop(frames)) { model.askToDevelop(frames) },
            .action("frames.showRAW", "Show RAWs in Finder") { model.showInFinder(frames) },
            .action("frames.showDeveloped", "Show Developed Files in Finder",
                    isEnabled: frames.contains(where: model.hasDevelopedRecord)) { model.showDevelopedInFinder(frames) },
        ]
    }

    static func roll(for frames: [Frame], model: RollModel) -> [MenuEntry] {
        let can = model.canChangeFrames(frames)
        var targets = model.moveTargets.map { target in
            MenuEntry.action("frames.move.\(target.id.uuidString)", target.name) { model.moveFrames(frames, toRoll: target.id) }
        }
        if !targets.isEmpty { targets.append(MenuEntry(id: "frames.move.divider", title: "", kind: .divider)) }
        targets.append(.action("frames.move.new", "New Roll…") { model.moveFramesToNewRoll(frames) })
        return [
            .submenu("frames.move", "Move to Roll", isEnabled: can, targets),
            .action("frames.remove", "Remove from Roll…", chord: FrameKeys.remove, isEnabled: can, isDestructive: true) {
                model.removeFromRoll(frames)
            },
        ]
    }

    static func lead(for frame: Frame, on surface: Surface, model: RollModel) -> [MenuEntry] {
        var entries: [MenuEntry] = []
        if surface == .sheet {
            entries.append(.action("frame.open", "Open Frame", chord: KeyChord(KeyEquivalent.downArrow.character, [.command])) {
                model.selection = frame.id
                model.openFrame()
            })
        }
        entries.append(.action("frame.flag", model.isFlagged(frame) ? "Unflag" : "Flag", chord: KeyChord("f"),
                               isEnabled: model.canFlag(frame)) { model.toggleFlag(frame) })
        return entries
    }

    static func adjustments(for frame: Frame, on surface: Surface, model: RollModel) -> [MenuEntry] {
        var entries: [MenuEntry] = [
            .action("frame.copy", "Copy Adjustments", chord: ClipboardKeys.copy, isEnabled: model.canCopyAdjustments(from: frame)) {
                model.copyAdjustments(from: frame)
            },
            .action("frame.paste", "Paste Adjustments", chord: ClipboardKeys.paste, isEnabled: model.canPasteAdjustments(to: frame)) {
                model.pasteAdjustments(to: frame)
            },
            pasteOnly(for: frame, model: model),
            .action("frame.savePreset", "Save Look as Preset…", isEnabled: model.canSavePreset(from: frame)) {
                model.showSavePreset(from: frame)
            },
            .action("frame.bakeStock", "Bake Frame as Stock…", isEnabled: model.canBakeFrameAsStock(frame)) {
                model.bakeFrameAsStock(frame)
            },
            .action("frame.lookPresets", "Look Presets…", isEnabled: !model.isScanning && !model.isQuitting) {
                model.showPresetLibrary(for: [frame])
            },
        ]
        if surface != .photograph {
            entries.append(.action("frame.pasteToShown", model.pasteToShownTitle, chord: ClipboardKeys.pasteToShown,
                                   isEnabled: model.canPasteToShownFrames) { model.pasteAdjustmentsToShownFrames() })
        }
        return entries
    }

    static func pasteOnly(for frame: Frame, model: RollModel) -> MenuEntry {
        let parts = AdjustmentParts.each.map { part in
            MenuEntry.action("frame.pasteOnly.\(part.name)", part.title, isEnabled: model.canPasteAdjustments(to: frame, parts: part)) {
                model.pasteAdjustments(to: frame, parts: part)
            }
        }
        return .submenu("frame.pasteOnly", "Paste Only", isEnabled: model.canPasteAdjustments(to: frame), parts)
    }

    static func reset(for frame: Frame, model: RollModel) -> MenuEntry {
        .submenu("frame.reset", "Reset", [
            .action("frame.reset.auto", "Reset to Current Auto", isEnabled: model.canResetManual(frame)) {
                model.resetManualAdjustments(for: frame)
            },
            .action("frame.reset.original", "Reset to Original", isEnabled: model.canStartFromOriginal(frame)) {
                model.startFromOriginal(for: frame, actionName: "Reset to Original")
            },
            .action("frame.reset.roll", "Same as Roll", isEnabled: model.isOverridden(frame)) {
                model.clearOverrides(for: frame)
            },
        ])
    }

    static func files(for frame: Frame, model: RollModel) -> [MenuEntry] {
        [
            .action("frame.develop", model.developTitle("Develop This Frame"), isEnabled: model.canDevelopFrame(frame)) {
                model.askToDevelop([frame])
            },
            .action("frame.showRAW", frame.isMerged ? "Show RAW Files in Finder" : "Show RAW in Finder") { model.showInFinder(frame) },
            .action("frame.showDeveloped", "Show Developed File in Finder", isEnabled: model.developedFile(for: frame) != nil) {
                model.showDevelopedInFinder(frame)
            },
        ]
    }
}

enum FrameKeys {
    static let remove = KeyChord(KeyEquivalent.delete.character, [.command])

    @MainActor static func givesRemoveToText(_ responder: NSResponder?) -> Bool {
        guard let text = responder as? NSText, text.isEditable else { return false }
        text.doCommand(by: #selector(NSResponder.deleteToBeginningOfLine(_:)))
        return true
    }
}

extension RollModel {
    func canDevelopFrame(_ frame: Frame) -> Bool {
        guard canStartDevelop, developAsksSettings || developDestination != nil, let frames = roll?.frames else { return false }
        return frames.indices.contains(frame.id) && frames[frame.id].url == frame.url
    }

    func developFrame(_ frame: Frame) {
        guard canDevelopFrame(frame) else { return }
        develop(frames: [frame.url])
    }

    func showInFinder(_ frame: Frame) {
        FinderReveal.show(frame.rawURLs)
    }

    func developedFile(for frame: Frame) -> URL? {
        let files = [lastDevelop?.file(for: frame.url), manualRecipes[frame.url]?.develops.last.map { URL(fileURLWithPath: $0.file) }]
        return files.lazy.compactMap { $0 }.first { FileManager.default.fileExists(atPath: $0.path) }
    }

    func hasDevelopedRecord(for frame: Frame) -> Bool {
        lastDevelop?.file(for: frame.url) != nil || manualRecipes[frame.url]?.develops.last != nil
    }

    func showDevelopedInFinder(_ frame: Frame) {
        guard let file = developedFile(for: frame) else {
            NSSound.beep()
            announce("\(frame.name)'s developed file is no longer where it was written")
            return
        }
        NSWorkspace.shared.activateFileViewerSelecting([file])
    }

    func showRollInFinder() {
        guard let folder = roll?.folder else { return }
        NSWorkspace.shared.activateFileViewerSelecting([folder])
    }

    func copyAdjustmentsByAction(from frame: Frame) {
        guard canCopyAdjustments(from: frame) else {
            announce((hasManualAdjustments(frame) || frameControls(frame).hasCopyableControls)
                ? "Adjustments cannot be copied now" : "\(frame.name) has no adjustments to copy")
            return
        }
        copyAdjustments(from: frame)
    }

    func pasteAdjustmentsByAction(to frame: Frame) {
        guard canPasteAdjustments(to: frame) else {
            announce(adjustmentsClipboard == nil ? "No adjustments have been copied" : "Adjustments cannot be pasted now")
            return
        }
        pasteAdjustments(to: frame)
    }
}

import AppKit
import ArgentRoll
import SwiftUI

@MainActor enum PhotographMenu {
    static func entries(at point: CGPoint, model: RollModel) -> [MenuEntry]? {
        let editor = model.maskEditor
        guard let frame = model.shownFrame, editor.canvasTakesMenu(at: point) else { return nil }
        if let id = editor.pin(at: point, pressing: false), model.mask(id, for: frame) != nil {
            editor.selection = MaskEditor.Selection(mask: id, component: nil)
            return mask(id, for: frame, model: model)
        }
        return photograph(frame, at: point, model: model)
    }

    static func photograph(_ frame: Frame, at anchor: CGPoint, model: RollModel) -> [MenuEntry] {
        MenuEntry.sections([
            tool(model: model),
            FrameMenu.lead(for: frame, on: .photograph, model: model),
            FrameMenu.adjustments(for: frame, on: .photograph, model: model),
            FrameMenu.merged(frame, model: model),
            view(at: anchor, model: model),
            [newMask(for: frame, model: model)],
            [FrameMenu.reset(for: frame, model: model)],
            FrameMenu.files(for: frame, model: model),
        ])
    }

    static func tool(model: RollModel) -> [MenuEntry] {
        let editor = model.maskEditor
        guard editor.isArmed else { return [] }
        return [.action("photograph.putToolAway", "Put Tool Away", chord: Keys.escape) { editor.putToolAway() }]
    }

    static func view(at anchor: CGPoint, model: RollModel) -> [MenuEntry] {
        [
            .action("photograph.split", "Split Compare", chord: Keys.splitCompare, isOn: model.isSplitComparing) {
                model.isSplitComparing.toggle()
            },
            .action("photograph.fit", "Zoom to Fit", chord: Keys.zoomToFit) { model.zoomFrame(.fit) },
            .action("photograph.actualSize", "Actual Size", chord: Keys.actualSize) { model.zoomFrame(toActualSizeAt: anchor) },
        ]
    }

    static func newMask(for frame: Frame, model: RollModel) -> MenuEntry {
        let canAdd = model.canAddMask(frame)
        func row(_ tile: MaskTile, _ title: String, _ chord: KeyChord? = nil) -> MenuEntry {
            let availability = MaskTileAvailability.of(tile, frame: canAdd ? nil : "", smart: tile.smartKind.map(model.smartAvailability))
            return .action("photograph.newMask.\(tile.rawValue)", title, chord: chord, isEnabled: canAdd && availability.isEnabled) {
                if let tool = tile.tool { model.perform(.newMask(tool)) }
                if let kind = tile.smartKind { model.perform(.newSmart(kind)) }
            }
        }
        return .submenu("photograph.newMask", "New Mask", isEnabled: canAdd, MenuEntry.sections([
            [row(.brush, "Brush", MaskKeys.newBrush.chord), row(.linear, "Linear Gradient", MaskKeys.newLinear.chord),
             row(.radial, "Radial Gradient", MaskKeys.newRadial.chord)],
            [row(.subject, "Subject"), row(.sky, "Sky"), row(.person, "Person"), row(.background, "Background")],
        ]))
    }

    static func mask(_ id: UUID, for frame: Frame, model: RollModel) -> [MenuEntry] {
        guard let mask = model.mask(id, for: frame) else { return [] }
        let editor = model.maskEditor, canAdjust = model.canAdjust(frame)
        func selecting(_ command: MaskCommand) -> () -> Void {
            {
                editor.selection = MaskEditor.Selection(mask: id, component: nil)
                model.perform(command)
            }
        }
        return MenuEntry.sections([
            [.heading("mask.name", model.maskName(id, for: frame)),
             .action("mask.overlay", "Show Overlay", chord: Keys.mask(.showOverlay), isOn: editor.isOverlayOn, selecting(.showOverlay)),
             .action("mask.invert", "Invert", chord: Keys.mask(.invert), isEnabled: canAdjust, selecting(.invert)),
             .action("mask.duplicate", "Duplicate", isEnabled: canAdjust && model.canAddMask(frame), selecting(.duplicateMask)),
             .action("mask.switch", mask.isEnabled ? "Turn Off" : "Turn On", isEnabled: canAdjust, selecting(.switchMask)),
             .action("mask.rename", "Rename", isEnabled: canAdjust, selecting(.renameMask))],
            [.action("mask.delete", "Delete Mask", isEnabled: canAdjust, isDestructive: true, selecting(.deleteMask))],
        ])
    }

    /// The photograph's Copy Adjustments for VoiceOver, which offers it whether or not it can act: the menu's row, or why not, since
    /// the action cannot be disabled as the row is.
    static func copyForVoiceOver(_ frame: Frame, model: RollModel) {
        guard model.canCopyAdjustments(from: frame) else { return model.announce("No adjustments to copy") }
        model.copyAdjustments(from: frame)
    }

    static func pasteForVoiceOver(_ frame: Frame, model: RollModel) {
        guard model.canPasteAdjustments(to: frame) else {
            return model.announce(model.pasteableParts().isEmpty ? "No adjustments copied" : "Adjustments cannot be pasted now")
        }
        model.pasteAdjustments(to: frame)
    }

    /// The keys these menus show beside their rows, each the menu bar's or the photograph's own. Shown, never bound: an AppKit menu made
    /// for one click is not searched for key equivalents (`NSMenu(entries:)`), and the canvas keeps none as its `menu`. Escape, pressed
    /// while the menu is open, closes it and leaves the tool in hand (seen in the app), so Put Tool Away's hint does not act twice.
    enum Keys {
        static let splitCompare = KeyChord("c", [.shift, .command])
        static let zoomToFit = KeyChord("9", [.command])
        static let actualSize = KeyChord("0", [.command])
        static let escape = KeyChord(KeyEquivalent.escape.character)

        static func mask(_ command: MaskCommand) -> KeyChord? {
            MaskKeys.all.first { $0.command == command }?.chord
        }
    }
}

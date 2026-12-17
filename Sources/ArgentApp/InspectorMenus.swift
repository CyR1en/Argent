import AppKit
import ArgentCore
import ArgentRoll
import SwiftUI

@MainActor enum InspectorMenus {
    private(set) static var tablesMade = 0

    private static func noteMade() { tablesMade &+= 1 }

    static func maskRow(_ mask: Mask, frame: Frame, canAdjust: Bool, canDuplicate: Bool, model: RollModel) -> [MenuEntry] {
        noteMade()
        let editor = model.maskEditor, id = mask.id, isEnabled = mask.isEnabled
        func select() { editor.selection = MaskEditor.Selection(mask: id, component: nil) }
        return MenuEntry.sections([
            [
                .action("mask.rename", "Rename", isEnabled: canAdjust) { select(); editor.renaming = id },
                .action("mask.invert", "Invert", isEnabled: canAdjust) { select(); model.invertSelectedComponent(for: frame) },
                .action("mask.duplicate", "Duplicate", isEnabled: canAdjust && canDuplicate) { model.duplicateMask(id, for: frame) },
                .action("mask.turn", isEnabled ? "Turn Off" : "Turn On", isEnabled: canAdjust) {
                    model.setMaskEnabled(!isEnabled, mask: id, for: frame)
                },
            ],
            [.action("mask.delete", "Delete", isEnabled: canAdjust) { model.deleteMask(id, for: frame) }],
        ])
    }

    static func componentRow(_ component: MaskComponent, index: Int, of maskID: UUID, frame: Frame, canAdjust: Bool,
                             model: RollModel) -> [MenuEntry] {
        noteMade()
        let editor = model.maskEditor
        var sections: [[MenuEntry]] = [[
            .action("component.invert", "Invert", isEnabled: canAdjust) {
                editor.selection = MaskEditor.Selection(mask: maskID, component: index)
                model.invertSelectedComponent(for: frame)
            },
        ]]
        if index > 0 {
            sections.append(MaskOperation.allCases.map { operation in
                .action("component.\(operation.rawValue)", operation.title, isEnabled: canAdjust && operation != component.operation) {
                    model.setComponentOperation(operation, component: index, of: maskID, for: frame)
                }
            })
        }
        sections.append([.action("component.remove", "Remove", isEnabled: canAdjust) { model.removeComponent(index, of: maskID, for: frame) }])
        return MenuEntry.sections(sections)
    }

    static func removalRow(_ row: RemovalRowState, frame: Frame, canAdjust: Bool, commands: any RemoveCommands) -> [MenuEntry] {
        noteMade()
        let shown = RemoveRowAction.shown(for: row)
        func section(_ actions: [RemoveRowAction]) -> [MenuEntry] {
            actions.filter(shown.contains).map { action in
                .action("removal.\(action.rawValue)", action.title(for: row), isEnabled: action.isEnabled(for: row, canAdjust: canAdjust),
                        isOn: action == .effects ? row.includesEffects : nil) {
                    action.perform(on: row, frame: frame, canAdjust: canAdjust, with: commands)
                }
            }
        }
        return MenuEntry.sections([section([.toggle, .effects]), section([.tryAgain, .better]), section([.face]), section([.cancel]),
                                   section([.delete])])
    }

    static func sliderRow(title: String, isChanged: Bool, isEnabled: Bool, reset: @escaping () -> Void, group: MenuEntry? = nil) -> [MenuEntry] {
        noteMade()
        let own = MenuEntry.action("slider.reset", "Reset \(title)", isEnabled: isEnabled && isChanged, reset)
        guard var group else { return [own] }
        group.isEnabled = group.isEnabled && isEnabled
        return MenuEntry.sections([[own], [group]])
    }

    static func ground(of tab: AdjustInspectorTab?, frame: Frame, model: RollModel) -> [MenuEntry] {
        noteMade()
        return MenuEntry.sections([FrameMenu.adjustments(for: frame, on: .photograph, model: model),
                                   tab == .lens ? [lensDistortion(frame, model: model)] : [], resets(of: tab, frame: frame, model: model)])
    }

    static func resets(of tab: AdjustInspectorTab?, frame: Frame, model: RollModel) -> [MenuEntry] {
        switch tab {
        case nil: []
        case .light:
            [.action("adjust.resetLight", "Reset Light", isEnabled: canReset(.light, frame, model: model)) { model.resetLight(for: frame) }]
        case .color:
            [resetBalance(frame, model: model), resetColor(frame, model: model)]
        case .detail:
            [resetDetail(frame, model: model)]
        case .curve:
            [.action("adjust.resetCurves", "Reset Curves", isEnabled: canReset(.curves, frame, model: model)) { model.resetToneCurves(for: frame) }]
        case .lens:
            [resetLens(frame, model: model)]
        case .crop:
            [resetGeometry(frame, model: model)]
        case .masks:
            [.action("adjust.resetMasks", "Reset Masks", isEnabled: canResetMasks(frame, model: model)) { model.resetMasks(for: frame) }]
        case .remove:
            [.action("adjust.resetRemovals", "Reset Removals", isEnabled: canResetRemovals(frame, model: model)) { model.resetRemovals(for: frame) }]
        }
    }

    static func resetMenu(of tab: AdjustInspectorTab?, frame: Frame, model: RollModel) -> [MenuEntry] {
        noteMade()
        let whole: MenuEntry = model.startingPoint(for: frame) == .original
            ? .action("frame.reset.original", "Reset to Original", isEnabled: model.canStartFromOriginal(frame)) {
                model.startFromOriginal(for: frame, actionName: "Reset to Original")
            }
            : .action("frame.reset.auto", "Reset to Current Auto", isEnabled: model.canResetManual(frame)) {
                model.resetManualAdjustments(for: frame)
            }
        let undo = model.manualUndoManager.map { manager in
            MenuEntry.action("edit.undo", manager.canUndo ? manager.undoMenuItemTitle : "Undo Last Edit", isEnabled: manager.canUndo) {
                manager.undo()
            }
        }
        return MenuEntry.sections([resets(of: tab, frame: frame, model: model), [whole], [undo].compactMap { $0 }])
    }

    static func startingPoint(_ frame: Frame, model: RollModel) -> [MenuEntry] {
        noteMade()
        let origin = model.startingPoint(for: frame), canChange = model.canChangeStartingPoint(frame)
        return MenuEntry.sections([
            [.heading("adjust.start.title", startingPointTitle)],
            [
                .action("adjust.start.auto", "Auto", isEnabled: canChange || origin == .auto, isOn: origin == .auto) {
                    model.startFrom(.auto, for: frame)
                },
                .action("adjust.start.original", "Original", isEnabled: canChange || origin == .original, isOn: origin == .original) {
                    model.startFrom(.original, for: frame)
                },
            ],
            [.heading("adjust.start.note", startingPointNote)],
        ])
    }

    static let startingPointTitle = "Starting from"
    static let startingPointNote = "Changing it clears all of this frame's adjustments"

    static func resetBalance(_ frame: Frame, model: RollModel) -> MenuEntry {
        .action("adjust.resetBalance", "Reset Balance", isEnabled: canReset(.balance, frame, model: model)) { model.resetBalance(for: frame) }
    }

    static func resetColor(_ frame: Frame, model: RollModel) -> MenuEntry {
        .action("adjust.resetColor", "Reset Color", isEnabled: canReset(page: .color, frame, model: model)) { model.resetColor(for: frame) }
    }

    static func resetDetail(_ frame: Frame, model: RollModel) -> MenuEntry {
        .action("adjust.resetDetail", "Reset Detail", isEnabled: canReset(page: .detail, frame, model: model)) { model.resetDetail(for: frame) }
    }

    static func resetLens(_ frame: Frame, model: RollModel) -> MenuEntry {
        .action("adjust.resetLens", "Reset Lens", isEnabled: canReset(.lens, frame, model: model)) { model.resetLens(for: frame) }
    }

    static func resetGeometry(_ frame: Frame, model: RollModel) -> MenuEntry {
        .action("adjust.resetGeometry", "Reset Crop & Transform", isEnabled: canReset(.geometry, frame, model: model)) { model.resetGeometry(for: frame) }
    }

    static func lensDistortion(_ frame: Frame, model: RollModel) -> MenuEntry {
        let isOn = model.lensSettings(for: frame).distortion.isOn
        return .action("lens.distortion", "Distortion", isEnabled: model.canSetDistortion(frame), isOn: isOn) {
            model.setDistortion(!isOn, for: frame)
        }
    }

    static func canReset(_ part: ManualAdjustments.Parts, _ frame: Frame, model: RollModel) -> Bool {
        model.canAdjust(frame) && model.manualAdjustments(for: frame).heldParts.contains(part)
    }

    static func canReset(page: AdjustInspectorTab, _ frame: Frame, model: RollModel) -> Bool {
        let values = model.manualAdjustments(for: frame)
        return model.canAdjust(frame) && page.sliders.contains { values.value(for: $0) != 0 }
    }

    static func canResetMasks(_ frame: Frame, model: RollModel) -> Bool {
        model.canAdjust(frame) && !model.masks(for: frame).isEmpty
    }

    static func canResetRemovals(_ frame: Frame, model: RollModel) -> Bool {
        model.canAdjust(frame) && model.canResetRemovals(frame)
    }

    static func curvePresets(isEnabled: Bool, choose: @escaping (ToneCurves.Preset) -> Void) -> [MenuEntry] {
        noteMade()
        return ToneCurves.Preset.allCases.map { preset in
            .action("curve.preset.\(preset.rawValue)", preset.title, isEnabled: isEnabled) { choose(preset) }
        }
    }

    static func curveShape(presets: [MenuEntry], frame: Frame, model: RollModel) -> [MenuEntry] {
        MenuEntry.sections([presets, resets(of: .curve, frame: frame, model: model)])
    }

    static func curveGraph(deletePoint: MenuEntry?, shape: [MenuEntry]) -> [MenuEntry] {
        MenuEntry.sections([deletePoint.map { [$0] } ?? [], shape])
    }

    static func deletePoint(isEnabled: Bool, _ run: @escaping () -> Void) -> MenuEntry {
        .action("curve.deletePoint", "Delete Point", isEnabled: isEnabled, run)
    }
}

extension View {
    /// A right-click or a Control-click on this view opens `entries`' menu, after `onOpen`: a row selects itself first, as a click on
    /// it does, so the menu is for what the ring shows. SwiftUI's `contextMenu` has no moment before its menu opens, so this is an
    /// AppKit view over the row that takes those two presses alone; every other press, the pointer's hover and a scroll pass through
    /// to the row under it. The table is made as the menu opens.
    func rowMenu(isActive: Bool = true, onOpen: @escaping () -> Void, entries: @escaping @MainActor () -> [MenuEntry]) -> some View {
        overlay { RowMenuArea(isActive: isActive, onOpen: onOpen, entries: entries).accessibilityHidden(true) }
    }
}

private struct RowMenuArea: NSViewRepresentable {
    let isActive: Bool
    let onOpen: () -> Void
    let entries: @MainActor () -> [MenuEntry]

    func makeNSView(context: Context) -> RowMenuView { RowMenuView() }

    func updateNSView(_ view: RowMenuView, context: Context) {
        view.isActive = isActive
        view.onOpen = onOpen
        view.entries = entries
    }

    static func dismantleNSView(_ view: RowMenuView, coordinator: ()) {
        view.onOpen = nil
        view.entries = nil
    }
}

final class RowMenuView: NSView {
    var isActive = true
    var onOpen: (() -> Void)?
    var entries: (@MainActor () -> [MenuEntry])?
    /// The press being handled, which says whether it asks for a menu. A test gives its view a press of its own, as a slider takes
    /// its own answer to `isPointerOverArmedCanvas`: one posted to the application would leave the test process's run loop stopped.
    var currentEvent: @MainActor () -> NSEvent? = { NSApp.currentEvent }

    static func asksForMenu(_ event: NSEvent?) -> Bool { event?.asksForContextMenu == true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard isActive, Self.asksForMenu(currentEvent()) else { return nil }
        return super.hitTest(point)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard isActive, let entries else { return nil }
        onOpen?()
        let table = entries()
        return table.isEmpty ? nil : NSMenu(entries: table)
    }

    override func rightMouseDown(with event: NSEvent) { popUpMenu(for: event) }

    override func mouseDown(with event: NSEvent) { popUpMenu(for: event) }

    private func popUpMenu(for event: NSEvent) {
        guard let menu = menu(for: event) else { return }
        // Through the one pop-up every menu takes, which the tests replace: a menu shown under the test runner can end its run.
        ContextMenuPresentation.popUp(menu, event, self)
    }
}

extension NSView {
    func popUpContextMenuForControlClick(_ event: NSEvent) -> Bool {
        guard event.modifierFlags.contains(.control), let menu = menu(for: event) else { return false }
        ContextMenuPresentation.popUp(menu, event, self)
        return true
    }
}

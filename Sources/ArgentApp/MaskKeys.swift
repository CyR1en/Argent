import AppKit
import ArgentCore
import ArgentRoll
import SwiftUI

struct KeyChord: Hashable, Sendable {
    enum Modifier: Hashable, Sendable { case shift, option, command, control }

    var key: Character
    var modifiers: Set<Modifier> = []

    init(_ key: Character, _ modifiers: Set<Modifier> = []) {
        self.key = key
        self.modifiers = modifiers
    }

    var isPlain: Bool { modifiers.isDisjoint(with: [.command, .control]) }

    var shortcut: KeyboardShortcut {
        var flags: EventModifiers = []
        if modifiers.contains(.shift) { flags.insert(.shift) }
        if modifiers.contains(.option) { flags.insert(.option) }
        if modifiers.contains(.command) { flags.insert(.command) }
        if modifiers.contains(.control) { flags.insert(.control) }
        return KeyboardShortcut(KeyEquivalent(key), modifiers: flags)
    }

    var words: String {
        let names: [(Modifier, String)] = [(.control, "Control"), (.option, "Option"), (.shift, "Shift"), (.command, "Command")]
        return (names.filter { modifiers.contains($0.0) }.map(\.1) + [String(key).uppercased()]).joined(separator: "-")
    }

    var symbols: String {
        let names: [(Modifier, String)] = [(.control, "⌃"), (.option, "⌥"), (.shift, "⇧"), (.command, "⌘")]
        return names.filter { modifiers.contains($0.0) }.map(\.1).joined() + String(key).uppercased()
    }
}

enum MaskCommand: Hashable, Sendable {
    case showMasks
    case newMask(MaskEditor.Tool)
    case newSmart(SmartKind)
    case placeGradient
    case addShape(MaskEditor.Tool, MaskOperation)
    case addBrush, subtractBrush, newLikeSelected
    case showOverlay, nextOverlayColour
    case invert, showPins
    case nextMask, previousMask, renameMask, duplicateMask, switchMask
    case nextComponent, previousComponent
    case componentOperation(MaskOperation)
    case smart(SmartRowStatus.Action)
    case largerBrush, smallerBrush, moreFeather, lessFeather
    case followEdges
    case flow(digit: Int)
    case deleteMask, resetMasks
    case showRemove, removeObject, cancelRemoval
}

struct MaskKey: Sendable {
    let command: MaskCommand
    let title: String
    let chord: KeyChord?
    let isEnabled: @Sendable (MenuState) -> Bool

    init(_ command: MaskCommand, _ title: String, _ chord: KeyChord?, isEnabled: @escaping @Sendable (MenuState) -> Bool = MaskKeys.notBuiltYet) {
        self.command = command
        self.title = title
        self.chord = chord
        self.isEnabled = isEnabled
    }
}

/// The masks' keys, docs/masking-plan.md's table, in one place: the Mask menu is drawn from it and
/// `MaskKeyTests` checks it. Plain keys follow F and the digits: menu equivalents, so they work from
/// any focus and show in the menu bar, and a focused text field takes the key first.
///
/// Items with no key are there for a keyboard that Tab cannot take to the panel's buttons, as View's tab items
/// are: gradients stay keyboard-complete (plan section 5), and painting alone is pointer-only. With the brush in
/// hand the digits are Flow's and Stock's digit items are disabled; otherwise the reverse. A disabled item never
/// swallows a key (measured, P0-S2), and both sets act on the live tool rather than the menu's last state, since a
/// key can beat the menu's refresh (P0-S2): Stock's item sets Flow with the brush in hand, Flow's selects the stock
/// without. For that reason each command here asks the live state again (`RollModel.perform`), and whether a frame
/// is ready is asked there too (`MenuState.canMask`). Follow edges (A) is the brush's, enabled while it is in hand.
enum MaskKeys {
    @Sendable static func notBuiltYet(_ state: MenuState) -> Bool { false }

    @Sendable private static func frameIsOpen(_ state: MenuState) -> Bool {
        state.canMask && state.page == .roll
    }

    @Sendable private static func maskIsSelected(_ state: MenuState) -> Bool {
        frameIsOpen(state) && state.hasSelectedMask
    }

    @Sendable private static func laterComponentIsSelected(_ state: MenuState) -> Bool {
        maskIsSelected(state) && (state.selectedComponent ?? 0) > 0
    }

    private static func smartOffers(_ action: SmartRowStatus.Action) -> @Sendable (MenuState) -> Bool {
        { state in maskIsSelected(state) && state.selectedSmartActions.contains(action) }
    }

    @Sendable private static func frameHasMasks(_ state: MenuState) -> Bool {
        frameIsOpen(state) && state.hasMasks
    }

    @Sendable private static func pinsCanShow(_ state: MenuState) -> Bool {
        frameHasMasks(state) && state.isMasksTabShown
    }

    @Sendable private static func gradientIsArmed(_ state: MenuState) -> Bool {
        frameIsOpen(state) && (state.armedMaskTool == .linear || state.armedMaskTool == .radial)
    }

    @Sendable static func brushIsArmed(_ state: MenuState) -> Bool {
        frameIsOpen(state) && state.armedMaskTool == .brush
    }

    @Sendable static func brushSizeIsArmed(_ state: MenuState) -> Bool {
        brushIsArmed(state) || (frameIsOpen(state) && state.isRemoveTabShown)
    }

    private static func addingShape(_ tool: MaskEditor.Tool, _ operation: MaskOperation) -> MaskKey {
        MaskKey(.addShape(tool, operation), "\(operation.title) \(tool.title)", nil, isEnabled: maskIsSelected)
    }

    static let masksTab = MaskKey(.showMasks, "Mask Adjustments", KeyChord("w", [.shift]), isEnabled: frameIsOpen)
    static let masksTabView = MaskKey(.showMasks, "Mask Adjustments", KeyChord("3", [.option, .command]), isEnabled: frameIsOpen)

    static let newBrush = MaskKey(.newMask(.brush), "New Brush Mask", KeyChord("k"), isEnabled: frameIsOpen)
    static let newLinear = MaskKey(.newMask(.linear), "New Linear Gradient", KeyChord("m"), isEnabled: frameIsOpen)
    static let newRadial = MaskKey(.newMask(.radial), "New Radial Gradient", KeyChord("m", [.shift]), isEnabled: frameIsOpen)

    static let sections: [[MaskKey]] = [
        [masksTab],
        [newBrush, newLinear, newRadial,
         MaskKey(.placeGradient, "Place Gradient", nil, isEnabled: gradientIsArmed),
         MaskKey(.addBrush, "Add a Brush", KeyChord("k", [.shift]), isEnabled: maskIsSelected),
         MaskKey(.subtractBrush, "Subtract a Brush", KeyChord("k", [.option]), isEnabled: maskIsSelected),
         MaskKey(.newLikeSelected, "New Mask Like Selected", KeyChord("n"), isEnabled: maskIsSelected)],
        [SmartKind.subject, .sky, .person, .background].map { MaskKey(.newSmart($0), "New \($0.rawValue.capitalized) Mask", nil, isEnabled: frameIsOpen) },
        [addingShape(.linear, .add), addingShape(.radial, .add),
         addingShape(.linear, .subtract), addingShape(.radial, .subtract),
         addingShape(.linear, .intersect), addingShape(.radial, .intersect)],
        [MaskKey(.showOverlay, "Show Overlay", KeyChord("o"), isEnabled: maskIsSelected),
         MaskKey(.nextOverlayColour, "Next Overlay Colour", KeyChord("o", [.shift]), isEnabled: maskIsSelected),
         MaskKey(.invert, "Invert Mask", KeyChord("'"), isEnabled: maskIsSelected),
         MaskKey(.showPins, "Show Pins", KeyChord("h"), isEnabled: pinsCanShow)],
        [MaskKey(.nextMask, "Next Mask", KeyChord(KeyEquivalent.downArrow.character, [.option]), isEnabled: frameHasMasks),
         MaskKey(.previousMask, "Previous Mask", KeyChord(KeyEquivalent.upArrow.character, [.option]), isEnabled: frameHasMasks),
         MaskKey(.renameMask, "Rename Mask", nil, isEnabled: maskIsSelected),
         MaskKey(.duplicateMask, "Duplicate Mask", nil, isEnabled: maskIsSelected),
         MaskKey(.switchMask, "Turn Mask On or Off", nil, isEnabled: maskIsSelected)],
        [MaskKey(.nextComponent, "Next Component", nil, isEnabled: maskIsSelected),
         MaskKey(.previousComponent, "Previous Component", nil, isEnabled: maskIsSelected),
         MaskKey(.componentOperation(.add), "Set Component to Add", nil, isEnabled: laterComponentIsSelected),
         MaskKey(.componentOperation(.subtract), "Set Component to Subtract", nil, isEnabled: laterComponentIsSelected),
         MaskKey(.componentOperation(.intersect), "Set Component to Intersect", nil, isEnabled: laterComponentIsSelected)],
        [MaskKey(.smart(.cancel), "Cancel Finding", nil, isEnabled: smartOffers(.cancel)),
         MaskKey(.smart(.retry), "Find Again", nil, isEnabled: smartOffers(.retry)),
         MaskKey(.smart(.paintInstead), "Paint Mask Instead", nil, isEnabled: smartOffers(.paintInstead)),
         MaskKey(.smart(.update), "Update Smart Mask", nil, isEnabled: smartOffers(.update)),
         MaskKey(.smart(.keep), "Keep Smart Mask", nil, isEnabled: smartOffers(.keep))],
        [MaskKey(.largerBrush, "Larger Brush", KeyChord("]"), isEnabled: brushSizeIsArmed),
         MaskKey(.smallerBrush, "Smaller Brush", KeyChord("["), isEnabled: brushSizeIsArmed),
         MaskKey(.moreFeather, "More Feather", KeyChord("]", [.shift]), isEnabled: brushIsArmed),
         MaskKey(.lessFeather, "Less Feather", KeyChord("[", [.shift]), isEnabled: brushIsArmed),
         MaskKey(.followEdges, "Follow Edges", KeyChord("a"), isEnabled: brushIsArmed)],
        [MaskKey(.deleteMask, "Delete Mask", nil, isEnabled: maskIsSelected),
         MaskKey(.resetMasks, "Reset Masks", nil, isEnabled: frameHasMasks)],
    ]

    static let flowDigits: [MaskKey] = [1, 2, 3, 4, 5, 6, 7, 8, 9, 0].map { digit in
        MaskKey(.flow(digit: digit), "Flow \(digit == 0 ? 100 : digit * 10)", KeyChord(Character(String(digit))), isEnabled: brushIsArmed)
    }

    static let all: [MaskKey] = sections.flatMap { $0 } + flowDigits + [masksTabView] + RemoveKeys.items + [RemoveKeys.tabView]

    /// What Delete binds on the photograph and the mask list. Never a menu equivalent: a focused slider
    /// passes the key on to the menu, and would delete a mask. SwiftUI's `.delete` is U+0008, which the
    /// Mac's Delete key does not send (it sends U+007F), so a handler on `.delete` never fires (P0-S2).
    static let delete: Set<KeyEquivalent> = [KeyEquivalent("\u{7F}"), .deleteForward]

    /// A plain key whose menu item has fired while a text field has the keyboard: AppKit gives the field
    /// the key first (measured, P0-S2), and this holds the line if that ever fails to be so. A pointer
    /// choosing the item from the menu, and a chord with Command or Control, are never stopped.
    static func isTypedIntoField(_ event: NSEvent?, firstResponder: NSResponder?) -> Bool {
        guard let event, event.type == .keyDown, firstResponder is NSText else { return false }
        return event.modifierFlags.isDisjoint(with: [.command, .control])
    }
}

/// Remove's keys (docs/remove-plan.md, section 4.8), in the masks' table's form and drawn into the menu bar from it, so they work from
/// any focus and a text field takes the key first. Q opens the tab; Return removes what is selected; Escape stops the frame's newest
/// run. Return and Escape are bound only while they have something to do: a disabled item never swallows a key (measured, P0-S2),
/// so Return still places a gradient and Escape still puts a tool down or closes the frame. Each asks the live state again when it
/// fires (`RollModel.perform`). None is there while the Adjust inspector has no Remove tab (`MenuState.showsRemoveTab`).
enum RemoveKeys {
    @Sendable private static func tabCanOpen(_ state: MenuState) -> Bool {
        state.showsRemoveTab && state.canMask && state.page == .roll
    }

    @Sendable private static func tabIsOpen(_ state: MenuState) -> Bool {
        tabCanOpen(state) && state.isRemoveTabShown
    }

    static let tab = MaskKey(.showRemove, "Remove Tool", KeyChord("q"), isEnabled: tabCanOpen)
    static let tabView = MaskKey(.showRemove, "Remove Tool", KeyChord("5", [.option, .command]), isEnabled: tabCanOpen)
    static let removeObject = MaskKey(.removeObject, "Remove Object", KeyChord(KeyEquivalent.return.character)) { tabIsOpen($0) && $0.canRemoveObject }
    static let cancel = MaskKey(.cancelRemoval, "Cancel Removal", KeyChord(KeyEquivalent.escape.character)) { tabIsOpen($0) && $0.canCancelRemoval }

    static let items = [tab, removeObject, cancel]

    static let subtracts = NSEvent.ModifierFlags.option
    static let clickTravel: CGFloat = 3
    static let excludedPoints = 8
}

struct RemoveMenuItems: View {
    let model: RollModel
    let state: MenuState

    var body: some View {
        if state.showsRemoveTab {
            ForEach(RemoveKeys.items.indices, id: \.self) { item in
                RemoveKeys.items[item].menuItem(model: model, state: state)
            }
            Divider()
        }
    }
}

extension MaskKey {
    /// This item in a menu: disabled under a workspace sheet, which the frame under it waits for. Its key can
    /// beat the menu's refresh, so the live model stops it there too.
    @MainActor func menuItem(model: RollModel, state: MenuState) -> some View {
        Button(title) {
            guard !model.isSheetShown else { return }
            guard !MaskKeys.isTypedIntoField(NSApp.currentEvent, firstResponder: NSApp.keyWindow?.firstResponder) else { return }
            model.perform(command)
        }
        .keyboardShortcut(chord?.shortcut)
        .disabled(!isEnabled(state) || state.isSheetShown)
    }
}

/// The Mask menu: always the same items, since the menu bar does not follow items that come and go.
struct MaskMenuItems: View {
    let model: RollModel
    let state: MenuState

    var body: some View {
        ForEach(MaskKeys.sections.indices, id: \.self) { index in
            if index > 0 { Divider() }
            ForEach(MaskKeys.sections[index].indices, id: \.self) { item in
                MaskKeys.sections[index][item].menuItem(model: model, state: state)
            }
        }
        Menu("Flow") {
            ForEach(MaskKeys.flowDigits.indices, id: \.self) { item in
                MaskKeys.flowDigits[item].menuItem(model: model, state: state)
            }
        }
    }
}

extension RollModel {
    /// A Mask menu item chosen. A key can beat the menu's refresh, so each asks the live state again.
    func perform(_ command: MaskCommand) {
        let editor = maskEditor
        switch command {
        case .showMasks: showInspector(tab: .masks)
        case .showPins:
            editor.togglePins()
            announce(editor.arePinsHidden ? "Pins hidden" : "Pins shown")
        case .followEdges:
            toggleFollowEdges()
            announce(editor.brush.settings.followEdges ? "Follow edges on" : "Follow edges off")
        case .newMask(.brush):
            armBrush()
            announce("Brush in hand")
        case .addBrush: armBrush(adding: .add)
        case .subtractBrush: armBrush(adding: .subtract)
        case .largerBrush: stepBrush { $0.larger() }
        case .smallerBrush: stepBrush { $0.smaller() }
        case .moreFeather: stepBrush { $0.feathered(by: 1) }
        case .lessFeather: stepBrush { $0.feathered(by: -1) }
        case .flow(let digit): digitPressed(digit)
        case .newMask(let tool):
            armMaskTool(tool)
            announce("\(tool.title) gradient in hand. Return places it.")
        case .newSmart(let kind):
            showInspector(tab: .masks)
            shownFrame.map { addSmartMask(kind, for: $0) }
        case .placeGradient: placeArmedGradient()
        case .addShape(let tool, let operation): armMaskTool(tool, adding: operation)
        case .newLikeSelected: armToolLikeSelected()
        case .showOverlay:
            if editor.selection != nil {
                editor.toggleOverlay()
                announce(editor.isOverlayOn ? "Overlay on" : "Overlay off")
            }
        case .nextOverlayColour:
            editor.nextOverlayColour()
            announce("Overlay \(editor.overlayColour.title)")
        case .invert:
            if let frame = shownFrame {
                invertSelectedComponent(for: frame)
                let component = selectedMask(for: frame)?.components[safe: editor.selection?.component ?? 0]
                if let component { announce(component.invert ? "Inverted" : "Not inverted") }
            }
        case .nextMask: shownFrame.map { stepMask(by: 1, for: $0) }
        case .previousMask: shownFrame.map { stepMask(by: -1, for: $0) }
        case .nextComponent: shownFrame.map { selectComponent(by: 1, for: $0) }
        case .previousComponent: shownFrame.map { selectComponent(by: -1, for: $0) }
        case .componentOperation(let operation):
            if let frame = shownFrame, let selection = editor.selection, let component = selection.component {
                setComponentOperation(operation, component: component, of: selection.mask, for: frame)
            }
        case .smart(let action):
            if let frame = shownFrame, let id = editor.selection?.mask, action == .cancel || canAdjust(frame) {
                perform(action, on: id, for: frame)
            }
        case .renameMask:
            showInspector(tab: .masks)
            editor.renaming = editor.selection?.mask
        case .duplicateMask:
            if let frame = shownFrame, let selection = editor.selection { duplicateMask(selection.mask, for: frame) }
        case .switchMask:
            if let frame = shownFrame, let mask = selectedMask(for: frame) { setMaskEnabled(!mask.isEnabled, mask: mask.id, for: frame) }
        case .deleteMask: _ = editor.deleteSelection()
        case .resetMasks: shownFrame.map(resetMasks)
        case .showRemove: showRemoveTab()
        case .removeObject:
            if isRemoveTabShown, let frame = shownFrame { commitRemoval(on: frame) }
        case .cancelRemoval:
            if isRemoveTabShown, let frame = shownFrame { cancelNewestRemoval(on: frame) }
        }
    }
}

extension RollModel {
    func showRemoveTab() {
        guard removalRuns.showsTab, let frame = shownFrame else { return }
        showInspector(tab: .remove)
        maskEditor.requestPhotographFocus()
        removeTabShown(for: frame)
    }
}

extension RollModel {
    private func stepMask(by offset: Int, for frame: Frame) {
        selectMask(by: offset, for: frame)
        if let id = maskEditor.selection?.mask { announce("\(maskName(id, for: frame)) selected") }
    }

    func selectComponent(by offset: Int, for frame: Frame) {
        guard let mask = selectedMask(for: frame), !mask.components.isEmpty else { return }
        let count = mask.components.count
        let next = maskEditor.selection?.component.map { ($0 + offset + count) % count } ?? (offset < 0 ? count - 1 : 0)
        maskEditor.selection = MaskEditor.Selection(mask: mask.id, component: next)
        announce("\(MaskSummary.title(of: mask.components[next].shape)) selected")
    }
}

extension RollModel {
    /// A digit, from Flow's item or Stock's: Flow with the brush in hand, else the stock, asked of the live tool whichever item the
    /// menu's last state let fire (P0-S2 item 7). 0 has no stock.
    func digitPressed(_ digit: Int) {
        guard !isSheetShown else { return }
        if maskEditor.tool == .brush {
            stepBrush { $0.flow(digit: digit) }
        } else if (1...9).contains(digit), let index = builtInStockIndices[safe: digit - 1], workspacePage == .roll {
            selectStock(index)
        }
    }

    var builtInStockIndices: [Int] {
        let stocks = installedStocks
        return stocks.indices.filter { !stocks[$0].isUserStock }
    }

    func stockDigit(for index: Int) -> Int? {
        builtInStockIndices.prefix(9).firstIndex(of: index).map { $0 + 1 }
    }
}

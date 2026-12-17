import AppKit
import SwiftUI

@MainActor struct MenuEntry: Identifiable {
    enum Kind {
        case action(() -> Void)
        case submenu([MenuEntry])
        case divider
        case heading
    }

    let id: String
    var title: String
    var kind: Kind
    var isEnabled = true
    var isOn: Bool?
    var chord: KeyChord?
    var isDestructive = false
    var help: String?

    static func action(_ id: String, _ title: String, chord: KeyChord? = nil, isEnabled: Bool = true, isOn: Bool? = nil,
                       isDestructive: Bool = false, help: String? = nil, _ run: @escaping () -> Void) -> MenuEntry {
        MenuEntry(id: id, title: title, kind: .action(run), isEnabled: isEnabled, isOn: isOn, chord: chord, isDestructive: isDestructive,
                  help: help)
    }

    static func submenu(_ id: String, _ title: String, isEnabled: Bool = true, _ entries: [MenuEntry]) -> MenuEntry {
        MenuEntry(id: id, title: title, kind: .submenu(entries), isEnabled: isEnabled)
    }

    static func heading(_ id: String, _ title: String) -> MenuEntry {
        MenuEntry(id: id, title: title, kind: .heading, isEnabled: false)
    }

    static func sections(_ sections: [[MenuEntry]]) -> [MenuEntry] {
        var entries: [MenuEntry] = []
        for section in sections where !section.isEmpty {
            if !entries.isEmpty { entries.append(MenuEntry(id: "divider.\(entries.count)", title: "", kind: .divider)) }
            entries += section
        }
        return entries
    }

    var children: [MenuEntry] {
        if case .submenu(let entries) = kind { return entries }
        return []
    }

    var isDivider: Bool {
        if case .divider = kind { return true }
        return false
    }

    func choose() {
        guard isEnabled, case .action(let run) = kind else { return }
        run()
    }
}

extension [MenuEntry] {
    @MainActor func entry(_ id: String) -> MenuEntry? {
        for entry in self {
            if entry.id == id { return entry }
            if let found = entry.children.entry(id) { return found }
        }
        return nil
    }

    @MainActor var titles: [String] { map { $0.isDivider ? "—" : $0.title } }
}

/// A table of entries as SwiftUI menu content. The table is made in `body`, not by the view that carries the
/// menu, so a cell on the sheet does not read the clipboard or the edit each time it is drawn: SwiftUI asks for a
/// context menu's content when the menu opens, and not as its view is laid out or drawn (`ContextMenuTests`).
struct MenuEntries: View {
    let make: @MainActor () -> [MenuEntry]

    var body: some View {
        ForEach(make()) { entry in MenuEntryRow(entry: entry) }
    }
}

/// An unavailable submenu is a disabled command, as SwiftUI's `Menu.disabled` leaves the native parent
/// enabled. AppKit omits the arrow of a disabled submenu too (`NSMenu(entries:)`).
struct Submenu<Content: View>: View {
    let title: String
    let isEnabled: Bool
    @ViewBuilder let content: () -> Content

    init(_ title: String, isEnabled: Bool, @ViewBuilder content: @escaping () -> Content) {
        self.title = title
        self.isEnabled = isEnabled
        self.content = content
    }

    var body: some View {
        if isEnabled {
            Menu(title, content: content)
        } else {
            Button(title) {}.disabled(true)
        }
    }
}

private struct MenuEntryRow: View {
    let entry: MenuEntry

    var body: some View {
        switch entry.kind {
        case .divider:
            Divider()
        case .heading:
            Text(entry.title)
        case .submenu(let children):
            Submenu(entry.title, isEnabled: entry.isEnabled) { MenuEntries(make: { children }) }
        // Shown, not bound: measured, a key on a row of SwiftUI's context menu is not taken while the menu is closed,
        // where the same key on a button in the view is (`ContextMenuTests.aKeyShownInSwiftUIsMenuBindsNothingWhileItIsClosed`),
        // and a one-off run found the same once the menu had been open; the menu bar's item owns the key.
        case .action(let run):
            if let isOn = entry.isOn {
                Toggle(entry.title, isOn: Binding(get: { isOn }, set: { _ in run() }))
                    .keyboardShortcut(entry.chord?.shortcut)
                    .disabled(!entry.isEnabled)
                    .modifier(MenuEntryHelp(help: entry.help))
            } else {
                Button(entry.title, role: entry.isDestructive ? .destructive : nil, action: run)
                    .keyboardShortcut(entry.chord?.shortcut)
                    .disabled(!entry.isEnabled)
                    .modifier(MenuEntryHelp(help: entry.help))
            }
        }
    }
}

private struct MenuEntryHelp: ViewModifier {
    let help: String?

    func body(content: Content) -> some View {
        if let help { content.help(Text(verbatim: help)) } else { content }
    }
}

extension View {
    func contextMenu(entries: @escaping @MainActor () -> [MenuEntry]) -> some View {
        contextMenu { MenuEntries(make: entries) }
    }
}

extension NSMenu {
    /// The same table as an AppKit menu, for a view that is not SwiftUI's. Its keys are shown, and bind
    /// nothing: it is made when it is asked for and let go when it closes, and a contextual menu is not searched
    /// for key equivalents.
    @MainActor convenience init(entries: [MenuEntry]) {
        self.init()
        autoenablesItems = false
        for entry in entries { addItem(MenuEntryItem.make(entry)) }
    }
}

private final class MenuEntryItem: NSMenuItem {
    private var run: (() -> Void)?

    @MainActor static func make(_ entry: MenuEntry) -> NSMenuItem {
        switch entry.kind {
        case .divider:
            return .separator()
        case .heading:
            return .sectionHeader(title: entry.title)
        case .submenu(let children):
            let item = NSMenuItem(title: entry.title, action: nil, keyEquivalent: "")
            item.submenu = NSMenu(entries: children)
            item.isEnabled = entry.isEnabled
            return item
        case .action(let run):
            let item = MenuEntryItem(title: entry.title, action: #selector(fire), keyEquivalent: "")
            item.target = item
            item.run = run
            item.isEnabled = entry.isEnabled
            item.toolTip = entry.help
            if let isOn = entry.isOn { item.state = isOn ? .on : .off }
            if let chord = entry.chord {
                item.keyEquivalent = String(chord.key)
                item.keyEquivalentModifierMask = chord.modifierFlags
            }
            return item
        }
    }

    @objc private func fire() { run?() }
}

/// Shows a context menu at the click that asked for it: AppKit's own pop-up, which tells the view as the menu opens
/// and closes (`willOpenMenu`, `didCloseMenu`). The tests give their own, which keeps the menu and tells the view the
/// same: a menu shown under the test runner can end its whole run.
@MainActor enum ContextMenuPresentation {
    static var popUp: @MainActor (NSMenu, NSEvent, NSView) -> Void = { menu, event, view in
        NSMenu.popUpContextMenu(menu, with: event, for: view)
    }
}

/// Over a SwiftUI view, its menu from AppKit (`NSMenu(entries:)`), made when a right-click or a Control-click asks
/// for it; every other event goes through to the view under it. For a view that marks what its menu is for while
/// the menu is open, which SwiftUI's `contextMenu` does not tell, and whose right-click must not reach the view, as
/// a filmstrip thumbnail's must not open its frame. `anchor` opens the same menu for VoiceOver's Show Menu.
struct ContextMenuArea: NSViewRepresentable {
    let entries: @MainActor () -> [MenuEntry]
    var isOpen: @MainActor (Bool) -> Void = { _ in }
    var anchor: ContextMenuAnchor?

    func makeNSView(context: Context) -> ContextMenuAreaView {
        let view = ContextMenuAreaView()
        updateNSView(view, context: context)
        return view
    }

    func updateNSView(_ view: ContextMenuAreaView, context: Context) {
        view.entries = entries
        view.isOpen = isOpen
        anchor?.view = view
    }
}

@MainActor final class ContextMenuAnchor {
    fileprivate(set) weak var view: ContextMenuAreaView?

    func open() { view?.openMenu() }
}

final class ContextMenuAreaView: NSView {
    var entries: @MainActor () -> [MenuEntry] = { [] }
    var isOpen: @MainActor (Bool) -> Void = { _ in }

    static var currentEvent: @MainActor () -> NSEvent? = { NSApp.currentEvent }

    /// Here only for a click that asks for the menu; a click, the pointer's hover and a scroll find the view under
    /// it. A SwiftUI button takes a right-click as a click, so the strip's would otherwise open its frame.
    override func hitTest(_ point: NSPoint) -> NSView? {
        Self.currentEvent()?.asksForContextMenu == true ? super.hitTest(point) : nil
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { event?.asksForContextMenu == true }

    // The menu is opened here rather than given to AppKit by `menu(for:)`, which the window would show itself on a
    // Control-click: one way for both clicks (`ContextMenuPresentation`).
    override func rightMouseDown(with event: NSEvent) { open(with: event) }

    override func mouseDown(with event: NSEvent) {
        if event.asksForContextMenu { open(with: event) }
    }

    private func open(with event: NSEvent) {
        ContextMenuPresentation.popUp(NSMenu(entries: entries()), event, self)
    }

    override func willOpenMenu(_ menu: NSMenu, with event: NSEvent) { isOpen(true) }
    override func didCloseMenu(_ menu: NSMenu, with event: NSEvent?) { isOpen(false) }

    func openMenu() {
        isOpen(true)
        NSMenu(entries: entries()).popUp(positioning: nil, at: NSPoint(x: bounds.midX, y: bounds.midY), in: self)
        isOpen(false)
    }
}

extension NSEvent {
    var asksForContextMenu: Bool {
        switch type {
        case .rightMouseDown: true
        case .leftMouseDown: modifierFlags.contains(.control)
        default: false
        }
    }
}

extension KeyChord {
    var modifierFlags: NSEvent.ModifierFlags {
        var flags: NSEvent.ModifierFlags = []
        if modifiers.contains(.shift) { flags.insert(.shift) }
        if modifiers.contains(.option) { flags.insert(.option) }
        if modifiers.contains(.command) { flags.insert(.command) }
        if modifiers.contains(.control) { flags.insert(.control) }
        return flags
    }
}

import AppKit
import SwiftUI

/// Film and settings keep their places as the roll controls give way to the filmstrip.
struct WorkspaceDock: View {
    @Environment(RollModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var settingsShown = false
    @State private var compact = false
    @FocusState private var shelfFocused: Bool

    /// Four whole thumbnails fit between the stock and settings. Longer strips grow by one thumbnail
    /// at a time up to ten, then scroll. Opening the chooser never moves its button.
    private var paletteWidth: CGFloat {
        let count = model.isFrameOpen ? model.shownFrames.count : 0
        return 570 + CGFloat(max(0, min(count, 10) - 4)) * FilmstripWindow.pitch
    }

    var body: some View {
        let expanded = model.isStockShelfVisible
        let shape = RoundedRectangle(cornerRadius: Graphite.Metric.panelRadius, style: .continuous)
        ZStack(alignment: .bottom) {
            // The shelf has its own clipping edge at the top of the controls, even halfway through a reversal.
            VStack(spacing: 0) {
                shelfHeading
                    .modifier(ShelfFade(progress: expanded ? 1 : 0, beginsAt: 0.90))
                StockShelf(isExpanded: expanded)
                    .modifier(ShelfFade(progress: expanded ? 1 : 0, beginsAt: 0.50))
                SectionDivider()
                    .opacity(expanded ? 1 : 0)
            }
            .focusable(expanded)
            .focused($shelfFocused)
            .focusEffectDisabled()
            .modifier(WorkspaceNavigationKeys(surface: .shelf))
            .onKeyPress(.return) { model.acceptStockPreview() ? .handled : .ignored }
            .accessibilityAction(.escape) { dismissLayer() }
            .fixedSize(horizontal: false, vertical: true)
            .frame(height: expanded ? nil : 0, alignment: .bottom)
            .clipped()
            .allowsHitTesting(expanded)
            .accessibilityHidden(!expanded)
            .padding(.bottom, Graphite.Metric.dockHeight)
            .background { if reduceTransparency { shape.fill(Graphite.floatingOpaque) } }
            .clipShape(shape)
            .glassEffect(reduceTransparency ? .identity : .regular, in: shape)
            .overlay {
                if contrast == .increased || reduceTransparency {
                    shape.strokeBorder(contrast == .increased ? Graphite.strongBorder : Graphite.border, lineWidth: 1)
                        .allowsHitTesting(false)
                }
            }
            // The filmstrip stays on its own pixel grid as the glass behind it changes height.
            commandBar
                .geometryGroup()
        }
        .frame(maxWidth: paletteWidth)
        .onGeometryChange(for: Bool.self) { $0.size.width < 520 } action: { compact = $0 }
        .environment(\.isOnGlass, true)
        .animation(reduceMotion ? nil : Graphite.Motion.spring(0.28, 0.92), value: expanded)
        .animation(reduceMotion ? nil : Graphite.Motion.surface, value: model.isFrameOpen)
        .background {
            if expanded || settingsShown {
                DockEscapeKey {
                    guard model.workspacePage == .roll, !model.isSheetShown,
                          settingsShown || model.isStockShelfVisible else { return false }
                    dismissLayer()
                    return true
                }
            }
        }
        .onChange(of: expanded, initial: true) { _, shown in
            // On dismissal the sheet or frame takes focus back in restoreWorkspaceFocus.
            if shown {
                settingsShown = false
                shelfFocused = true
            }
        }
        .onChange(of: model.isFrameOpen) { settingsShown = false }
        .onChange(of: model.isSheetShown) { _, shown in
            if shown {
                settingsShown = false
                model.stockPreview = nil
            }
        }
        .onDisappear { model.stockPreview = nil }
        .padding(.horizontal, Graphite.Metric.dockInset)
        .padding(.bottom, Graphite.Metric.dockInset)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Editing dock")
    }

    private var commandBar: some View {
        HStack(spacing: 6) {
            StockChooserButton(isExpanded: model.isStockShelfVisible) { model.toggleStockPanel() }
                .fixedSize()
            DockDivider(height: 26)
            ZStack {
                if model.isFrameOpen {
                    FilmstripDock().transition(centerTransition)
                } else {
                    RollDock().transition(centerTransition)
                }
            }
            .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
            .animation(reduceMotion ? nil : Graphite.Motion.quick, value: model.isFrameOpen)
            DockDivider(height: 26)
            filmSettings
        }
        .hoverGlide()
        .padding(.horizontal, 7)
        .frame(height: Graphite.Metric.dockHeight)
    }

    private var filmSettings: some View {
        Button {
            if model.isStockShelfVisible { model.isStockPanelShown = false }
            settingsShown.toggle()
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "ellipsis.circle")
                    .font(.system(size: 15, weight: .regular))
                    .foregroundStyle(settingsShown ? Graphite.dockAccent : Graphite.secondaryText)
                if !compact {
                    Text("Film settings")
                        .font(Graphite.Typeface.label.weight(.medium))
                        .foregroundStyle(Graphite.text)
                }
            }
            .frame(height: 40)
            .contentShape(Rectangle())
        }
        .buttonStyle(.graphite(.quiet, size: .small, isOn: settingsShown))
        .fixedSize()
        .help(model.isFrameOpen ? "Film settings for this frame" : "Film settings for the whole roll")
        .accessibilityLabel("Film settings")
        .accessibilityValue(settingsShown ? "Expanded" : "Collapsed")
        .popover(isPresented: $settingsShown, arrowEdge: .top) {
            RollControlsView(frame: model.shownFrame)
                .padding(14)
                .foregroundStyle(Graphite.text)
                .accessibilityAction(.escape) { settingsShown = false }
        }
    }

    private var centerTransition: AnyTransition {
        guard !reduceMotion else { return .identity }
        return .asymmetric(insertion: .opacity.animation(Graphite.Motion.ease(0.18).delay(0.045 * Graphite.Motion.slow)),
                           removal: .opacity.animation(Graphite.Motion.ease(0.12)))
    }

    private var shelfHeading: some View {
        let frame = model.shownFrame
        let preview = model.stockPreview.flatMap { model.stockNames[safe: $0.index] }
        return HStack(spacing: 8) {
            Text(preview.map { "Preview · " + $0 } ?? "Film stock")
                .font(Graphite.Typeface.chipTitle)
                .contentTransition(.opacity)
                .accessibilityAddTraits(.isHeader)
            Text(verbatim: ControlsScope(frame: frame).title)
                .font(Graphite.Typeface.small)
                .foregroundStyle(Graphite.secondaryText)
                .fixedSize()
            Spacer(minLength: 0)
            if let frame, model.hasOwnStock(frame) {
                Button("Same as roll") {
                    model.stockPreview = nil
                    model.setStock(nil, for: frame)
                }
                .buttonStyle(.graphite(.quiet, size: .small))
                .fixedSize()
                .help("Make this frame follow the roll's stock" + (model.stockName.map { ", " + $0 } ?? ""))
            } else if !compact {
                Text(model.stockPreview?.source == .keyboard ? "Return to apply · Esc to cancel" : "Hover to preview · Click to apply")
                    .font(Graphite.Typeface.caption)
                    .foregroundStyle(Graphite.secondaryText)
                    .contentTransition(.opacity)
            }
            CloseButton(help: "Close stock chooser") { dismissLayer() }
        }
        .lineLimit(1)
        .padding(.leading, 14)
        .padding(.trailing, 6)
        .padding(.top, 6)
        .animation(reduceMotion ? nil : Graphite.Motion.quick, value: preview)
        .geometryGroup()
    }

    private func dismissLayer() {
        if settingsShown {
            settingsShown = false
        } else {
            model.isStockPanelShown = false
        }
    }
}

/// Follow the same spring as the glass, including a reversal mid-press. The samples begin to appear
/// halfway up, and the title only once the top edge has cleared the lettering.
private struct ShelfFade: ViewModifier, Animatable {
    var progress: Double
    let beginsAt: Double

    nonisolated var animatableData: Double {
        get { progress }
        set { progress = newValue }
    }

    func body(content: Content) -> some View {
        content.opacity(min(1, max(0, (progress - beginsAt) / (1 - beginsAt))))
    }
}

/// The sheet and photograph can both be in the window during a transition. Whichever receives the
/// key, the visible shelf gets stock previews and the active sheet reveals the new selection.
struct WorkspaceNavigationKeys: ViewModifier {
    enum Surface {
        case shelf, frame, sheet(SheetGridController)
    }

    @Environment(RollModel.self) private var model
    let surface: Surface

    private var activeGrid: SheetGridController? {
        guard !model.isFrameOpen else { return nil }
        if case .sheet(let grid) = surface { return grid }
        return model.sheetGrid
    }

    func body(content: Content) -> some View {
        content.onKeyPress(keys: [.leftArrow, .rightArrow, .upArrow, .downArrow, .home, .end]) { key in
            guard !model.isSheetShown else { return .ignored }
            let horizontal = key.key == .leftArrow || key.key == .rightArrow
            if horizontal, model.isStockShelfVisible,
               key.modifiers.intersection([.shift, .control, .option, .command]).isEmpty {
                model.stepStockPreview(by: key.key == .rightArrow ? 1 : -1)
                return .handled
            }
            if case .shelf = surface { return .ignored }
            let grid = activeGrid
            let extending = grid != nil && key.modifiers.contains(.shift)
            if key.key == .home || key.key == .end {
                let last = key.key == .end
                if extending { model.extendSelection(toLast: last) } else { model.moveSelection(toLast: last) }
            } else {
                let step: Int
                if horizontal { step = key.key == .rightArrow ? 1 : -1 }
                else if let columns = grid?.columns { step = key.key == .downArrow ? columns : -columns }
                else { return .ignored }
                if extending { model.extendSelection(by: step) } else { model.moveSelection(by: step) }
            }
            if let selection = model.selection { grid?.reveal(selection, centered: false, animated: true) }
            return .handled
        }
    }
}

/// Escape reaches the dock before the photograph or grid. A menu, text editor,
/// popover window or sheet still receives the Escape intended for it.
private struct DockEscapeKey: NSViewRepresentable {
    let dismiss: () -> Bool

    func makeNSView(context: Context) -> KeyView {
        let view = KeyView()
        view.dismiss = dismiss
        return view
    }

    func updateNSView(_ view: KeyView, context: Context) {
        view.dismiss = dismiss
    }

    final class KeyView: NSView {
        var dismiss: (() -> Bool)?
        private var monitor: Any?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            super.viewWillMove(toWindow: newWindow)
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            guard let newWindow else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self, weak newWindow] event in
                guard event.keyCode == 53, event.modifierFlags.intersection(.deviceIndependentFlagsMask).isEmpty,
                      let window = newWindow, event.window === window, window.attachedSheet == nil,
                      !(window.firstResponder is NSText) else { return event }
                return MainActor.assumeIsolated { self?.dismiss?() == true } ? nil : event
            }
        }
    }
}

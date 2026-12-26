import SwiftUI

struct RollsMetrics {
    let width: CGFloat

    var compact: Bool { width <= 800 }
    var wide: Bool { width >= 1580 }
    var stacked: Bool { width < 900 }
    var margin: CGFloat {
        let inset = compact ? 0.032 : width <= 1020 ? 0.036 : width < 1260 ? 0.04 : 0.046
        return max(24, width * inset, (width - 1380) / 2)
    }
    var column: CGFloat { max(0, width - 2 * margin) }
    var meta: CGFloat {
        if wide { return 278 }
        if compact { return 172 }
        if width <= 1060 { return 188 }
        if width < 1280 { return max(198, width * 0.184) }
        return min(262, width * 0.176)
    }
    var gutter: CGFloat { compact ? 15 : min(34, max(19, width * 0.02)) }
    var slots: Int { width < 681 ? 3 : width <= 1060 ? 4 : width < 1280 ? 5 : 6 }
    func stripHeight(edges: Bool) -> CGFloat {
        let picture = (column - meta - gutter - (edges ? 14 : 0) - CGFloat(slots - 1) * 5) / CGFloat(slots)
        return max(edges ? 94 : 80, (picture * 2 / 3).rounded() + (edges ? 30 : 0))
    }
    var coverColumns: Int { width <= 760 ? 2 : 3 }
    var coverGap: CGFloat { compact ? 16 : width <= 1020 ? 20 : 24 }
    var rowSpacing: CGFloat { compact ? 17 : min(27, max(20, width * 0.017)) }
    var top: CGFloat { compact ? 10 : 16 }
    var toolbarHeight: CGFloat { stacked ? 76 : 62 }
    var headerHeight: CGFloat { top + toolbarHeight }
    var controlHeight: CGFloat { Graphite.Metric.actionHeight }
    var smallType: CGFloat { compact ? 12 : width < 1240 ? 12.5 : wide ? 14 : 13 }
    var controlType: CGFloat { compact ? 12.5 : 13 }
}

struct RollsToolbar: View {
    @Bindable var browser: RollsBrowser
    let metrics: RollsMetrics
    let summary: String
    let pinned: Bool
    @Environment(RollModel.self) private var model
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @FocusState.Binding var focus: RollsPage.Focus?
    @State private var orderHovered = false
    @State private var spot = PointerSpot()

    private var focused: Bool { focus == .search }

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .center, spacing: Graphite.Metric.s) {
                heading
                Spacer(minLength: Graphite.Metric.s)
                GlassEffectContainer(spacing: Graphite.Metric.s) {
                    HStack(spacing: Graphite.Metric.s) {
                        if !model.library.isEmpty {
                            search
                            order
                            layoutPicker
                        }
                        importButton
                    }
                }
            }
            .frame(width: metrics.column)
            .frame(maxWidth: .infinity)
            .frame(height: metrics.toolbarHeight)
            .padding(.top, pinned ? 0 : metrics.top)
        }
        .frame(maxWidth: .infinity)
        .background {
            if pinned {
                pinnedBackdrop
                    .transition(.opacity)
            }
        }
        .contentShape(Rectangle())
        .animation(reduceMotion ? nil : Graphite.Motion.quick, value: pinned)
        .background {
            if !focused && !model.isSheetShown && !model.isImportSourceShown && browser.presentation == nil && model.renamingRoll == nil {
                Group {
                    Button("Search rolls") { focus = .search }
                        .keyboardShortcut("/", modifiers: [])
                        .disabled(model.library.isEmpty)
                    Button("Keyboard shortcuts") { browser.presentation = .shortcuts }
                        .keyboardShortcut("/", modifiers: .shift)
                }
                .hidden()
            }
        }
    }

    private var heading: some View {
        let size: CGFloat = pinned && !metrics.stacked ? 22 : metrics.compact ? 26 : 32
        let layout = metrics.stacked
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 2))
            : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 12))
        return layout {
            Text("Rolls")
                .font(DisplayFace.font(size: size, face: "SemiBold"))
                .tracking(-size * 0.044)
                .foregroundStyle(Graphite.text)
                .lineLimit(1)
                .minimumScaleFactor(0.9)
                .layoutPriority(1)
                .accessibilityAddTraits(.isHeader)
            Text(verbatim: summary)
                .foregroundStyle(Graphite.secondaryText)
                .font(Graphite.Typeface.body.monospacedDigit())
                .lineLimit(1)
                .minimumScaleFactor(0.86)
        }
    }

    private var search: some View {
        let shape = RoundedRectangle(cornerRadius: Graphite.Metric.actionRadius, style: .continuous)
        let borderColor = contrast == .increased ? Graphite.strongBorder : Graphite.border
        return HStack(spacing: 7) {
            Button { focus = .search } label: {
                Image(systemName: "magnifyingglass").font(.system(size: 13, weight: .medium))
            }
            .buttonStyle(.plain)
            .focusEffectDisabled()
            .keyboardShortcut("f")
            .disabled(model.isSheetShown || model.isImportSourceShown || browser.presentation != nil || model.renamingRoll != nil)
            .accessibilityLabel("Search rolls")
            TextField("Search rolls", text: $browser.query)
                .textFieldStyle(.plain)
                .foregroundStyle(Graphite.text)
                .focusEffectDisabled()
                .focused($focus, equals: .search)
                .onExitCommand {
                    guard !model.isImportSourceShown else { return }
                    if browser.query.isEmpty { focus = .library } else { browser.query = "" }
                }
            if !browser.query.isEmpty {
                Button { browser.query = ""; focus = .search } label: {
                    Image(systemName: "xmark.circle.fill").font(.system(size: 12))
                }
                .buttonStyle(.plain)
                .focusEffectDisabled()
                .accessibilityLabel("Clear search")
            } else if !focused {
                Text("⌘F")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(Graphite.tertiaryText)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(Graphite.ink(0.09), in: RoundedRectangle(cornerRadius: 4.5, style: .continuous))
                    .accessibilityHidden(true)
            }
        }
        .font(DisplayFace.font(size: metrics.controlType))
        .foregroundStyle(Graphite.tertiaryText)
        .padding(.horizontal, 11)
        .frame(width: metrics.compact ? 156 : min(244, max(176, metrics.width * 0.175)))
        .frame(height: Graphite.Metric.actionHeight)
        .background(shape.fill(Graphite.isDark ? Color.black.opacity(0.20) : Graphite.well.opacity(0.65)))
        .overlay {
            shape.strokeBorder(borderColor, lineWidth: 1)
                .allowsHitTesting(false)
        }
        .contentShape(shape)
        .onTapGesture { focus = .search }
        .animation(reduceMotion ? nil : Graphite.Motion.quick, value: focused)
        .help("Search by roll name, date or source (⌘F)")
    }

    private var order: some View {
        let title = browser.oldestFirst ? "Oldest first" : "Newest first"
        let shape = RoundedRectangle(cornerRadius: Graphite.Metric.actionRadius, style: .continuous)
        return Menu {
            Picker("Sort rolls", selection: $browser.oldestFirst) {
                Text("Newest first").tag(false)
                Text("Oldest first").tag(true)
            }
            .pickerStyle(.inline)
            .labelsHidden()
        } label: {
            HStack(spacing: metrics.compact ? 6 : 8) {
                if !metrics.compact {
                    Image(systemName: "arrow.up.arrow.down")
                        .font(.system(size: 12.5, weight: .regular))
                        .accessibilityHidden(true)
                }
                Text(verbatim: title)
                    .font(Graphite.Typeface.secondaryAction)
                Image(systemName: "chevron.down")
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(Graphite.secondaryText)
            }
            .foregroundStyle(Graphite.text)
            .padding(.horizontal, metrics.compact ? 10 : 12)
            .frame(height: Graphite.Metric.actionHeight)
            .background {
                if reduceTransparency {
                    shape.fill(Graphite.floatingOpaque)
                }
                shape.fill(Graphite.ink(orderHovered ? 0.06 : 0))
            }
            .overlay {
                if contrast == .increased {
                    shape.strokeBorder(Graphite.strongBorder, lineWidth: 1)
                }
            }
            .overlay {
                PointerLight(spot: spot, shape: shape)
            }
            .glassEffect(reduceTransparency ? .identity : Graphite.controlGlass(isEnabled: true), in: shape)
            .contentShape(shape)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(title)
        }
        .graphiteMenu()
        .onHover { orderHovered = $0 }
        .onContinuousHover { spot.follow($0) }
        .animation(reduceMotion ? nil : Graphite.Motion.quick, value: orderHovered)
        .accessibilityLabel("Sort rolls")
        .accessibilityValue(title)
        .help("Sort rolls")
    }

    private var layoutPicker: some View {
        GraphiteSegmented(
            role: .tabs,
            selection: Binding(
                get: { AppearanceSettings.shared.rollsLayout },
                set: { browser.switchLayout(to: $0, settings: .shared, model: model) }
            ),
            segments: [
                .init(value: .filmstrips, title: RollsLayout.filmstrips.title,
                      help: "Browse rolls as filmstrips", symbol: "film"),
                .init(value: .covers, title: RollsLayout.covers.title,
                      help: "Browse rolls as cover mosaics", symbol: "square.grid.2x2"),
            ],
            size: .regular
        )
        .fixedSize()
        .accessibilityLabel("Roll layout")
    }

    private var importButton: some View {
        Button { model.showImportSource() } label: {
            Label("Import roll", systemImage: "plus")
                .labelStyle(GraphiteActionLabelStyle())
        }
        .buttonStyle(.graphite(.primary))
        .fixedSize()
        .disabled(!model.canShowImportSource)
        .help(model.importSourceHelp)
    }

    private var pinnedBackdrop: some View {
        ZStack(alignment: .bottom) {
            if reduceTransparency || contrast == .increased {
                Graphite.workspace
            } else {
                ZStack {
                    Rectangle().fill(.ultraThinMaterial)
                    Graphite.workspace.opacity(Graphite.isDark ? 0.80 : 0.84)
                }
            }
            (contrast == .increased ? Graphite.strongBorder : Graphite.hairline)
                .frame(height: 1)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .shadow(color: Color.black.opacity(Graphite.isDark ? 0.18 : 0.05), radius: 6, y: 2)
        .accessibilityHidden(true)
    }
}

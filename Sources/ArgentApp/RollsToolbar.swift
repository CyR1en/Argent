import SwiftUI

@MainActor enum RollsStyle {
    private static var graphite: Bool { AppearanceSettings.shared.themeID == "graphite" && Graphite.isDark }
    static var ground: Color { Graphite.workspace }
    static var accent: Color { graphite ? Color(red: 0.94, green: 0.69, blue: 0.44) : Graphite.selection }
    static var primary: Color { graphite ? Color(red: 0.97, green: 0.90, blue: 0.80) : Graphite.primaryTop }
    static var field: Color { Graphite.isDark ? .black.opacity(0.22) : .white.opacity(0.52) }
}

struct RollsMetrics {
    let width: CGFloat

    var compact: Bool { width <= 860 }
    var wide: Bool { width >= 1660 }
    var stacked: Bool { width < 918 }
    var margin: CGFloat {
        let inset = compact ? 0.037 : width <= 1060 ? 0.04 : width < 1280 ? 0.045 : 0.054
        return max(24, width * inset, (width - 1420) / 2)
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
    var coverColumns: Int { width <= 775 ? 2 : 3 }
    var coverGap: CGFloat { compact ? 16 : width <= 1060 ? 20 : 26 }
    var rowSpacing: CGFloat { compact ? 17 : min(27, max(20, width * 0.017)) }
    var top: CGFloat { compact ? 11 : min(36, max(17, width * 0.0295 - 13)) }
    var toolbarHeight: CGFloat { stacked ? 86 : 74 }
    var controlHeight: CGFloat { compact ? 33 : wide ? 38 : 37 }
    var smallType: CGFloat { compact ? 12 : width < 1280 ? 13 : wide ? 15 : 14 }
    var controlType: CGFloat { compact ? 13 : wide ? 15 : 14 }
}

struct RollsOptionsMenu: View {
    let browser: RollsBrowser
    @Environment(RollModel.self) private var model
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var hovered = false

    var body: some View {
        @Bindable var settings = AppearanceSettings.shared
        let active = hovered && isEnabled
        Menu {
            Toggle("Use side rail", isOn: $settings.rollsUseSideRail)
            Section("Filmstrip appearance") {
                Toggle("Show film edges", isOn: $settings.showsFilmEdges)
                Toggle("Show import sources", isOn: $settings.showsRollSources)
            }
            .disabled(settings.rollsLayout != .filmstrips)
            Divider()
            Button("Keyboard shortcuts") { browser.presentation = .shortcuts }
            Button("Settings…") { model.toggleSettingsPage() }
        } label: {
            RailGlyph(symbol: "gearshape", size: Graphite.Metric.actionHeight, iconSize: 16, isActive: active,
                      progress: model.modelPacksFraction, wantsAttention: model.modelPacksWantAttention)
                .background {
                    if reduceTransparency {
                        Circle().fill(Graphite.floatingOpaque)
                    }
                    Circle().fill(Graphite.ink(active ? 0.06 : 0))
                }
                .overlay {
                    if contrast == .increased {
                        Circle().strokeBorder(Graphite.strongBorder, lineWidth: 1)
                            .allowsHitTesting(false)
                    }
                }
                .glassEffect(reduceTransparency ? .identity : Graphite.controlGlass(isEnabled: isEnabled), in: Circle())
                .contentShape(Circle())
        }
        .graphiteMenu()
        .opacity(isEnabled ? 1 : 0.42)
        .onHover { hovered = $0 }
        .animation(reduceMotion ? nil : Graphite.Motion.quick, value: active)
        .accessibilityLabel("Library options and settings")
        .help("Library options and settings")
    }
}

struct RollsToolbar: View {
    @Bindable var browser: RollsBrowser
    let metrics: RollsMetrics
    let summary: String
    let pinned: Bool
    @Environment(RollModel.self) private var model
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @FocusState.Binding var focus: RollsPage.Focus?
    @State private var hovered: Control?

    private enum Control: Hashable { case order, layout(RollsLayout), add }
    private var focused: Bool { focus == .search }

    var body: some View {
        HStack(spacing: metrics.compact ? 7 : 10) {
            heading
            Spacer(minLength: 2)
            if !model.library.isEmpty {
                search
                order
                layoutPicker
            }
            Button { model.showImportSource() } label: {
                HStack(spacing: metrics.compact ? 5 : 8) {
                    Image(systemName: "plus").font(.system(size: 13, weight: .semibold))
                    Text("Import roll")
                        .font(DisplayFace.font(size: metrics.controlType, face: "SemiBold"))
                }
                .foregroundStyle(Graphite.onPrimary)
                .padding(.horizontal, metrics.compact ? 11 : 16)
                .frame(height: metrics.controlHeight)
                .background(RollsStyle.primary, in: .rect(cornerRadius: 9))
                .brightness(hovered == .add ? (Graphite.isDark ? 0.06 : -0.06) : 0)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .fixedSize()
            .onHover { hovered = $0 ? .add : nil }
            .disabled(!model.canShowImportSource)
            .help(model.importSourceHelp)
            .padding(.leading, metrics.compact ? 0 : 6)
        }
        .frame(width: metrics.column, height: metrics.toolbarHeight)
        .frame(maxWidth: .infinity)
        .background {
            if pinned {
                RollsStyle.ground
                    .overlay(alignment: .bottom) { Graphite.hairline.frame(height: 1) }
            }
        }
        .animation(reduceMotion ? nil : Graphite.Motion.quick, value: pinned)
        .animation(reduceMotion ? nil : Graphite.Motion.quick, value: hovered)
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
        let size = pinned && !metrics.stacked ? 26 : max(35, min(49, metrics.width * 0.0315))
        let layout = metrics.stacked
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 0))
            : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 16))
        return layout {
            Text("Rolls")
                .font(DisplayFace.font(size: size, face: "SemiBold"))
                .tracking(-size * 0.044)
                .foregroundStyle(Graphite.text)
                .accessibilityAddTraits(.isHeader)
            Text(verbatim: summary)
                .foregroundStyle(Graphite.secondaryText)
                .font(DisplayFace.font(size: metrics.compact ? 12.5 : metrics.controlType).monospacedDigit())
                .lineLimit(1)
                .minimumScaleFactor(0.86)
        }
    }

    private var search: some View {
        HStack(spacing: 7) {
            Button { focus = .search } label: {
                Image(systemName: "magnifyingglass").font(.system(size: 13, weight: .medium))
            }
            .buttonStyle(.plain)
            .keyboardShortcut("f")
            .disabled(model.isSheetShown || model.isImportSourceShown)
            .accessibilityLabel("Search rolls")
            TextField("Search rolls", text: $browser.query)
                .textFieldStyle(.plain)
                .foregroundStyle(Graphite.text)
                .focused($focus, equals: .search)
                .onExitCommand {
                    if browser.query.isEmpty { focus = .library } else { browser.query = "" }
                }
            if !browser.query.isEmpty {
                Button { browser.query = ""; focus = .search } label: {
                    Image(systemName: "xmark.circle.fill").font(.system(size: 12))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear search")
            } else if !focused {
                Text("⌘F")
                    .font(.system(size: 11))
                    .accessibilityHidden(true)
            }
        }
        .font(DisplayFace.font(size: metrics.controlType))
        .foregroundStyle(Graphite.tertiaryText)
        .padding(.horizontal, 11)
        .frame(width: metrics.compact ? 154 : min(280, max(181, metrics.width * 0.176)))
        .frame(height: metrics.controlHeight)
        .background(RollsStyle.field, in: .rect(cornerRadius: 9))
        .overlay { border(focused: focused) }
        .contentShape(Rectangle())
        .onTapGesture { focus = .search }
        .help("Search by roll name, date or source (⌘F)")
    }

    private var order: some View {
        let title = browser.oldestFirst ? "Oldest first" : "Newest first"
        return Menu {
            Picker("Sort rolls", selection: $browser.oldestFirst) {
                Text("Newest first").tag(false)
                Text("Oldest first").tag(true)
            }
            .pickerStyle(.inline)
            .labelsHidden()
        } label: {
            HStack(spacing: metrics.compact ? 6 : 9) {
                if !metrics.compact {
                    RollsGlyph.sort
                        .stroke(style: RollsGlyph.stroke)
                        .frame(width: 16, height: 16)
                        .scaleEffect(x: 1, y: browser.oldestFirst ? -1 : 1)
                        .accessibilityHidden(true)
                }
                Text(verbatim: title)
                    .font(DisplayFace.font(size: metrics.controlType, face: "Medium"))
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(Graphite.secondaryText)
            }
            .foregroundStyle(Graphite.text)
            .padding(.horizontal, metrics.compact ? 10 : 14)
            .frame(height: metrics.controlHeight)
            .background(Graphite.ink(hovered == .order ? 0.095 : 0.052), in: .rect(cornerRadius: 9))
            .overlay { border() }
            .contentShape(Rectangle())
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(title)
        }
        .graphiteMenu()
        .onHover { hovered = $0 ? .order : nil }
        .accessibilityLabel("Sort rolls")
        .accessibilityValue(title)
        .help("Sort rolls")
    }

    private var layoutPicker: some View {
        HStack(spacing: 1) {
            ForEach(RollsLayout.allCases, id: \.self) { layout in
                let selected = AppearanceSettings.shared.rollsLayout == layout
                Button {
                    browser.switchLayout(to: layout, settings: .shared, model: model)
                } label: {
                    Group {
                        if layout == .filmstrips {
                            RollsGlyph.strips.stroke(style: RollsGlyph.stroke)
                                .frame(width: 19, height: 19)
                        } else {
                            Image(systemName: "square.grid.2x2")
                                .font(.system(size: 14, weight: .medium))
                        }
                    }
                    .frame(width: metrics.compact ? 30 : 34, height: metrics.controlHeight - 6)
                    .foregroundStyle(selected ? Graphite.text : Graphite.tertiaryText)
                    .background(Graphite.ink(selected ? 0.16 : hovered == .layout(layout) ? 0.08 : 0), in: .rect(cornerRadius: 6))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .onHover { hovered = $0 ? .layout(layout) : nil }
                .accessibilityLabel(layout.title)
                .accessibilityAddTraits(selected ? .isSelected : [])
                .help(layout.title)
            }
        }
        .padding(3)
        .background(RollsStyle.field, in: .rect(cornerRadius: 9))
        .overlay { border() }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Roll layout")
    }

    private func border(focused: Bool = false) -> some View {
        RoundedRectangle(cornerRadius: 9, style: .continuous)
            .strokeBorder(focused ? RollsStyle.accent : contrast == .increased ? Graphite.strongBorder : Graphite.border,
                          lineWidth: focused ? 1.5 : 1)
            .allowsHitTesting(false)
    }
}

private enum RollsGlyph: Shape {
    case strips, sort

    static let stroke = StrokeStyle(lineWidth: 1.25, lineCap: .round, lineJoin: .round)

    func path(in rect: CGRect) -> Path {
        var path = Path()
        switch self {
        case .strips:
            for y: CGFloat in [4, 14] {
                path.addRoundedRect(in: CGRect(x: 2.5, y: y, width: 19, height: 6), cornerSize: CGSize(width: 1.5, height: 1.5))
                for x: CGFloat in [9, 15] {
                    path.move(to: CGPoint(x: x, y: y))
                    path.addLine(to: CGPoint(x: x, y: y + 6))
                }
            }
        case .sort:
            for i in 0...2 {
                let y = 5 + CGFloat(i) * 5.5
                path.move(to: CGPoint(x: 3, y: y))
                path.addLine(to: CGPoint(x: CGFloat(15 - i * 4), y: y))
            }
            path.move(to: CGPoint(x: 17, y: 9))
            path.addLine(to: CGPoint(x: 17, y: 20))
            path.move(to: CGPoint(x: 13, y: 16))
            path.addLine(to: CGPoint(x: 17, y: 20))
            path.addLine(to: CGPoint(x: 21, y: 16))
        }
        return path.applying(CGAffineTransform(scaleX: rect.width / 24, y: rect.height / 24))
    }
}

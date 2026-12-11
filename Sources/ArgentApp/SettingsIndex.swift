import ArgentRoll
import SwiftUI

extension SettingsPane {
    var title: String {
        switch self {
        case .appearance: "Appearance"
        case .workspace: "Workspace"
        case .models: "Models"
        case .develop: "Develop"
        case .agents: "Agents"
        case .updates: "Updates"
        case .about: "About"
        }
    }

    var symbol: String {
        switch self {
        case .appearance: "circle.lefthalf.filled"
        case .workspace: "macwindow"
        case .models: "cube"
        case .develop: "square.and.arrow.up"
        case .agents: "sparkles"
        case .updates: "arrow.triangle.2.circlepath"
        case .about: "info.circle"
        }
    }

    /// The line under the pane's title. About has a heading of its own.
    var note: String {
        switch self {
        case .appearance: "A theme, and whether Argent shows its light or its dark version."
        case .workspace: "What surrounds your photographs: the window, the frame view and the Rolls page."
        case .models: "Optional downloads that Masks and Remove run on this Mac."
        case .develop: "How much of this Mac Argent may use while it develops a roll."
        case .agents: "Let an app that runs agents see and adjust the open roll."
        case .updates: "How new builds of Argent reach this Mac."
        case .about: ""
        }
    }

    /// The index sets its panes in three groups, a little room above each: how Argent looks, what it works with, and Argent
    /// itself.
    var startsGroup: Bool { self == .models || self == .updates }
}

/// How a pane is set now, in a few words under its name in the index, so the page's settings read at a glance.
@MainActor enum SettingsSummary {
    /// "Graphite, Dark": the theme and the version of it that shows. A version named as its theme is said once ("Dracula").
    static func appearance(_ settings: AppearanceSettings) -> String {
        let theme = settings.theme
        let version: String
        if let light = theme.light, !settings.palette.isDark {
            version = light.title
        } else if theme.light == nil, theme.dark.count == 1 {
            // Its one version is titled "Dark only", for the theme grid; here the theme's name beside it says the rest.
            version = "Dark"
        } else {
            version = settings.darkVersion(of: theme).title
        }
        return version == theme.name ? theme.name : "\(theme.name), \(version)"
    }

    static func workspace(showsAmbientSurround: Bool) -> String {
        showsAmbientSurround ? "Ambient surround" : "Neutral surround"
    }

    /// A download under way first, then one that failed, then how many of the packs are here.
    static func models(_ packs: [(phase: ModelPackPhase, isInstalled: Bool)]) -> String {
        for pack in packs {
            guard case .running(let step) = pack.phase else { continue }
            if case .downloading(let fraction) = step {
                return "Downloading, \(fraction.formatted(.percent.precision(.fractionLength(0))))"
            }
            return "Installing…"
        }
        if packs.contains(where: { if case .failed = $0.phase { true } else { false } }) { return "Download failed" }
        let installed = packs.count(where: \.isInstalled)
        if installed == 0 { return "None installed" }
        if installed == packs.count { return packs.count == 2 ? "Both installed" : "Installed" }
        return "\(installed) of \(packs.count) installed"
    }

    static func develop(_ settings: DevelopMemorySettings) -> String {
        let amount = settings.choice == .default ? DevelopMemoryCard.amount(settings.defaultTarget) : settings.choice.title
        return "Up to \(amount)"
    }

    static func agents(isEnabled: Bool, connected: Int) -> String {
        guard isEnabled else { return "Off" }
        return connected > 0 ? "On, \(connected) connected" : "On"
    }

    static func updates(_ channel: UpdateChannel) -> String {
        "\(channel.title) channel"
    }
}

/// The index's coordinate space, in which each pane's row says where it is for the lens.
private let settingsIndexSpace = "settingsIndex"

/// The Settings page's index, down its leading edge: the page's title, its panes, each with how it is set under its name, and
/// the line that says changes are saved. The pane shown has a lens under it, which goes to the next as the rail's does
/// (`Drop`); a click or the arrow keys choose a pane.
struct SettingsIndex: View {
    static let width: CGFloat = 216
    static let rowHeight: CGFloat = 46
    static let rowRadius: CGFloat = 11
    /// The index is set a little into the sheet: black over the workspace, so a dark theme's words gain contrast and a
    /// light theme's keep 4.5 to 1 (`ThemeTests`).
    static func groundShade(isDark: Bool) -> Double { isDark ? 0.11 : 0.03 }
    /// The lens under the pane shown: white over the index's ground, as much as leaves a dark theme's secondary text at
    /// 4.5 to 1 on it (`ThemeTests`).
    static func lensLight(isDark: Bool) -> Double { isDark ? 0.09 : 0.62 }
    /// The highlight under the pointer, in the theme's ink over the index's ground.
    static let hoverInk = 0.055

    let selection: SettingsPane
    let summary: (SettingsPane) -> String
    let select: (SettingsPane) -> Void

    @Environment(RollModel.self) private var model
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var frames: [SettingsPane: CGRect] = [:]
    @FocusState private var hasKeyboard: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Settings")
                .font(Graphite.Typeface.pageTitle)
                .foregroundStyle(Graphite.text)
                .padding(.horizontal, 10)
                .accessibilityAddTraits(.isHeader)
            panes
                .padding(.top, Graphite.Metric.l)
            Spacer(minLength: Graphite.Metric.m)
            // Short enough for the index's width at the caption's size; said in full to VoiceOver.
            Label("Saved automatically", systemImage: "checkmark.circle")
                .font(Graphite.Typeface.caption)
                .foregroundStyle(Graphite.secondaryText)
                .lineLimit(1)
                .padding(.horizontal, 10)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Changes are saved automatically")
        }
        .padding(.horizontal, Graphite.Metric.m)
        .padding(.top, 16)
        .padding(.bottom, 14)
        .frame(width: Self.width, alignment: .leading)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(Color.black.opacity(Self.groundShade(isDark: Graphite.isDark)))
        .overlay(alignment: .trailing) {
            (contrast == .increased ? Graphite.strongBorder : Graphite.hairline)
                .frame(width: 1)
                .accessibilityHidden(true)
        }
    }

    private var panes: some View {
        VStack(spacing: 0) {
            ForEach(SettingsPane.allCases, id: \.self) { pane in
                SettingsIndexRow(pane: pane, summary: summary(pane), isSelected: pane == selection) {
                    // A click leaves the keyboard here, where the arrows go on from it.
                    hasKeyboard = true
                    select(pane)
                }
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(settingsIndexSpace)) } action: { frames[pane] = $0 }
                .padding(.top, pane.startsGroup ? 10 : 0)
            }
        }
        .background(alignment: .topLeading) { lens }
        .coordinateSpace(.named(settingsIndexSpace))
        .hoverGlide(axis: .vertical, ink: Self.hoverInk, depth: 0.97)
        .focusable()
        .focused($hasKeyboard)
        // The lens says where the keyboard is, as the mask list's selection does: no ring round the list.
        .focusEffectDisabled()
        .onKeyPress(.upArrow) { step(-1) }
        .onKeyPress(.downArrow) { step(1) }
        // The page opens with the keys here, so the arrows go through its panes at once; and has them back after a sheet.
        .onAppear { hasKeyboard = true }
        .restoreWorkspaceFocus { hasKeyboard = true }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Settings panes")
    }

    @ViewBuilder private var lens: some View {
        if let frame = frames[selection] {
            Drop(id: selection, span: Span(start: frame.minY, end: frame.maxY)) { span in
                SettingsIndexLens()
                    .frame(width: frame.width, height: max(0, span.length))
                    .offset(x: frame.minX, y: span.start)
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }

    /// Under a workspace sheet the keys are the sheet's.
    private func step(_ offset: Int) -> KeyPress.Result {
        guard !model.isSheetShown else { return .ignored }
        let all = SettingsPane.allCases
        guard let at = all.firstIndex(of: selection), all.indices.contains(at + offset) else { return .handled }
        select(all[at + offset])
        return .handled
    }
}

/// The lens under the index's pane shown, drawn on the sheet: lighter than the ground it is on, with a fine edge.
private struct SettingsIndexLens: View {
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        let isDark = Graphite.isDark
        let shape = RoundedRectangle(cornerRadius: SettingsIndex.rowRadius, style: .continuous)
        shape
            .fill(Color.white.opacity(SettingsIndex.lensLight(isDark: isDark)))
            .overlay {
                shape.strokeBorder(contrast == .increased ? Graphite.strongBorder : isDark ? Color.white.opacity(0.14) : Color.black.opacity(0.10),
                                   lineWidth: contrast == .increased ? 1 : 0.5)
            }
            .shadow(color: Color.black.opacity(isDark ? 0.22 : 0.10), radius: 2, y: 1)
    }
}

/// A pane in the index: its symbol, its name, and how it is set.
private struct SettingsIndexRow: View {
    let pane: SettingsPane
    let summary: String
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 11) {
                Image(systemName: pane.symbol)
                    .font(.system(size: 15))
                    .foregroundStyle(isSelected ? Graphite.text : Graphite.secondaryText)
                    .frame(width: 20)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: pane.title)
                        .font(isSelected ? Graphite.Typeface.chipTitle : Graphite.Typeface.label)
                        .foregroundStyle(Graphite.text)
                    Text(verbatim: summary)
                        .font(Graphite.Typeface.caption.monospacedDigit())
                        .foregroundStyle(Graphite.secondaryText)
                }
                .lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .frame(height: SettingsIndex.rowHeight)
            .contentShape(RoundedRectangle(cornerRadius: SettingsIndex.rowRadius, style: .continuous))
        }
        .buttonStyle(SettingsIndexRowStyle(isSelected: isSelected))
        .help(pane.note)
        .accessibilityLabel(pane.title)
        .accessibilityValue(summary)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

/// The row is drawn plainly: the index's shared highlight is under it for the pointer, and the lens once it is chosen.
private struct SettingsIndexRowStyle: ButtonStyle {
    let isSelected: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .joinsHoverGlide(radius: SettingsIndex.rowRadius, isPressed: configuration.isPressed, isJoined: !isSelected)
    }
}

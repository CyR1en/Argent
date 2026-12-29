import AppKit
import SwiftUI

/// The colours are the chosen theme's (Themes.swift, Roll workflow section 16). Each token reads
/// `AppearanceSettings`, which is observable, so a view that draws with one follows a change of theme
/// or Mode; code that draws outside a view's body, an `NSView`'s `draw`, has its representable read
/// `palette` in its update so that it is asked to draw again.
@MainActor enum Graphite {
    private static var colors: GraphiteColors { AppearanceSettings.shared.colors }

    static var palette: ThemePalette { AppearanceSettings.shared.palette }
    static var isDark: Bool { colors.isDark }

    static var chrome: Color { colors.chrome }
    static var workspace: Color { colors.workspace }
    static var photoSurround: Color { colors.photoSurround }
    static var well: Color { colors.well }
    static var placeholder: Color { colors.placeholder }
    static var control: Color { colors.control }

    static func ink(_ opacity: Double) -> Color { colors.ink.opacity(opacity) }
    static func inkNSColor(_ opacity: CGFloat) -> NSColor {
        (isDark ? NSColor.white : NSColor.black).withAlphaComponent(opacity)
    }
    static var hoverFill: Color { ink(0.06) }

    static var text: Color { colors.text }
    static var secondaryText: Color { colors.secondaryText }
    static var shellText: Color { colors.ink }
    static var shellSecondaryText: Color { colors.shellSecondaryText }
    static var tertiaryText: Color { colors.tertiaryText }

    static var hairline: Color { ink(0.09) }
    static var border: Color { ink(0.12) }
    static var strongBorder: Color { colors.strongBorder }
    static var selection: Color { colors.selection }
    /// The accent for what is drawn on a photograph, or on film.
    static var pictureAccent: Color { AppearanceSettings.shared.pictureAccent }

    static var segmentThumb: Color { colors.segmentThumb }

    static var primaryTop: Color { colors.primaryTop }
    static var primaryBottom: Color { colors.primaryBottom }
    static var onPrimary: Color { colors.onPrimary }
    static var controlTint: Color { colors.controlTint }

    static var floatingOpaque: Color { colors.floatingOpaque }
    static let shadow = Color.black.opacity(0.30)

    enum Typeface {
        static let pageTitle = DisplayFace.font(size: 28, face: "SemiBold")
        static let panelTitle = Font.system(size: 19, weight: .semibold)
        static let wordmark = DisplayFace.font(size: 20, face: "SemiBold")
        static let sectionTitle = Font.system(size: 15, weight: .semibold)
        static let row = Font.system(size: 15)
        static let chipTitle = Font.system(size: 13, weight: .semibold)
        static let action = Font.system(size: 14, weight: .semibold)
        static let secondaryAction = Font.system(size: 13)
        static let body = Font.system(size: 13)
        static let label = Font.system(size: 13)
        static let small = Font.system(size: 12)
        static let pageSection = Font.system(size: 11, weight: .semibold)
        static let pill = Font.system(size: 10, weight: .semibold)
        static let caption = Font.system(size: 11)
        static let number = Font.system(size: 13).monospacedDigit()
    }

    enum Metric {
        /// The strip across the window's top: the window's buttons, the roll's title and the
        /// view's actions on one centre line. A unified title bar's height, so macOS centres its
        /// buttons on the same line (`WindowChrome`).
        static let titleStripHeight: CGFloat = 52
        /// Where the strip's "Argent" starts: clear of the window's close, minimize and zoom
        /// buttons, which end about 78 points in.
        static let titleStripLeading: CGFloat = 94

        static let railCapsuleWidth: CGFloat = 46
        static let railWidth: CGFloat = railCapsuleWidth + 2 * workspaceInset
        static let railCapsulePadding: CGFloat = 4
        static let railGap: CGFloat = 10
        static let railSlot: CGFloat = 38
        static let railBackPod: CGFloat = 40
        static let railUtilityPod: CGFloat = 36
        static let railItem: CGFloat = 40
        static let railItemRadius: CGFloat = 10
        static let railIcon: CGFloat = 17

        /// The gap around everything that stands on the window's shell: the workspace, the panel beside it and the rail.
        static let workspaceInset: CGFloat = 6
        /// As macOS 27 rounds this window's corners.
        static let windowRadius: CGFloat = 16
        /// Around the same center as the window's corner, so that the gap is as wide at the bend as at the sides.
        static let workspaceRadius: CGFloat = windowRadius - workspaceInset
        static let edge: CGFloat = 18

        static let actionHeight: CGFloat = 32
        static let actionRadius: CGFloat = 8
        static let controlHeight: CGFloat = 28
        static let controlRadius: CGFloat = 7
        /// The column a form's rows keep their names in.
        static let controlLabel: CGFloat = 84
        static let segmentRadius: CGFloat = 6

        static let dockHeight: CGFloat = 54
        static let dockRadius: CGFloat = 13
        static let dockInset: CGFloat = 12
        static let dockTop: CGFloat = dockHeight + dockInset
        static let dockBand: CGFloat = dockTop + 10
        static let panelRadius: CGFloat = 16

        static let inspectorPanelWidth: CGFloat = 280
        /// What a panel beside the workspace takes of its width: the panel and the gap past it.
        static let inspectorWidth: CGFloat = inspectorPanelWidth + workspaceInset
        static let inspectorPadding: CGFloat = 20
        static let adjustPanelWidth: CGFloat = 320
        static let adjustSpine: CGFloat = 44
        static let adjustInspectorWidth: CGFloat = adjustPanelWidth + workspaceInset
        static let adjustPadding: CGFloat = 16
        static let adjustColumn: CGFloat = adjustPanelWidth - adjustSpine - 2 * adjustPadding
        static let adjustFoot: CGFloat = 56

        static let thumbnailRadius: CGFloat = 4

        static let xs: CGFloat = 4
        static let s: CGFloat = 8
        static let m: CGFloat = 12
        static let l: CGFloat = 16
        static let xl: CGFloat = 24
    }

    enum Motion {
        static let quick = ease(0.15)
        static let panel = ease(0.22)

        static let press = spring(0.2, 0.85)
        static let release = spring(0.42, 0.5)
        static let swell = spring(0.3, 0.78)
        static let follow = spring(0.12, 0.92)
        static let lead = spring(0.3, 0.84)
        static let trail = spring(0.46, 0.9)
        static let glide = spring(0.32, 0.86)
        static let land = spring(0.36, 0.55)
        static let arrive = spring(0.46, 0.72)
        static let reshape = spring(0.42, 0.76)
        static let bud = spring(0.52, 0.74)
        static let surface = spring(0.43, 0.87)
        static let hero = restingSpring(0.46, 0.86)
        static let settle = spring(0.4, 0.85)
        static let wipe = spring(0.5, 0.86)
        static let value = spring(0.36, 0.9)

        static let runGap: CFTimeInterval = 0.3

        static func spring(_ response: Double, _ damping: Double) -> Animation {
            .spring(response: response * slow, dampingFraction: damping)
        }

        static func restingSpring(_ response: Double, _ damping: Double) -> Animation {
            Animation(RestingSpring(response: response * slow, dampingFraction: damping))
        }

        static func ease(_ duration: Double) -> Animation {
            .easeOut(duration: duration * slow)
        }

        static let slow: Double = {
            #if DEBUG
            if let asked = ProcessInfo.processInfo.environment["ARGENT_MOTION_SLOW"].flatMap(Double.init), asked >= 1 { return asked }
            #endif
            return 1
        }()
    }
}

extension EnvironmentValues {
    @Entry var isOnGlass = false
}

extension Graphite {
    static func primaryGlass(isEnabled: Bool = true) -> Glass {
        Glass.regular.tint(primaryTop.opacity(0.9)).interactive(isEnabled)
    }

    static func controlGlass(isEnabled: Bool = true) -> Glass {
        Glass.regular.interactive(isEnabled)
    }
}

struct GraphiteButtonStyle: ButtonStyle {
    enum Kind { case primary, secondary, quiet, icon }
    enum Size { case regular, small, large }

    /// The ink under a quiet button while what it opens is shown.
    static let openInk = 0.13

    var kind: Kind = .secondary
    var size: Size = .regular
    var isOn = false

    func makeBody(configuration: Configuration) -> some View {
        GraphiteButton(configuration: configuration, style: self)
    }

    var height: CGFloat {
        switch size {
        case .regular: Graphite.Metric.actionHeight
        case .small: Graphite.Metric.controlHeight
        case .large: 36
        }
    }
}

extension ButtonStyle where Self == GraphiteButtonStyle {
    static func graphite(_ kind: GraphiteButtonStyle.Kind, size: GraphiteButtonStyle.Size = .regular,
                         isOn: Bool = false) -> GraphiteButtonStyle {
        GraphiteButtonStyle(kind: kind, size: size, isOn: isOn)
    }
}

extension View {
    /// The face of a field to type in: a menu's height, edge and inset.
    func fieldFace(inset: CGFloat = 12) -> some View { modifier(FieldFace(inset: inset)) }
}

private struct FieldFace: ViewModifier {
    let inset: CGFloat
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: Graphite.Metric.controlRadius, style: .continuous)
        content
            .padding(.horizontal, inset)
            .frame(height: Graphite.Metric.controlHeight)
            .background(shape.fill(Graphite.ink(0.05)))
            .overlay { shape.strokeBorder(contrast == .increased ? Graphite.strongBorder : Graphite.border, lineWidth: 1) }
            .opacity(isEnabled ? 1 : 0.42)
    }
}

private struct GraphiteButton: View {
    let configuration: ButtonStyle.Configuration
    let style: GraphiteButtonStyle
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.isOnGlass) private var isOnGlass
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.appearsActive) private var appearsActive
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.hoverGlide) private var hoverGlide
    @State private var spot = PointerSpot()

    private var radius: CGFloat {
        style.size == .small ? Graphite.Metric.controlRadius : Graphite.Metric.actionRadius
    }

    private var glides: Bool { style.kind == .quiet && hoverGlide != nil }
    private var isHovered: Bool { spot.isInside }

    var body: some View {
        let pressed = configuration.isPressed
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        configuration.label
            .font(font)
            .lineLimit(1)
            .foregroundStyle(foreground)
            .padding(.horizontal, horizontalPadding)
            .frame(minWidth: style.kind == .icon ? style.height : nil, minHeight: style.height)
            .background {
                if style.kind != .primary {
                    ToggleWash(isOn: style.isOn, shape: shape, color: Graphite.ink(onInk), spot: spot)
                }
            }
            .background { shape.fill(Graphite.ink(fill(pressed: pressed))) }
            .overlay {
                if showsBorder {
                    shape.strokeBorder(contrast == .increased ? Graphite.strongBorder : Graphite.border, lineWidth: 1)
                }
            }
            .overlay {
                if style.kind != .quiet {
                    PointerLight(spot: spot, shape: shape, isPressed: pressed, reach: 70, bloom: 44)
                }
            }
            .glassEffect(glass, in: shape)
            .contentShape(shape)
            .opacity(isEnabled ? 1 : 0.42)
            .onContinuousHover { spot.follow($0) }
            .animation(Graphite.Motion.quick, value: isHovered)
            .animation(reduceMotion ? nil : Graphite.Motion.ease(pressed ? 0.07 : 0.35), value: pressed)
            .pressSpring(pressed && glass == .identity)
            .joinsHoverGlide(radius: radius, isPressed: pressed, isJoined: glides)
            .focusEffectDisabled()
    }

    private var glass: Glass {
        switch style.kind {
        case .primary: Graphite.primaryGlass(isEnabled: isEnabled)
        case .secondary, .icon: isOnGlass ? .identity : Graphite.controlGlass(isEnabled: isEnabled)
        case .quiet: .identity
        }
    }

    private func fill(pressed: Bool) -> Double {
        switch style.kind {
        case .primary:
            return 0
        case .secondary, .icon:
            if isOnGlass { return pressed ? 0.13 : isHovered ? 0.09 : 0.05 }
            return pressed ? 0.08 : isHovered ? 0.04 : 0
        case .quiet:
            return pressed ? 0.12 : isHovered && !glides ? 0.07 : 0
        }
    }

    private var onInk: Double {
        switch style.kind {
        case .primary: 0
        case .secondary, .icon: isOnGlass ? 0.15 : (Graphite.isDark ? 0.22 : 0.14)
        case .quiet: GraphiteButtonStyle.openInk
        }
    }

    private var showsBorder: Bool {
        switch style.kind {
        case .primary: contrast == .increased
        case .secondary, .icon: isOnGlass || contrast == .increased
        case .quiet: false
        }
    }

    private var font: Font {
        switch style.kind {
        case .primary:
            switch style.size {
            case .small: .system(size: 12, weight: .semibold)
            case .regular: Graphite.Typeface.action
            case .large: .system(size: 15, weight: .semibold)
            }
        case .secondary, .icon: style.size == .small ? Graphite.Typeface.small : Graphite.Typeface.secondaryAction
        case .quiet: Graphite.Typeface.small
        }
    }

    private var horizontalPadding: CGFloat {
        switch style.kind {
        case .icon: 0
        case .quiet: 8
        default: style.size == .small ? 10 : 16
        }
    }

    private var foreground: Color {
        switch style.kind {
        // An inactive window's glass drops its tint, and the label then sits on the plain glass.
        case .primary: appearsActive ? Graphite.onPrimary : Graphite.text
        case .quiet: isHovered || style.isOn ? Graphite.text : Graphite.secondaryText
        default: Graphite.text
        }
    }
}

private struct ToggleWash<S: Shape>: View {
    let isOn: Bool
    let shape: S
    let color: Color
    let spot: PointerSpot
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var origin: CGPoint?
    @State private var spread: CGFloat
    @State private var strength: Double

    init(isOn: Bool, shape: S, color: Color, spot: PointerSpot) {
        self.isOn = isOn
        self.shape = shape
        self.color = color
        self.spot = spot
        _spread = State(initialValue: isOn ? 1 : 0)
        _strength = State(initialValue: isOn ? 1 : 0)
    }

    var body: some View {
        GeometryReader { proxy in
            let size = proxy.size
            let reach = hypot(size.width, size.height)
            shape.fill(color)
                .mask {
                    Circle()
                        .frame(width: 2 * reach, height: 2 * reach)
                        .scaleEffect(spread)
                        .position(origin ?? CGPoint(x: size.width / 2, y: size.height / 2))
                }
                .opacity(strength)
        }
        .allowsHitTesting(false)
        .onChange(of: isOn) { _, on in
            guard !reduceMotion else {
                spread = on ? 1 : 0
                strength = on ? 1 : 0
                return
            }
            if on {
                origin = spot.isInside ? spot.location : nil
                strength = 1
                withAnimation(Graphite.Motion.ease(0.42)) { spread = 1 }
            } else {
                withAnimation(Graphite.Motion.ease(0.25)) { strength = 0 } completion: {
                    if strength == 0 { spread = 0 }
                }
            }
        }
    }
}

extension View {
    func graphiteFloating(cornerRadius: CGFloat = Graphite.Metric.dockRadius) -> some View {
        modifier(FloatingSurface(cornerRadius: cornerRadius, isCard: false))
    }

    func graphiteCard(cornerRadius: CGFloat = Graphite.Metric.panelRadius) -> some View {
        modifier(FloatingSurface(cornerRadius: cornerRadius, isCard: true))
    }

    /// A card on a page. Only the page is behind it, so frost would show nothing and move its color by a different step in each theme.
    func graphitePageCard() -> some View {
        modifier(FloatingSurface(cornerRadius: Graphite.Metric.m, isCard: true, isSolid: true))
    }

    /// A panel that stands beside the workspace: the same solid sheet, on the same shell.
    func graphitePanel() -> some View { modifier(PanelSurface()) }
}

private struct PanelSurface: ViewModifier {
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: Graphite.Metric.workspaceRadius, style: .continuous)
        content
            .environment(\.isOnGlass, true)
            .background(Graphite.workspace)
            .clipShape(shape)
            .contentShape(shape)
            .background {
                WorkspaceShadow(isDark: Graphite.isDark, fill: Graphite.workspace, sparedLeadingGap: Graphite.Metric.workspaceInset)
            }
            .overlay {
                if contrast == .increased {
                    shape.strokeBorder(Graphite.strongBorder, lineWidth: 1)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
    }
}

/// Dims the whole window behind a question asked above every page, its title strip too, and takes the clicks there. The
/// window still moves by it.
struct WindowScrim: View {
    var body: some View {
        Color.black.opacity(0.3)
            .contentShape(Rectangle())
            .onTapGesture {}
            .gesture(WindowDragGesture())
            .ignoresSafeArea()
            .accessibilityHidden(true)
    }
}

struct FloatingSurface: ViewModifier {
    let cornerRadius: CGFloat
    let isCard: Bool
    var isSolid = false
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    static func tintOpacity(isCard: Bool, isDark: Bool) -> Double {
        isCard ? (isDark ? 0.60 : 0.66) : (isDark ? 0.88 : 0.80)
    }

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        let tintOpacity = Self.tintOpacity(isCard: isCard, isDark: Graphite.isDark)
        let isOpaque = isSolid || reduceTransparency
        content
            .environment(\.isOnGlass, true)
            .background {
                if isOpaque {
                    Graphite.floatingOpaque
                } else {
                    ZStack {
                        if isCard {
                            Rectangle().fill(.thinMaterial)
                        } else {
                            Rectangle().fill(.ultraThinMaterial)
                        }
                        Graphite.floatingOpaque.opacity(tintOpacity)
                    }
                }
            }
            .clipShape(shape)
            .contentShape(shape)
            .background {
                WorkspaceShadow(cornerRadius: cornerRadius, isDark: Graphite.isDark,
                                fill: Graphite.floatingOpaque, cutoutInterior: !isOpaque)
            }
            .overlay {
                shape.strokeBorder(contrast == .increased ? Graphite.strongBorder : Graphite.ink(0.09),
                                   lineWidth: contrast == .increased ? 1 : 0.75)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
    }
}

struct ContextTitle: View {
    let title: String
    let subtitle: String
    var shortSubtitle: String?
    var detail: String?
    var badge: String?

    var body: some View {
        VStack(spacing: 1) {
            HStack(spacing: 6) {
                Text(verbatim: title)
                    .font(Graphite.Typeface.chipTitle)
                    .foregroundStyle(Graphite.shellText)
                    .truncationMode(.middle)
                if let badge {
                    Image(systemName: badge)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(Graphite.shellSecondaryText)
                        .accessibilityHidden(true)
                }
            }
            if !subtitle.isEmpty {
                ViewThatFits(in: .horizontal) {
                    subtitleText(subtitle).fixedSize()
                    if let shortSubtitle { subtitleText(shortSubtitle).fixedSize() }
                    subtitleText(shortSubtitle ?? subtitle)
                }
            }
        }
        .lineLimit(1)
        .multilineTextAlignment(.center)
        .contentShape(Rectangle())
        .gesture(WindowDragGesture())
        .help(detail ?? subtitle)
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits(.isHeader)
        .accessibilityLabel(title)
        .accessibilityValue(detail ?? subtitle)
    }

    private func subtitleText(_ text: String) -> some View {
        RollingText(text: text)
            .font(Graphite.Typeface.caption.monospacedDigit())
            .foregroundStyle(Graphite.shellSecondaryText)
            .truncationMode(.tail)
    }
}

struct OverlayTag: View {
    let text: String
    var symbol: String?

    var body: some View {
        HStack(spacing: 6) {
            if let symbol {
                Image(systemName: symbol).font(.system(size: 10, weight: .medium)).accessibilityHidden(true)
            }
            Text(verbatim: text)
        }
        .font(Graphite.Typeface.small)
        .foregroundStyle(Graphite.text)
        .lineLimit(1)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .graphiteFloating(cornerRadius: 7)
    }
}

struct DockDivider: View {
    var height: CGFloat = 30

    var body: some View {
        Graphite.hairline.frame(width: 1, height: height).accessibilityHidden(true)
    }
}

struct SectionDivider: View {
    var body: some View {
        Graphite.hairline.frame(height: 1).frame(maxWidth: .infinity).accessibilityHidden(true)
    }
}

/// A form's row: its name in a column the rows share, and its control across the rest.
struct ControlRow<Control: View>: View {
    let title: String
    var labelWidth = Graphite.Metric.controlLabel
    @ViewBuilder let control: Control

    var body: some View {
        HStack(spacing: 0) {
            Text(title)
                .font(Graphite.Typeface.label)
                .foregroundStyle(Graphite.text)
                .frame(width: labelWidth, alignment: .leading)
                .accessibilityHidden(true)
            control
                .frame(maxWidth: .infinity)
        }
        .frame(minHeight: Graphite.Metric.controlHeight)
    }
}

/// Why something could not be done, said where it was asked for.
struct FailureLine: View {
    let text: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: "exclamationmark.triangle").font(.system(size: 11)).accessibilityHidden(true)
            Text(verbatim: text).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
        }
        .font(Graphite.Typeface.small)
        .foregroundStyle(Graphite.text)
        .accessibilityElement(children: .combine)
    }
}

extension View {
    /// The ground of a dialog in a sheet of its own, in the app's light or dark.
    func dialogSheet() -> some View {
        foregroundStyle(Graphite.text)
            .padding(24)
            .background(Graphite.workspace)
            .preferredColorScheme(Graphite.isDark ? .dark : .light)
            .focusEffectDisabled()
    }
}

/// As tall as its content, up to the room there is, where it scrolls. The content is made once. `ViewThatFits` makes a copy to
/// measure and a copy to scroll, and native fields and pickers in both could keep an opening card in its first layout for good.
struct FittingScrollView<Content: View>: View {
    /// How far the view runs past its content on each side, to put the scroller at the edge of a card.
    var outset: CGFloat = 0
    @ViewBuilder let content: Content

    var body: some View {
        ContentHeight {
            ScrollView { content.padding(.horizontal, outset) }
                .scrollBounceBehavior(.basedOnSize)
        }
        .padding(.horizontal, -outset)
    }

    private struct ContentHeight: Layout {
        func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
            guard let scroll = subviews.first else { return .zero }
            let content = scroll.sizeThatFits(ProposedViewSize(width: proposal.width, height: nil))
            return CGSize(width: content.width, height: min(content.height, proposal.height ?? .infinity))
        }

        func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
            subviews.first?.place(at: bounds.origin, proposal: ProposedViewSize(bounds.size))
        }
    }
}

struct SliderField<ValueFace: View, Track: View>: View {
    let valueWidth: CGFloat
    @ViewBuilder let value: ValueFace
    @ViewBuilder let slider: Track
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Graphite.Metric.controlRadius, style: .continuous)
        let border = contrast == .increased ? Graphite.strongBorder : Graphite.border
        HStack(spacing: 0) {
            value.frame(width: valueWidth)
            border.frame(width: 1).accessibilityHidden(true)
            slider.padding(.horizontal, 10)
        }
        .frame(height: Graphite.Metric.controlHeight)
        .background(shape.fill(Graphite.ink(0.05)))
        .overlay { shape.strokeBorder(border, lineWidth: 1) }
    }
}

struct PageHeading: View {
    let title: String
    let subtitle: String

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(verbatim: title)
                .font(Graphite.Typeface.pageTitle)
                .foregroundStyle(Graphite.text)
                .accessibilityAddTraits(.isHeader)
            Text(verbatim: subtitle)
                .font(Graphite.Typeface.body.monospacedDigit())
                .foregroundStyle(Graphite.secondaryText)
        }
    }
}

struct PageSectionHeading: View {
    let title: String
    var detail: String?
    var reset: InspectorReset?

    var body: some View {
        HStack(spacing: Graphite.Metric.m) {
            Text(verbatim: title.uppercased())
                .font(Graphite.Typeface.pageSection)
                .tracking(1.4)
                .foregroundStyle(Graphite.tertiaryText)
                .accessibilityAddTraits(.isHeader)
            if let detail {
                Text(verbatim: detail)
                    .font(Graphite.Typeface.caption)
                    .foregroundStyle(Graphite.tertiaryText)
            }
            SectionDivider()
            if let reset, reset.isEnabled {
                Button(action: reset.action) {
                    Text("Reset")
                        .font(Graphite.Typeface.caption)
                        .padding(.horizontal, 5)
                        .frame(height: 18)
                        .contentShape(Rectangle())
                }
                .buttonStyle(InspectorQuietStyle())
                .accessibilityLabel(reset.title)
                .help(reset.help)
            }
        }
    }
}

struct Pill: View {
    static let fillInk = 0.10

    let text: String

    var body: some View {
        Text(verbatim: text.uppercased())
            .font(Graphite.Typeface.pill)
            .tracking(0.5)
            .foregroundStyle(Graphite.text)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Graphite.ink(Self.fillInk), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
            .accessibilityHidden(true)
    }
}

struct StatusLabel: View {
    let symbol: String
    let text: String
    var isBusy = false
    var emphasis = false
    var isCompact = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: isCompact ? 4 : 8) {
            ZStack {
                if isBusy {
                    ProgressView().controlSize(isCompact ? .mini : .small)
                        .transition(.asymmetric(insertion: .opacity, removal: .identity))
                } else {
                    Image(systemName: symbol)
                        .font(.system(size: isCompact ? 11 : 15, weight: isCompact ? .regular : .light))
                        .contentTransition(.symbolEffect(.replace))
                        .transition(AsymmetricTransition(insertion: .symbolEffect(.drawOn), removal: .identity))
                }
            }
            .accessibilityHidden(true)
            RollingText(text: text)
                .lineLimit(1)
        }
        .font(emphasis ? Graphite.Typeface.sectionTitle : isCompact ? Graphite.Typeface.caption : Graphite.Typeface.label)
        .foregroundStyle(emphasis ? Graphite.text : Graphite.secondaryText)
        .animation(reduceMotion ? nil : Graphite.Motion.panel, value: isBusy)
        .animation(reduceMotion ? nil : Graphite.Motion.panel, value: symbol)
        .accessibilityElement(children: .combine)
    }
}

struct MenuFace: View {
    let text: String
    var minWidth: CGFloat?
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.isOnGlass) private var isOnGlass
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.hoverGlide) private var hoverGlide
    @State private var isHovered = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Graphite.Metric.controlRadius, style: .continuous)
        let lifts = isHovered && hoverGlide == nil
        HStack(spacing: 8) {
            Text(verbatim: text)
                .font(Graphite.Typeface.label)
                .lineLimit(1)
                .contentTransition(.opacity)
            Spacer(minLength: 0)
            Image(systemName: "chevron.down")
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(Graphite.secondaryText)
                .accessibilityHidden(true)
        }
        .foregroundStyle(Graphite.text)
        .padding(.horizontal, 12)
        .frame(minWidth: minWidth, minHeight: Graphite.Metric.controlHeight)
        .background {
            shape.fill(Graphite.ink(isOnGlass ? (lifts ? 0.09 : 0.05) : (lifts ? 0.04 : 0)))
        }
        .overlay {
            if isOnGlass || contrast == .increased {
                shape.strokeBorder(contrast == .increased ? Graphite.strongBorder : Graphite.border, lineWidth: 1)
            }
        }
        .glassEffect(isOnGlass ? .identity : Graphite.controlGlass(isEnabled: isEnabled), in: shape)
        .contentShape(shape)
        .opacity(isEnabled ? 1 : 0.42)
        .onHover { isHovered = $0 }
        .joinsHoverGlide(radius: Graphite.Metric.controlRadius, isJoined: isOnGlass)
        .animation(reduceMotion ? nil : Graphite.Motion.quick, value: isHovered)
        .animation(reduceMotion ? nil : Graphite.Motion.quick, value: text)
        .fixedSize(horizontal: minWidth == nil, vertical: true)
    }
}

extension View {
    func graphiteMenu() -> some View {
        menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .fixedSize()
    }
}

struct CloseButton: View {
    /// From the cross to the edge of its button, which shows only under the pointer. At the end of a row the button runs this
    /// far past it, so that the cross ends where the row does.
    static let overhang: CGFloat = 11.5

    var help = "Close"
    var bordered = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "xmark")
                .font(.system(size: 14, weight: .light))
                .frame(width: 18, height: 18)
        }
        .buttonStyle(.graphite(bordered ? .icon : .quiet, size: .small))
        .help(help)
        .accessibilityLabel(help)
    }
}

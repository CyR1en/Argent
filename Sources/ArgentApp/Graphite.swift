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
    static var dockAccent: Color {
        isDark ? Color(red: 0.95, green: 0.82, blue: 0.61) : Color(red: 0.44, green: 0.30, blue: 0.10)
    }

    static var segmentThumb: Color { colors.segmentThumb }

    static var primaryTop: Color { colors.primaryTop }
    static var primaryBottom: Color { colors.primaryBottom }
    static var onPrimary: Color { colors.onPrimary }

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

        static let railWidth: CGFloat = 60
        static let railCapsuleWidth: CGFloat = 46
        static let railCapsulePadding: CGFloat = 4
        static let railSlot: CGFloat = 38
        static let railBackPod: CGFloat = 40
        static let railUtilityPod: CGFloat = 36
        static let railItem: CGFloat = 40
        static let railItemRadius: CGFloat = 10
        static let railIcon: CGFloat = 17

        static let workspaceInset: CGFloat = 6
        static let workspaceRadius: CGFloat = 16
        static let edge: CGFloat = 18

        static let actionHeight: CGFloat = 32
        static let actionRadius: CGFloat = 8
        static let controlHeight: CGFloat = 28
        static let controlRadius: CGFloat = 7
        static let segmentRadius: CGFloat = 6
        static let focusRing: CGFloat = 2

        static let dockHeight: CGFloat = 54
        static let dockRadius: CGFloat = 13
        static let dockInset: CGFloat = 12
        static let dockTop: CGFloat = dockHeight + dockInset
        static let dockBand: CGFloat = dockTop + 10
        static let panelRadius: CGFloat = 16

        static let inspectorPanelWidth: CGFloat = 280
        static let inspectorGutter: CGFloat = 12
        static let inspectorWidth: CGFloat = inspectorPanelWidth + 2 * inspectorGutter
        static let inspectorPadding: CGFloat = 20
        static let adjustPanelWidth: CGFloat = 320
        static let adjustSpine: CGFloat = 44
        static let adjustInspectorWidth: CGFloat = adjustPanelWidth + 2 * inspectorGutter
        static let adjustPadding: CGFloat = 16
        static let adjustColumn: CGFloat = adjustPanelWidth - adjustSpine - 2 * adjustPadding
        static let adjustFoot: CGFloat = 56

        static let thumbnailRadius: CGFloat = 4
        static let selectionWidth: CGFloat = 2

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
        static let grab = spring(0.25, 0.64)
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
            .pressSpring(pressed)
            .joinsHoverGlide(radius: radius, isPressed: pressed, isJoined: glides)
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
        case .quiet: 0.14
        }
    }

    private var showsBorder: Bool {
        switch style.kind {
        case .primary: contrast == .increased
        case .secondary, .icon: isOnGlass || contrast == .increased
        case .quiet: (isHovered && !glides) || style.isOn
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
    func graphiteFloating(cornerRadius: CGFloat = Graphite.Metric.dockRadius, besideWorkspace: Bool = false) -> some View {
        modifier(FloatingSurface(cornerRadius: cornerRadius, isCard: false,
                                 sparedLeadingGap: besideWorkspace ? Graphite.Metric.inspectorGutter : nil))
    }

    func graphiteCard(cornerRadius: CGFloat = Graphite.Metric.panelRadius) -> some View {
        modifier(FloatingSurface(cornerRadius: cornerRadius, isCard: true))
    }
}

struct FloatingSurface: ViewModifier {
    let cornerRadius: CGFloat
    let isCard: Bool
    var sparedLeadingGap: CGFloat?
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    static func tintOpacity(isCard: Bool, isDark: Bool) -> Double {
        isCard ? (isDark ? 0.60 : 0.66) : (isDark ? 0.85 : 0.80)
    }

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        let tintOpacity = Self.tintOpacity(isCard: isCard, isDark: Graphite.isDark)
        content
            .environment(\.isOnGlass, true)
            .background {
                if reduceTransparency {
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
                                fill: Graphite.floatingOpaque, cutoutInterior: !reduceTransparency,
                                sparedLeadingGap: sparedLeadingGap)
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

private let segmentedTrackSpace = "segmentedTrack"

struct GraphiteSegmented<Value: Hashable>: View {
    struct Segment {
        var value: Value
        var title: String
        var accessibilityLabel: String?
        var help: String?
        var isEnabled = true
        var badge: String?
        var symbol: String?
        var showsTitleWithSymbol = false
    }

    @Binding var selection: Value
    let segments: [Segment]
    var size: GraphiteButtonStyle.Size = .small
    var fillsWidth = false
    var scrubs = false
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.isOnGlass) private var isOnGlass
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var frames: [Int: CGRect] = [:]
    @State private var isHeld = false
    @State private var scrubbed: Int?

    var body: some View {
        let track = RoundedRectangle(cornerRadius: Graphite.Metric.segmentRadius + 2, style: .continuous)
        let selected = segments.firstIndex { $0.value == selection }
        let thumbed = scrubbed ?? selected
        HStack(spacing: 2) {
            ForEach(Array(segments.enumerated()), id: \.offset) { index, segment in
                SegmentButton(title: segment.title, badge: segment.badge, symbol: segment.symbol, showsTitleWithSymbol: segment.showsTitleWithSymbol, isSelected: index == thumbed, drawsThumb: frames[index] == nil,
                              height: height, fillsWidth: fillsWidth) { choose(segment) }
                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(segmentedTrackSpace)) } action: { frames[index] = $0 }
                    .disabled(!segment.isEnabled)
                    .help(segment.help ?? "")
                    .accessibilityLabel(segment.accessibilityLabel ?? segment.title)
                    .accessibilityAddTraits(index == selected ? .isSelected : [])
            }
        }
        .padding(2)
        .background(alignment: .topLeading) {
            if let thumbed, let frame = frames[thumbed] {
                thumb(on: thumbed, at: frame)
                    .opacity(isEnabled ? 1 : 0.42)
            }
        }
        .background(track.fill(Graphite.ink(isOnGlass ? 0.05 : 0)))
        .overlay {
            if isOnGlass || contrast == .increased {
                track.strokeBorder(contrast == .increased ? Graphite.strongBorder : Graphite.border, lineWidth: 1)
            }
        }
        .glassEffect(isOnGlass ? .identity : .regular, in: track)
        .simultaneousGesture(hold, isEnabled: isEnabled)
        .coordinateSpace(.named(segmentedTrackSpace))
        .accessibilityElement(children: .contain)
    }

    private func thumb(on index: Int, at frame: CGRect) -> some View {
        let lifted = isHeld && !reduceMotion
        return Drop(id: index, span: Span(start: frame.minX, end: frame.maxX)) { span in
            RoundedRectangle(cornerRadius: Graphite.Metric.segmentRadius, style: .continuous)
                .fill(Graphite.segmentThumb)
                .overlay {
                    RoundedRectangle(cornerRadius: Graphite.Metric.segmentRadius, style: .continuous)
                        .fill(Graphite.ink(lifted ? 0.07 : 0))
                }
                .shadow(color: Color.black.opacity(0.22), radius: lifted ? 5 : 1.5, y: lifted ? 2 : 0.5)
                .frame(width: max(0, span.length), height: frame.height)
                .scaleEffect(x: lifted ? 1.04 : 1, y: (1 - 0.22 * span.stretch(from: frame.width)) * (lifted ? 1.1 : 1))
                .animation(reduceMotion ? nil : (lifted ? Graphite.Motion.grab : Graphite.Motion.release), value: lifted)
                .offset(x: span.start, y: frame.minY)
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private var hold: some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .named(segmentedTrackSpace))
            .onChanged { value in
                if !isHeld { isHeld = true }
                guard scrubs, let index = segment(at: value.location.x), segments[index].isEnabled else { return }
                if scrubbed != index { scrubbed = index }
            }
            .onEnded { _ in
                isHeld = false
                guard let index = scrubbed else { return }
                scrubbed = nil
                if segments.indices.contains(index) { choose(segments[index]) }
            }
    }

    private func segment(at x: CGFloat) -> Int? {
        let placed = segments.indices.compactMap { index in frames[index].map { (index, $0) } }
        if let within = placed.first(where: { x >= $0.1.minX - 1 && x <= $0.1.maxX + 1 }) { return within.0 }
        guard let first = placed.min(by: { $0.1.minX < $1.1.minX }), let last = placed.max(by: { $0.1.maxX < $1.1.maxX }) else { return nil }
        return x < first.1.minX ? first.0 : x > last.1.maxX ? last.0 : nil
    }

    private func choose(_ segment: Segment) {
        guard segment.value != selection else { return }
        if reduceMotion {
            selection = segment.value
        } else {
            withAnimation(Graphite.Motion.quick) { selection = segment.value }
        }
    }

    private var height: CGFloat {
        switch size {
        case .small: 24
        case .regular: 28
        case .large: 34
        }
    }
}

private struct SegmentButton: View {
    let title: String
    let badge: String?
    let symbol: String?
    let showsTitleWithSymbol: Bool
    let isSelected: Bool
    let drawsThumb: Bool
    let height: CGFloat
    let fillsWidth: Bool
    let action: () -> Void
    @State private var isHovered = false
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Graphite.Metric.segmentRadius, style: .continuous)
        Button(action: action) {
            HStack(spacing: 5) {
                if let symbol {
                    Image(systemName: symbol)
                        .font(.system(size: 14, weight: .medium))
                        .frame(width: 16)
                }
                if symbol == nil || showsTitleWithSymbol {
                    Text(verbatim: title)
                        .font(height > 30 ? Graphite.Typeface.body : Graphite.Typeface.label)
                        .monospacedDigit()
                        .lineLimit(1)
                        .contentTransition(.numericText())
                }
                if let badge {
                    Text(verbatim: badge)
                        .font(Graphite.Typeface.caption.monospacedDigit())
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Capsule().fill(Graphite.ink(0.08)))
                        .accessibilityHidden(true)
                }
            }
                .foregroundStyle(isSelected ? Graphite.text : isHovered ? Graphite.text : Graphite.secondaryText)
                .padding(.horizontal, symbol != nil ? 7 : (fillsWidth ? 8 : 14))
                .frame(maxWidth: fillsWidth ? .infinity : nil, minHeight: height)
                .background {
                    if isSelected, drawsThumb {
                        shape.fill(Graphite.segmentThumb)
                            .shadow(color: Color.black.opacity(0.22), radius: 1.5, y: 0.5)
                    } else {
                        shape.fill(Graphite.hoverFill).opacity(isHovered && !isSelected ? 1 : 0)
                    }
                }
                .contentShape(shape)
        }
        .buttonStyle(.plain)
        .opacity(isEnabled ? 1 : 0.42)
        .onHover { isHovered = $0 }
        .animation(reduceMotion ? nil : Graphite.Motion.quick, value: isHovered)
        .animation(reduceMotion ? nil : Graphite.Motion.quick, value: isSelected)
        .animation(reduceMotion ? nil : Graphite.Motion.quick, value: title)
    }
}

struct CloseButton: View {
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

import QuartzCore
import SwiftUI

/// The rail column's coordinate space, in which every item reports its frame for the floating hover pill.
private let appRailSpace = "appRail"
/// The navigation capsule's own coordinate space, so the inner gliding lens moves rigidly with the capsule.
private let railCapsuleSpace = "railCapsule"

/// The side rail: vertically centred on the workspace in the leading chrome column, structured as pure navigation
/// in macOS Liquid Glass without dividers:
///
/// 1. **Contextual Back pod** (`chevron.left`): a circular Liquid Glass button that detaches smoothly above the
///    capsule only while a single frame is open in the active roll (persisting even while Adjust is open), returning
///    to the contact sheet.
/// 2. **Primary Navigation capsule** (`Rolls`, `Roll`, `Develop`): a sculpted vertical Liquid Glass pill holding
///    Argent's three mutually-exclusive rooms in workflow order, with one luminous inner lens gliding between them
///    (`Drop`). On launch with no roll open, it compactly holds only `Rolls` and blooms open once a roll opens.
/// 3. **Quiet Settings utility** (`gearshape`): detached below the capsule as a bare chrome glyph at rest that
///    crystallizes into circular Liquid Glass on hover or when Settings is active.
///
/// Names are hidden by default and appear on hover in a compact single-line Liquid Glass pill beside the hovered
/// button, expanding a second line only when live background work or attention status is active. Empty space in
/// the column moves the window, as a title bar does.
struct AppRail: View {
    @Environment(RollModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    @Namespace private var glassNamespace

    /// Frames of every rail control in `appRailSpace`, for positioning the floating hover pill.
    @State private var railFrames: [RailPlace: CGRect] = [:]
    /// Frames of the room slots inside `railCapsuleSpace`, for the gliding inner lens.
    @State private var capsuleFrames: [RailPlace: CGRect] = [:]
    /// The item currently held down by the pointer.
    @State private var pressed: RailPlace?
    /// Hover pill tracking: `shownTip` lingers at its last button while fading out, and `shouldGlideTip`
    /// glides vertically only when moving directly between rail buttons (never swooping in from zero on first hover).
    @State private var hovered: RailPlace?
    @State private var shownTip: RailPlace?
    @State private var shouldGlideTip = false
    @State private var hoverLeftAt: CFTimeInterval = 0

    private static let tipLinger: CFTimeInterval = 0.18

    var body: some View {
        let page = model.workspacePage
        let hasRoll = model.roll != nil
        let here = RailPlace.page(page, isFrameOpen: model.isFrameOpen)
        let showsBackPod = RailPlace.showsBackPod(page: page, isFrameOpen: model.isFrameOpen, hasRoll: hasRoll)
        let isRailDisabled = model.onboarding.isPresented || model.activeStockBuilder != nil
        let isRollRoomDisabled = !hasRoll || page == .importReview

        GlassEffectContainer(spacing: 14) {
            VStack(spacing: 0) {
                if showsBackPod {
                    RailBackPod(
                        isDisabled: isRailDisabled,
                        onHover: { setHovered(.back, isOver: $0) },
                        action: { model.closeFrame() }
                    )
                    .reportRailFrame(.back, in: appRailSpace) { railFrames[.back] = $0 }
                    .glassEffectID("back", in: glassNamespace)
                    .glassEffectTransition(.materialize)
                    .padding(.bottom, 10)
                    .transition(reduceMotion ? .opacity : .scale(scale: 0.72).combined(with: .opacity).combined(with: .offset(y: 12)))
                    .onDisappear { clearHoverIfMatching(.back) }
                }

                roomsCapsule(page: page, here: here, hasRoll: hasRoll, isRollRoomDisabled: isRollRoomDisabled)
                    .glassEffectID("rooms", in: glassNamespace)

                RailSettingsPod(
                    isSelected: here == .settings,
                    progress: page == .settings ? nil : model.modelPacksFraction,
                    wantsAttention: page != .settings && model.modelPacksWantAttention,
                    onHover: { setHovered(.settings, isOver: $0) },
                    action: { model.toggleSettingsPage() }
                )
                .reportRailFrame(.settings, in: appRailSpace) { railFrames[.settings] = $0 }
                .glassEffectID("settings", in: glassNamespace)
                .glassEffectTransition(.materialize)
                .padding(.top, 12)
            }
            .animation(reduceMotion ? nil : Graphite.Motion.surface, value: hasRoll)
            .animation(reduceMotion ? nil : Graphite.Motion.swell, value: showsBackPod)
            .animation(reduceMotion ? nil : Graphite.Motion.quick, value: here)
        }
        .disabled(isRailDisabled)
        .onChange(of: isRailDisabled) { _, disabled in
            if disabled { hovered = nil }
        }
        .frame(width: Graphite.Metric.railWidth)
        // Centred on the workspace, which stops the bottom inset short of the window's edge.
        .frame(maxHeight: .infinity)
        .padding(.bottom, Graphite.Metric.workspaceInset)
        .background {
            // Empty chrome in the column moves the window; the rail's buttons take clicks first.
            Color.clear
                .contentShape(Rectangle())
                .gesture(WindowDragGesture())
        }
        .coordinateSpace(.named(appRailSpace))
        .overlay(alignment: .topLeading) {
            hoverPillOverlay(isRailDisabled: isRailDisabled, showsBackPod: showsBackPod, hasRoll: hasRoll)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Navigation")
    }

    // MARK: - Primary Navigation Capsule

    private func roomsCapsule(page: WorkspacePage, here: RailPlace, hasRoll: Bool, isRollRoomDisabled: Bool) -> some View {
        let rooms = RailPlace.visibleRooms(hasRoll: hasRoll)
        let roomTransition: AnyTransition = reduceMotion ? .opacity : .scale(scale: 0.72).combined(with: .opacity)
        return VStack(spacing: 2) {
            ForEach(rooms, id: \.self) { place in
                roomItem(place, page: page, here: here, isRollRoomDisabled: isRollRoomDisabled)
                    .transition(roomTransition)
            }
        }
        .padding(Graphite.Metric.railCapsulePadding)
        .frame(width: Graphite.Metric.railCapsuleWidth)
        .background(alignment: .topLeading) {
            if here.isRoom, let frame = capsuleFrames[here] {
                capsuleLens(on: here, at: frame)
                    .transition(reduceMotion ? .opacity : .scale(scale: 0.78).combined(with: .opacity))
            }
        }
        .hoverGlide(axis: .vertical, ink: 0.08, depth: 0.9)
        .coordinateSpace(.named(railCapsuleSpace))
        .environment(\.isOnGlass, true)
        .background {
            if reduceTransparency {
                Capsule().fill(Graphite.floatingOpaque)
            }
        }
        .overlay {
            if contrast == .increased {
                Capsule()
                    .strokeBorder(Graphite.strongBorder, lineWidth: 1)
                    .allowsHitTesting(false)
            }
        }
        .glassEffect(.regular, in: Capsule())
    }

    @ViewBuilder
    private func roomItem(_ place: RailPlace, page: WorkspacePage, here: RailPlace, isRollRoomDisabled: Bool) -> some View {
        switch place {
        case .rolls:
            RailRoomButton(
                title: "Rolls",
                hint: "Library of every roll Argent keeps, and Import roll",
                symbol: "film.stack",
                isSelected: here == .rolls,
                progress: page == .rolls ? nil : model.importFraction,
                wantsAttention: false,
                onHover: { setHovered(.rolls, isOver: $0) },
                pressed: { setPressed(.rolls, isDown: $0) },
                action: { model.showWorkspacePage(.rolls) }
            )
            .reportRailFrame(.rolls, in: railCapsuleSpace) { capsuleFrames[.rolls] = $0 }
            .reportRailFrame(.rolls, in: appRailSpace) { railFrames[.rolls] = $0 }
        case .roll:
            RailRoomButton(
                title: "Roll",
                hint: model.isFrameOpen ? "Return to the contact sheet" : "The active roll",
                symbol: "square.grid.2x2",
                isSelected: here == .roll,
                progress: nil,
                wantsAttention: false,
                onHover: { setHovered(.roll, isOver: $0) },
                pressed: { setPressed(.roll, isDown: $0) },
                action: { model.selectRailRoll() }
            )
            .disabled(isRollRoomDisabled)
            .reportRailFrame(.roll, in: railCapsuleSpace) { capsuleFrames[.roll] = $0 }
            .reportRailFrame(.roll, in: appRailSpace) { railFrames[.roll] = $0 }
            .onDisappear { clearHoverIfMatching(.roll) }
        case .develop:
            RailRoomButton(
                title: "Develop",
                hint: "Develop and export frames from this roll",
                symbol: "square.and.arrow.up",
                isSelected: here == .develop,
                progress: page == .develop ? nil : model.developFraction,
                wantsAttention: page != .develop && model.developWantsAttention,
                onHover: { setHovered(.develop, isOver: $0) },
                pressed: { setPressed(.develop, isDown: $0) },
                action: { model.showDevelopPage() }
            )
            .disabled(isRollRoomDisabled)
            .reportRailFrame(.develop, in: railCapsuleSpace) { capsuleFrames[.develop] = $0 }
            .reportRailFrame(.develop, in: appRailSpace) { railFrames[.develop] = $0 }
            .onDisappear { clearHoverIfMatching(.develop) }
        case .back, .settings:
            EmptyView()
        }
    }

    /// The luminous inner lens gliding between rooms inside the Liquid Glass capsule.
    private func capsuleLens(on place: RailPlace, at frame: CGRect) -> some View {
        let isPressed = pressed == place && !reduceMotion
        return Drop(id: place, span: Span(start: frame.minY, end: frame.maxY)) { span in
            RailCapsuleLens()
                .frame(width: frame.width * (1 - 0.14 * span.stretch(from: frame.height)), height: max(0, span.length))
                .scaleEffect(isPressed ? 0.9 : 1)
                .animation(reduceMotion ? nil : (isPressed ? Graphite.Motion.press : Graphite.Motion.release), value: isPressed)
                .frame(width: frame.width)
                .offset(x: frame.minX, y: span.start)
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    // MARK: - Hover Pill Overlay

    @ViewBuilder
    private func hoverPillOverlay(isRailDisabled: Bool, showsBackPod: Bool, hasRoll: Bool) -> some View {
        if let place = shownTip, let frame = railFrames[place] {
            let canShow = !isRailDisabled && (place != .back || showsBackPod) && (hasRoll || place == .rolls || place == .settings)
            let isVisible = hovered != nil && canShow
            let content = RailTooltip.content(for: place, model: model)
            Color.clear
                .frame(width: 0, height: 0)
                .overlay(alignment: .leading) {
                    RailHoverPill(content: content)
                        .fixedSize()
                        .opacity(isVisible ? 1 : 0)
                        .scaleEffect(isVisible || reduceMotion ? 1 : 0.92, anchor: .leading)
                        .offset(x: isVisible || reduceMotion ? 0 : -4)
                        .animation(reduceMotion ? nil : (isVisible ? Graphite.Motion.arrive : Graphite.Motion.quick), value: isVisible)
                }
                .offset(x: Graphite.Metric.railWidth + 2, y: frame.midY)
                .animation(shouldGlideTip && !reduceMotion ? Graphite.Motion.glide : nil, value: frame.midY)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }

    private func setHovered(_ place: RailPlace, isOver: Bool) {
        if isOver {
            let recentlyShown = hovered != nil || (shownTip != nil && CACurrentMediaTime() - hoverLeftAt < Self.tipLinger)
            shouldGlideTip = recentlyShown && shownTip != place
            hovered = place
            shownTip = place
        } else if hovered == place {
            hovered = nil
            hoverLeftAt = CACurrentMediaTime()
        }
    }

    private func clearHoverIfMatching(_ place: RailPlace) {
        if hovered == place {
            hovered = nil
            hoverLeftAt = 0
        }
        if shownTip == place {
            shownTip = nil
        }
    }

    private func setPressed(_ place: RailPlace, isDown: Bool) {
        if isDown {
            pressed = place
            if hovered == place { hovered = nil }
        } else if pressed == place {
            pressed = nil
        }
    }
}

// MARK: - Navigation Model & Tooltip Content

/// The rail's navigation elements: three mutually-exclusive rooms in the primary glass capsule
/// (`rolls`, `roll`, `develop`), the contextual back pod (`back`) when viewing a single frame, and
/// the quiet detached utility (`settings`).
enum RailPlace: Hashable, Sendable {
    case back, rolls, roll, develop, settings

    /// Whether this item sits inside the primary navigation capsule and carries its gliding lens.
    var isRoom: Bool {
        switch self {
        case .rolls, .roll, .develop: true
        case .back, .settings: false
        }
    }

    /// The rooms shown inside the primary navigation capsule. On launch with no roll open, only `rolls`
    /// is shown; once a roll opens, the capsule blooms to hold `rolls`, `roll` and `develop`.
    static func visibleRooms(hasRoll: Bool) -> [RailPlace] {
        hasRoll ? [.rolls, .roll, .develop] : [.rolls]
    }

    /// Whether the detached circular Back pod shows above the navigation capsule.
    static func showsBackPod(page: WorkspacePage, isFrameOpen: Bool, hasRoll: Bool) -> Bool {
        hasRoll && page == .roll && isFrameOpen
    }

    /// The place that says where the workspace is. A frame opened from the sheet stays inside `roll`.
    static func page(_ page: WorkspacePage, isFrameOpen: Bool = false) -> RailPlace {
        switch page {
        case .rolls, .importReview: .rolls
        case .roll: .roll
        case .develop: .develop
        case .settings: .settings
        }
    }
}

/// What the single-line Liquid Glass hover pill shows beside a rail button: title, optional shortcut,
/// and a second status line only when live background work or attention is active.
struct RailTooltip: Equatable, Sendable {
    let title: String
    let shortcut: String?
    let status: String?

    @MainActor
    static func content(for place: RailPlace, model: RollModel) -> RailTooltip {
        let page = model.workspacePage
        switch place {
        case .back:
            return RailTooltip(title: "Contact Sheet", shortcut: "⌘↑", status: nil)
        case .rolls:
            let status: String? = if page != .rolls, case .copying(_, _, let done, let total) = model.importSession, total > 0 {
                "Copying \(done) of \(total)"
            } else {
                nil
            }
            return RailTooltip(title: "Rolls", shortcut: nil, status: status)
        case .roll:
            return RailTooltip(title: "Roll", shortcut: nil, status: nil)
        case .develop:
            return RailTooltip(title: "Develop", shortcut: "⌘D", status: developStatus(model, page: page))
        case .settings:
            return RailTooltip(title: "Settings", shortcut: "⌘,", status: settingsStatus(model, page: page))
        }
    }

    @MainActor
    private static func developStatus(_ model: RollModel, page: WorkspacePage) -> String? {
        guard page != .develop else { return nil }
        if case .developing(let progress) = model.developPhase {
            return "Developing \(progress.processed) of \(progress.total)"
        }
        guard model.developWantsAttention else { return nil }
        guard let report = model.lastDevelop else { return "Needs attention" }
        if report.wasStopped && !report.failures.isEmpty {
            return "Stopped · \(report.stopped) left, \(report.failures.count) failed"
        }
        if report.wasStopped {
            return "Stopped · \(report.stopped) left"
        }
        if !report.failures.isEmpty {
            return "\(report.failures.count) \(report.failures.count == 1 ? "frame" : "frames") failed"
        }
        return "Needs attention"
    }

    @MainActor
    private static func settingsStatus(_ model: RollModel, page: WorkspacePage) -> String? {
        guard page != .settings else { return nil }
        if let fraction = model.modelPacksFraction {
            return "Downloading · \(Int((fraction * 100).rounded()))%"
        }
        if model.modelPacksWantAttention {
            return "Download failed"
        }
        return nil
    }
}

// MARK: - Visual Parts

/// The gliding inner lens inside the Liquid Glass capsule. Drawn plainly on the capsule's glass so
/// glass is never stacked on glass.
private struct RailCapsuleLens: View {
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        let isDark = Graphite.isDark
        let fill = LinearGradient(
            colors: isDark
                ? [Color.white.opacity(0.24), Color.white.opacity(0.11)]
                : [Color.white.opacity(0.96), Color.white.opacity(0.76)],
            startPoint: .top,
            endPoint: .bottom
        )
        Capsule()
            .fill(fill)
            .overlay {
                Capsule().strokeBorder(
                    contrast == .increased ? Graphite.strongBorder : Color.white.opacity(isDark ? 0.32 : 0.98),
                    lineWidth: contrast == .increased ? 1 : 0.5
                )
            }
            .shadow(color: Color.black.opacity(isDark ? 0.28 : 0.12), radius: 3, y: 1)
    }
}

/// One room button inside the primary navigation capsule (`Rolls`, `Roll`, `Develop`).
private struct RailRoomButton: View {
    let title: String
    let hint: String
    let symbol: String
    let isSelected: Bool
    var progress: Double?
    var wantsAttention = false
    let onHover: (Bool) -> Void
    let pressed: (Bool) -> Void
    let action: () -> Void
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            RailGlyph(
                symbol: symbol,
                size: Graphite.Metric.railSlot,
                iconSize: 16.5,
                isActive: isSelected || (isHovered && isEnabled),
                progress: progress,
                wantsAttention: wantsAttention
            )
            .contentShape(Circle())
        }
        .buttonStyle(RailCapsuleItemStyle(isJoined: !isSelected, pressed: pressed))
        .opacity(isEnabled ? 1 : 0.36)
        .onHover { over in
            isHovered = over
            onHover(over && isEnabled)
        }
        .animation(reduceMotion ? nil : Graphite.Motion.quick, value: isHovered)
        .animation(reduceMotion ? nil : Graphite.Motion.quick, value: isSelected)
        .animation(reduceMotion ? nil : Graphite.Motion.land, value: wantsAttention)
        .accessibilityLabel(title)
        .accessibilityHint(hint)
        .accessibilityValue(progress.map { "\(Int(($0 * 100).rounded())) percent" } ?? (wantsAttention ? "Needs attention" : ""))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

/// The contextual circular Liquid Glass Back pod detaching above the capsule when viewing a single frame.
private struct RailBackPod: View {
    let isDisabled: Bool
    let onHover: (Bool) -> Void
    let action: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var spot = PointerSpot()

    var body: some View {
        Button(action: action) {
            Image(systemName: "chevron.left")
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(Graphite.shellText)
                .offset(x: spot.isInside && !reduceMotion && !isDisabled ? -1.5 : 0)
                .frame(width: Graphite.Metric.railBackPod, height: Graphite.Metric.railBackPod)
                .contentShape(Circle())
        }
        .buttonStyle(RailCircularPodStyle(
            spot: spot,
            showsGlass: true,
            isActive: false,
            reduceTransparency: reduceTransparency,
            contrast: contrast,
            onPress: { if $0 { onHover(false) } }
        ))
        .onContinuousHover { phase in
            spot.follow(phase)
            switch phase {
            case .active: onHover(!isDisabled)
            case .ended: onHover(false)
            }
        }
        .animation(reduceMotion ? nil : Graphite.Motion.quick, value: spot.isInside)
        .accessibilityLabel("Back to Contact Sheet")
        .accessibilityHint("Close the open frame and return to the contact sheet")
    }
}

/// The quiet detached Settings utility pod below the capsule: bare chrome glyph at rest, crystallizing
/// into circular Liquid Glass on hover or while Settings is active.
private struct RailSettingsPod: View {
    let isSelected: Bool
    var progress: Double?
    var wantsAttention = false
    let onHover: (Bool) -> Void
    let action: () -> Void
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var spot = PointerSpot()

    var body: some View {
        let isHovered = spot.isInside && isEnabled
        Button(action: action) {
            RailGlyph(
                symbol: "gearshape",
                size: Graphite.Metric.railUtilityPod,
                iconSize: 16,
                isActive: isSelected || isHovered,
                progress: progress,
                wantsAttention: wantsAttention
            )
            .contentShape(Circle())
        }
        .buttonStyle(RailCircularPodStyle(
            spot: spot,
            showsGlass: isSelected || isHovered,
            isActive: isSelected,
            reduceTransparency: reduceTransparency,
            contrast: contrast,
            onPress: { if $0 { onHover(false) } }
        ))
        .opacity(isEnabled ? 1 : 0.36)
        .onContinuousHover { phase in
            spot.follow(phase)
            switch phase {
            case .active: onHover(isEnabled)
            case .ended: onHover(false)
            }
        }
        .animation(reduceMotion ? nil : Graphite.Motion.quick, value: isHovered)
        .animation(reduceMotion ? nil : Graphite.Motion.quick, value: isSelected)
        .animation(reduceMotion ? nil : Graphite.Motion.land, value: wantsAttention)
        .accessibilityLabel("Settings")
        .accessibilityHint("Appearance, mask models, develop memory and updates")
        .accessibilityValue(progress.map { "\(Int(($0 * 100).rounded())) percent" } ?? (wantsAttention ? "Needs attention" : ""))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

/// The icon, background progress ring, and attention dot shared by room buttons and Settings.
private struct RailGlyph: View {
    let symbol: String
    let size: CGFloat
    let iconSize: CGFloat
    let isActive: Bool
    var progress: Double?
    var wantsAttention = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: progress == nil ? iconSize : iconSize - 3.5, weight: .light))
            .foregroundStyle(isActive ? Graphite.shellText : Graphite.shellSecondaryText)
            .frame(width: size, height: size)
            .overlay {
                if let progress {
                    ZStack {
                        Circle().stroke(Graphite.ink(0.16), lineWidth: 1.5)
                        Circle().trim(from: 0, to: min(max(progress, 0), 1))
                            .stroke(Graphite.primaryTop, style: StrokeStyle(lineWidth: 1.5, lineCap: .round))
                            .rotationEffect(.degrees(-90))
                            .animation(reduceMotion ? nil : Motion.stateChange, value: progress)
                    }
                    .padding(4)
                    .allowsHitTesting(false)
                }
            }
            .overlay(alignment: .topTrailing) {
                if wantsAttention {
                    Circle()
                        .fill(Graphite.shellText)
                        .frame(width: 6.5, height: 6.5)
                        .overlay { Circle().stroke(lineWidth: 2).padding(-1).blendMode(.destinationOut) }
                        .padding(4.5)
                        .allowsHitTesting(false)
                        .transition(.lands)
                }
            }
            .compositingGroup()
    }
}

/// The compact floating Liquid Glass pill shown beside a hovered rail button.
private struct RailHoverPill: View {
    let content: RailTooltip
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 11, style: .continuous)
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 7) {
                Text(verbatim: content.title)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Graphite.text)
                if let shortcut = content.shortcut {
                    Text(verbatim: shortcut)
                        .font(.system(size: 10.5, weight: .regular))
                        .foregroundStyle(Graphite.secondaryText)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Graphite.ink(0.1), in: RoundedRectangle(cornerRadius: 4.5, style: .continuous))
                }
            }
            if let status = content.status {
                Text(verbatim: status)
                    .font(.system(size: 11, weight: .regular).monospacedDigit())
                    .foregroundStyle(Graphite.secondaryText)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, content.status == nil ? 6 : 7)
        .background {
            if reduceTransparency {
                shape.fill(Graphite.floatingOpaque)
            }
        }
        .overlay {
            if contrast == .increased {
                shape.strokeBorder(Graphite.strongBorder, lineWidth: 1)
            }
        }
        .glassEffect(reduceTransparency ? .identity : .regular, in: shape)
        .shadow(color: Color.black.opacity(Graphite.isDark ? 0.3 : 0.12), radius: 10, y: 4)
        .shadow(color: Color.black.opacity(Graphite.isDark ? 0.18 : 0.06), radius: 2, y: 1)
    }
}

// MARK: - Button Styles & Geometry Helper

private struct RailCapsuleItemStyle: ButtonStyle {
    let isJoined: Bool
    let pressed: (Bool) -> Void

    func makeBody(configuration: Configuration) -> some View {
        Pressable(configuration: configuration, style: self)
    }

    private struct Pressable: View {
        let configuration: ButtonStyle.Configuration
        let style: RailCapsuleItemStyle

        var body: some View {
            configuration.label
                .pressSpring(configuration.isPressed, depth: 0.88)
                .joinsHoverGlide(radius: Graphite.Metric.railSlot / 2, isPressed: configuration.isPressed, isJoined: style.isJoined)
                .onChange(of: configuration.isPressed) { _, isDown in style.pressed(isDown) }
        }
    }
}

private struct RailCircularPodStyle: ButtonStyle {
    let spot: PointerSpot
    let showsGlass: Bool
    let isActive: Bool
    let reduceTransparency: Bool
    let contrast: ColorSchemeContrast
    let onPress: (Bool) -> Void

    func makeBody(configuration: Configuration) -> some View {
        Pressable(configuration: configuration, style: self)
    }

    private struct Pressable: View {
        let configuration: ButtonStyle.Configuration
        let style: RailCircularPodStyle
        @Environment(\.isEnabled) private var isEnabled

        var body: some View {
            let pressed = configuration.isPressed
            configuration.label
                .background {
                    if style.showsGlass {
                        if style.reduceTransparency {
                            Circle().fill(Graphite.floatingOpaque)
                        }
                        if style.isActive {
                            Circle().fill(Color.white.opacity(Graphite.isDark ? 0.16 : 0.58))
                        }
                    }
                }
                .overlay {
                    if style.showsGlass && style.contrast == .increased {
                        Circle().strokeBorder(Graphite.strongBorder, lineWidth: 1)
                    }
                }
                .overlay {
                    if style.showsGlass {
                        PointerLight(spot: style.spot, shape: Circle(), isPressed: pressed, reach: 46, bloom: 30)
                    }
                }
                .glassEffect(style.showsGlass && !style.reduceTransparency ? Graphite.controlGlass(isEnabled: isEnabled) : .identity, in: Circle())
                .pressSpring(pressed, depth: 0.88)
                .onChange(of: pressed) { _, isDown in style.onPress(isDown) }
        }
    }
}

private extension View {
    func reportRailFrame(_ place: RailPlace, in space: String, _ update: @escaping (CGRect) -> Void) -> some View {
        onGeometryChange(for: CGRect.self) { $0.frame(in: .named(space)) } action: { update($0) }
    }
}

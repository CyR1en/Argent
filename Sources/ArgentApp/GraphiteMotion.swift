import AppKit
import SwiftUI

struct Animated<Content: View>: View, Animatable {
    var value: CGFloat
    @ViewBuilder let content: (CGFloat) -> Content

    nonisolated var animatableData: CGFloat {
        get { value }
        set { value = newValue }
    }

    var body: some View { content(value) }
}

@MainActor
final class ChangePace<Value: Equatable> {
    private var last: (value: Value, at: CFTimeInterval, isInRun: Bool)?
    private let now: () -> CFTimeInterval

    init(now: @escaping () -> CFTimeInterval = CACurrentMediaTime) {
        self.now = now
    }

    func isInRun(_ value: Value) -> Bool {
        if let last, last.value == value { return last.isInRun }
        let time = now()
        let isInRun = last.map { time - $0.at < Graphite.Motion.runGap } ?? false
        last = (value, time, isInRun)
        return isInRun
    }
}

struct Span: Equatable, Sendable {
    var start: CGFloat
    var end: CGFloat

    var length: CGFloat { end - start }
    var mid: CGFloat { (start + end) / 2 }

    func stretch(from rest: CGFloat) -> CGFloat {
        rest > 0 ? min(max((length - rest) / rest, 0), 1) : 0
    }
}

struct Drop<ID: Equatable, Content: View>: View {
    let id: ID
    let span: Span
    @ViewBuilder let content: (Span) -> Content
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var shown: Shown?

    private struct Shown: Equatable {
        var id: ID
        var span: Span
        var start: Animation?
        var end: Animation?
    }

    private struct Target: Equatable {
        var id: ID
        var span: Span
    }

    var body: some View {
        let now = shown.flatMap { $0.id != id || $0.span == span ? $0 : nil } ?? Shown(id: id, span: span)
        Animated(value: now.span.start) { start in
            Animated(value: now.span.end) { end in
                content(Span(start: start, end: end))
                    .transaction { $0.animation = nil }
            }
            .animation(now.end, value: now.span.end)
        }
        .animation(now.start, value: now.span.start)
        .onChange(of: Target(id: id, span: span), initial: true) { old, new in
            let moves = old.id != new.id && !reduceMotion
            let forward = new.span.mid >= old.span.mid
            shown = Shown(id: new.id, span: new.span,
                          start: moves ? (forward ? Graphite.Motion.trail : Graphite.Motion.lead) : nil,
                          end: moves ? (forward ? Graphite.Motion.lead : Graphite.Motion.trail) : nil)
        }
    }
}

extension View {
    func pressSpring(_ isPressed: Bool, depth: CGFloat = 0.95) -> some View {
        modifier(PressSpring(isPressed: isPressed, depth: depth))
    }
}

private struct PressSpring: ViewModifier {
    let isPressed: Bool
    let depth: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content
            .scaleEffect(isPressed && !reduceMotion ? depth : 1)
            .animation(reduceMotion ? nil : (isPressed ? Graphite.Motion.press : Graphite.Motion.release), value: isPressed)
    }
}

@MainActor @Observable
final class PointerSpot {
    var location = CGPoint.zero
    var isInside = false

    func follow(_ phase: HoverPhase) {
        switch phase {
        case .active(let point):
            location = point
            if !isInside { isInside = true }
        case .ended:
            isInside = false
        }
    }
}

struct PointerLight<S: InsettableShape>: View {
    let spot: PointerSpot
    let shape: S
    var isPressed = false
    var reach: CGFloat = 90
    var bloom: CGFloat = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        if !reduceMotion, contrast != .increased, isEnabled {
            GeometryReader { proxy in
                let size = proxy.size
                let center = UnitPoint(x: size.width > 0 ? spot.location.x / size.width : 0.5,
                                       y: size.height > 0 ? spot.location.y / size.height : 0.5)
                let light = Color.white
                ZStack {
                    if bloom > 0 {
                        shape.fill(RadialGradient(colors: [light.opacity(Graphite.isDark ? 0.22 : 0.5), light.opacity(0)],
                                                  center: center, startRadius: 0, endRadius: bloom))
                            .opacity(isPressed ? 1 : 0)
                            .animation(isPressed ? Graphite.Motion.ease(0.1) : Graphite.Motion.ease(0.55), value: isPressed)
                    }
                    shape.strokeBorder(RadialGradient(colors: [light.opacity(Graphite.isDark ? 0.7 : 0.95), light.opacity(0)],
                                                      center: center, startRadius: 0, endRadius: reach),
                                       lineWidth: 1)
                        .opacity(spot.isInside ? (isPressed ? 1 : 0.6) : 0)
                        .animation(spot.isInside ? Graphite.Motion.ease(0.2) : Graphite.Motion.ease(0.45), value: spot.isInside)
                }
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }
}

@MainActor @Observable
final class HoverGlide {
    struct Place: Equatable {
        var id: Int
        var frame: CGRect
        var radius: CGFloat
    }

    private(set) var place: Place?
    private(set) var isOver = false
    private(set) var isPressed = false
    private(set) var travel = 0
    @ObservationIgnored let space = "hoverGlide-\(UUID().uuidString)"
    @ObservationIgnored private var nextID = 0
    @ObservationIgnored private var leftAt: CFTimeInterval = 0
    static let linger: CFTimeInterval = 0.2

    func makeID() -> Int {
        nextID += 1
        return nextID
    }

    func hover(_ new: Place, _ isOn: Bool) {
        if isOn {
            guard !isOver || place != new else { return }
            let arrives = place == nil || (!isOver && CACurrentMediaTime() - leftAt > Self.linger)
            if !arrives, place?.id != new.id { travel += 1 }
            place = new
            isOver = true
        } else if isOver, place?.id == new.id {
            isOver = false
            isPressed = false
            leftAt = CACurrentMediaTime()
        }
    }

    func moved(_ new: Place) {
        if place?.id == new.id, place != new { place = new }
    }

    func press(_ id: Int, _ isDown: Bool) {
        guard !isDown || (isOver && place?.id == id) else { return }
        if isPressed != isDown { isPressed = isDown }
    }
}

extension EnvironmentValues {
    @Entry var hoverGlide: HoverGlide?
}

extension View {
    func joinsHoverGlide(radius: CGFloat, isPressed: Bool = false, isJoined: Bool = true, inset: EdgeInsets = EdgeInsets()) -> some View {
        modifier(HoverGlideMember(radius: radius, isPressed: isPressed, isJoined: isJoined, inset: inset))
    }

    func hoverGlide(axis: Axis = .horizontal, ink: Double = 0.07, depth: CGFloat = 0.92) -> some View {
        modifier(HoverGlideSurface(axis: axis, ink: ink, depth: depth))
    }
}

private struct HoverGlideMember: ViewModifier {
    let radius: CGFloat
    let isPressed: Bool
    let isJoined: Bool
    var inset = EdgeInsets()
    @Environment(\.hoverGlide) private var glide
    @Environment(\.isEnabled) private var isEnabled
    @State private var id: Int?
    @State private var frame = CGRect.zero
    @State private var isOver = false

    func body(content: Content) -> some View {
        if let glide {
            content
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(glide.space)) } action: { whole in
                    let frame = CGRect(x: whole.minX + inset.leading, y: whole.minY + inset.top,
                                       width: max(0, whole.width - inset.leading - inset.trailing),
                                       height: max(0, whole.height - inset.top - inset.bottom))
                    self.frame = frame
                    if let id { glide.moved(.init(id: id, frame: frame, radius: radius)) }
                }
                .onHover { isOver = $0 }
                .onChange(of: isOver && isEnabled && isJoined) { _, isOn in
                    let id = self.id ?? glide.makeID()
                    self.id = id
                    glide.hover(.init(id: id, frame: frame, radius: radius), isOn)
                }
                .onChange(of: isPressed) { _, isDown in
                    if let id { glide.press(id, isDown) }
                }
                .onDisappear {
                    if let id { glide.hover(.init(id: id, frame: frame, radius: radius), false) }
                }
        } else {
            content
        }
    }
}

private struct HoverGlideSurface: ViewModifier {
    let axis: Axis
    let ink: Double
    let depth: CGFloat
    @State private var glide = HoverGlide()

    func body(content: Content) -> some View {
        content
            .environment(\.hoverGlide, glide)
            .background(alignment: .topLeading) { HoverGlideHighlight(glide: glide, axis: axis, ink: ink, depth: depth) }
            .coordinateSpace(.named(glide.space))
    }
}

private struct HoverGlideHighlight: View {
    let glide: HoverGlide
    let axis: Axis
    let ink: Double
    let depth: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        if let place = glide.place {
            let isShown = glide.isOver, isPressed = glide.isPressed && !reduceMotion
            let frame = place.frame, along = axis == .horizontal
            Drop(id: glide.travel, span: along ? Span(start: frame.minX, end: frame.maxX) : Span(start: frame.minY, end: frame.maxY)) { span in
                RoundedRectangle(cornerRadius: place.radius, style: .continuous)
                    .fill(Graphite.ink(ink))
                    .frame(width: along ? max(0, span.length) : frame.width, height: along ? frame.height : max(0, span.length))
                    .scaleEffect(isPressed ? depth : 1)
                    .animation(reduceMotion ? nil : (isPressed ? Graphite.Motion.press : Graphite.Motion.release), value: isPressed)
                    .offset(x: along ? span.start : frame.minX, y: along ? frame.minY : span.start)
            }
            .opacity(isShown ? 1 : 0)
            .animation(reduceMotion ? nil : (isShown ? Graphite.Motion.ease(0.1) : Graphite.Motion.ease(0.22)), value: isShown)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }
}

private struct Arrival: ViewModifier {
    let progress: CGFloat
    var drop: CGFloat = 0

    func body(content: Content) -> some View {
        content
            .scaleEffect(0.86 + 0.14 * progress)
            .blur(radius: 4 * (1 - progress))
            .offset(y: -drop * (1 - progress))
            .opacity(Double(progress))
    }
}

extension AnyTransition {
    static var arrives: AnyTransition {
        .asymmetric(insertion: .modifier(active: Arrival(progress: 0), identity: Arrival(progress: 1)),
                    removal: .opacity.combined(with: .scale(scale: 0.96)))
    }

    static var dropsIn: AnyTransition {
        .asymmetric(insertion: .modifier(active: Arrival(progress: 0, drop: 14), identity: Arrival(progress: 1, drop: 14)),
                    removal: .opacity.combined(with: .scale(scale: 0.96)))
    }

    static var lands: AnyTransition {
        .asymmetric(insertion: .scale(scale: 0.4).combined(with: .opacity), removal: .scale(scale: 0.6).combined(with: .opacity))
    }
}

private struct Bud: ViewModifier {
    let progress: CGFloat
    let reach: CGFloat

    func body(content: Content) -> some View {
        content
            .scaleEffect(x: 0.3 + 0.7 * progress, y: 0.82 + 0.18 * progress, anchor: .leading)
            .offset(x: -reach * (1 - progress))
            .opacity(Double(min(1, progress * 1.6)))
    }
}

extension AnyTransition {
    static func buds(reach: CGFloat) -> AnyTransition {
        .modifier(active: Bud(progress: 0, reach: reach), identity: Bud(progress: 1, reach: reach))
    }
}

struct RollingText: View {
    let text: String
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var last: String?
    @State private var pace = ChangePace<String>()

    var body: some View {
        let isRun = pace.isInRun(text)
        Text(verbatim: text)
            .contentTransition(Self.rolls(from: last ?? text, to: text) ? .numericText() : .opacity)
            .animation(reduceMotion || isRun ? nil : Graphite.Motion.quick, value: text)
            .onChange(of: text, initial: true) { _, new in last = new }
    }

    nonisolated static func rolls(from old: String, to new: String) -> Bool {
        let a = Array(old), b = Array(new)
        guard a.count == b.count, !a.isEmpty else { return false }
        let changed = zip(a, b).filter { $0 != $1 }.count
        return Double(changed) <= Double(a.count) * 0.4
    }
}

/// Positions are measured from where the animation began, as SwiftUI gives a custom animation its values.
struct SpringLeg<V: VectorArithmetic> {
    var start: TimeInterval = 0
    var from = V.zero
    var velocity = V.zero
    var target: V?
    var reach = 0.0

    static var restFraction: Double { 0.0003 }

    func state(at time: TimeInterval, to target: V, spring: Spring) -> (position: V, velocity: V, isAtRest: Bool) {
        let elapsed = max(0, time - start)
        var distance = target
        distance -= from
        var position = spring.value(target: distance, initialVelocity: velocity, time: elapsed)
        let speed = spring.velocity(target: distance, initialVelocity: velocity, time: elapsed)
        var remaining = distance
        remaining -= position
        position += from
        let reach = max(self.reach, Self.energy(distance, velocity, spring: spring))
        return (position, speed, Self.energy(remaining, speed, spring: spring) <= Self.restFraction * Self.restFraction * reach)
    }

    func redirected(at time: TimeInterval, from target: V, spring: Spring) -> SpringLeg {
        let now = state(at: time, to: target, spring: spring)
        var distance = target
        distance -= from
        return SpringLeg(start: time, from: now.position, velocity: now.velocity,
                         reach: max(reach, Self.energy(distance, velocity, spring: spring)))
    }

    private static func energy(_ distance: V, _ speed: V, spring: Spring) -> Double {
        let radian = spring.response / (2 * .pi)
        return distance.magnitudeSquared + speed.magnitudeSquared * radian * radian
    }
}

/// A spring that ends once it is at rest to the eye (`SpringLeg.restFraction`): 0.75 s into the frame view's, whatever
/// the length of the move. SwiftUI's own ends by a measure of its own, later the larger the values it moves: 0.53 s
/// into a move of 1 and 1.0 s into one of 1000 (sampled on macOS 27). It kept the frame view, which moves about a
/// thousand points, 1.3 s in the window, and one with its picture in it, sent back before it had settled, 3.2 s (both
/// measured in a hosted window; what made the second so long was not found).
///
/// It moves by `Spring`'s arithmetic, and one sent somewhere else on its way goes on from where it is at the speed it
/// has. SwiftUI's own animation of the same response and damping is not quite that curve: within 1.5% of the move of
/// it on the way, overshooting 0.3% where this overshoots 0.5%.
///
/// For a long move a view leaves on; a fade, a move of 1, SwiftUI's own spring ends sooner. A view leaving on a
/// transition stays in the window, drawn and taking clicks, until its animation has ended: the frame view, shrunk onto
/// its cell half a second after it was closed, stayed drawn there until then, and a sheet scrolled in that time moved
/// under a picture that did not (`Graphite.Motion.hero`).
struct RestingSpring: CustomAnimation {
    var response: Double
    var dampingFraction: Double

    private var spring: Spring { Spring(response: response, dampingRatio: dampingFraction) }

    private struct LegKey<V: VectorArithmetic>: AnimationStateKey {
        static var defaultValue: SpringLeg<V> { SpringLeg() }
    }

    func animate<V: VectorArithmetic>(value: V, time: TimeInterval, context: inout AnimationContext<V>) -> V? {
        var leg = context.state[LegKey<V>.self]
        leg.target = value
        context.state[LegKey<V>.self] = leg
        let now = leg.state(at: time, to: value, spring: spring)
        return now.isAtRest ? nil : now.position
    }

    func velocity<V: VectorArithmetic>(value: V, time: TimeInterval, context: AnimationContext<V>) -> V? {
        context.state[LegKey<V>.self].state(at: time, to: value, spring: spring).velocity
    }

    /// Takes over from a spring of this kind on its way, of whatever response: the context holds that one's leg, and
    /// `time` goes on from its start. Any other animation runs on beside this one, as SwiftUI combines the two.
    func shouldMerge<V: VectorArithmetic>(previous: Animation, value: V, time: TimeInterval, context: inout AnimationContext<V>) -> Bool {
        guard let previous = previous.base as? RestingSpring else { return false }
        let leg = context.state[LegKey<V>.self]
        if let target = leg.target {
            context.state[LegKey<V>.self] = leg.redirected(at: time, from: target, spring: previous.spring)
        }
        return true
    }
}

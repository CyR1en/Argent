import SwiftUI

/// A knob while a hand has it: it swells, the edge ahead stays with the hand, and the edge behind trails and catches up.
struct HeldMotion {
    struct Size: Equatable {
        var resting: CGSize
        var held: CGSize
    }

    private struct Edge {
        var lag: CGFloat = 0
        var speed: CGFloat = 0

        mutating func trail(_ distance: CGFloat) { lag = min(lag + distance, HeldMotion.mostLag) }

        /// A hand that turns back takes up what this edge was still trailing by, and has it from there on.
        mutating func lead(_ distance: CGFloat) {
            lag = lag > 0 ? max(0, lag - distance) : min(0, lag + distance)
            speed = 0
        }
    }

    /// Where `hold` goes: 0 at rest, `hovered` under a pointer that has not taken the knob, 1 in the hand.
    var level: CGFloat = 0
    private(set) var hold: CGFloat = 0
    private var holdSpeed: CGFloat = 0
    private var left = Edge()
    private var right = Edge()

    static let hovered: CGFloat = 0.3
    private static let mostLag: CGFloat = 24
    private static let mostGive: CGFloat = 9
    private static let grab = Spring(response: 0.26 * Graphite.Motion.slow, dampingRatio: 0.7)
    private static let release = Spring(response: 0.34 * Graphite.Motion.slow, dampingRatio: 0.62)
    private static let catchUp = Spring(response: 0.2 * Graphite.Motion.slow, dampingRatio: 0.5)

    mutating func move(by distance: CGFloat) {
        if distance > 0 {
            left.trail(distance)
            right.lead(distance)
        } else if distance < 0 {
            right.trail(-distance)
            left.lead(-distance)
        }
    }

    mutating func advance(by time: TimeInterval) {
        (level >= hold ? Self.grab : Self.release).update(value: &hold, velocity: &holdSpeed, target: level, deltaTime: time)
        Self.catchUp.update(value: &left.lag, velocity: &left.speed, target: 0, deltaTime: time)
        Self.catchUp.update(value: &right.lag, velocity: &right.speed, target: 0, deltaTime: time)
    }

    var isSettled: Bool {
        abs(hold - level) < 0.002 && abs(holdSpeed) < 0.03
            && [left, right].allSatisfy { abs($0.lag) < 0.05 && abs($0.speed) < 1 }
    }

    /// How far a knob that turns to glass has cleared. It begins past `hovered`, which the spring overshoots.
    var clarity: CGFloat { min(1, max(0, (hold - 0.4) / 0.6)) }

    func rect(around center: CGPoint, size: Size) -> CGRect {
        let width = size.resting.width + (size.held.width - size.resting.width) * hold
        let height = size.resting.height + (size.held.height - size.resting.height) * hold
        let behind = give(left.lag), ahead = give(right.lag)
        let stretched = width + behind + ahead
        let thinned = height * pow(width / stretched, 0.7)
        return CGRect(x: center.x - width / 2 - behind, y: center.y - thinned / 2, width: stretched, height: thinned)
    }

    private func give(_ lag: CGFloat) -> CGFloat {
        lag / (abs(lag) + Self.mostGive) * Self.mostGive * min(1, max(0, hold))
    }
}

extension EnvironmentValues {
    /// Whether a held knob clears into glass. With Reduce Transparency or Increase Contrast that glass is nearly opaque, and
    /// hides what the hand is setting.
    var clearsHeldKnobs: Bool { !accessibilityReduceMotion && !accessibilityReduceTransparency && colorSchemeContrast != .increased }
}

/// `HeldMotion` for a SwiftUI knob. `content` gets the knob's shape around `x`, which is 0 in it, and the motion it comes from.
struct HeldDrop<Content: View>: View {
    let x: CGFloat
    let level: CGFloat
    let size: HeldMotion.Size
    @ViewBuilder let content: (CGRect, HeldMotion) -> Content
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var motion = HeldMotion()

    var body: some View {
        TimelineView(.animation(paused: motion.isSettled)) { timeline in
            content(motion.rect(around: .zero, size: size), motion)
                .onChange(of: timeline.date) { old, new in
                    motion.advance(by: min(max(0, new.timeIntervalSince(old)), 1.0 / 30))
                }
        }
        .onChange(of: x) { old, new in
            if level == 1, !reduceMotion { motion.move(by: new - old) }
        }
        .onChange(of: reduceMotion ? nil : level, initial: true) { _, new in
            if let new { motion.level = new } else { motion = HeldMotion() }
        }
    }
}

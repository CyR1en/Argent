import AppKit
import SwiftUI

/// The clear glass a held knob turns into. `.regular` glass blurs the end of the fill, which is what the hand is setting.
final class SliderLens: NSGlassEffectView {
    private unowned let slider: AdjustmentSliderControl
    private let size: HeldMotion.Size
    private let scale: Scale?
    private(set) var motion = HeldMotion()
    private var center: CGFloat
    private var link: CADisplayLink?
    private var stepped: CFTimeInterval = 0

    init(on slider: AdjustmentSliderControl, size: HeldMotion.Size, hasScale: Bool) {
        self.slider = slider
        self.size = size
        scale = hasScale ? Scale() : nil
        center = slider.knob.midX
        super.init(frame: slider.knob)
        style = .clear
        if !Graphite.isDark {
            // The glass's own edge is white, and a light panel can be white too.
            wantsLayer = true
            layer?.borderWidth = 0.5
            layer?.borderColor = Graphite.inkNSColor(AdjustmentSliderControl.edgeInk).cgColor
        }
        for view in [self, scale].compactMap({ $0 }) {
            view.setAccessibilityElement(false)
            view.setAccessibilityHidden(true)
            slider.addSubview(view)
        }
        place()
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func hold(_ isHeld: Bool) {
        motion.level = isHeld ? 1 : 0
        run()
    }

    func follow() {
        let now = slider.knob.midX
        guard now != center else { return }
        motion.move(by: now - center)
        center = now
        place()
        run()
    }

    /// The knob has moved with its track, and not in the hand.
    func recenter() {
        center = slider.knob.midX
        place()
    }

    func end() {
        link?.invalidate()
        link = nil
        scale?.removeFromSuperview()
        removeFromSuperview()
    }

    private func run() {
        guard link == nil else { return }
        stepped = CACurrentMediaTime()
        let link = displayLink(target: self, selector: #selector(step(_:)))
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    @objc private func step(_ link: CADisplayLink) {
        let now = CACurrentMediaTime(), time = now - stepped
        stepped = now
        advance(by: time)
    }

    func advance(by time: TimeInterval) {
        motion.advance(by: min(time, 1.0 / 30))
        place()
        slider.needsDisplay = true
        guard motion.isSettled else { return }
        link?.invalidate()
        link = nil
        if motion.level == 0 { slider.dropLens() }
    }

    private func place() {
        let middle = CGPoint(x: center, y: slider.knob.midY)
        let rect = motion.rect(around: middle, size: size)
        frame = rect
        cornerRadius = min(rect.width, rect.height) / 2
        layer?.cornerRadius = cornerRadius
        alphaValue = min(1, max(0, motion.hold * 2.2))
        scale?.frame = rect
        scale?.needsDisplay = true
    }

    /// What the lens covers of the exposure scale, on the glass, which would soften the ticks the needle is read against.
    private final class Scale: NSView {
        override var isFlipped: Bool { superview?.isFlipped ?? false }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func draw(_ dirtyRect: NSRect) {
            guard let slider = superview as? AdjustmentSliderControl else { return }
            NSBezierPath(rect: bounds).addClip()
            NSGraphicsContext.current?.cgContext.translateBy(x: -frame.minX, y: -frame.minY)
            slider.drawScaleOnLens()
        }
    }
}

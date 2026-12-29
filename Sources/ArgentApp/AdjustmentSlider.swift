import Accelerate
import AppKit
import ArgentCore
import ArgentRoll
import SwiftUI

enum AdjustmentSliderGroup: Hashable, Sendable {
    case light
    case lens
    case crop
    case mask
    case brush
}

struct AdjustmentSliderSpec: Equatable, Sendable {
    enum Polarity: Equatable, Sendable {
        case bipolar
        case unipolar
    }

    var title: String
    var range: ClosedRange<Float>
    var step: Float
    var defaultValue: Float = 0
    var polarity = Polarity.bipolar
    var arrowStep: Float
    var smallKeyStep: Float
    var largeKeyStep: Float
    var fractionDigits = 0
    var unit = ""
    var clipping: LightClipping?
    var group: AdjustmentSliderGroup?
    var order = 0
    var tint: Tint?

    enum Tint: Equatable, Sendable {
        case warmth
        case magenta
        case hue
        case hueShift(center: Float, reach: Float)
        case chroma(hue: Float)
    }

    var trackPartner: Int?
    var spokenNote = ""
    var isStraighten = false

    static func lensHue(_ control: LensSettings.Control, partner: LensSettings.Control) -> AdjustmentSliderSpec {
        var spec = lensAmount(control)
        spec.range = 0...100
        spec.trackPartner = LensSettings.Control.allCases.firstIndex(of: partner)
        return spec
    }

    static func light(_ control: ManualAdjustments.Control, group: AdjustmentSliderGroup? = .light) -> AdjustmentSliderSpec {
        light(.light(control), group: group)
    }

    static func light(_ slider: ManualAdjustments.Slider, group: AdjustmentSliderGroup? = .light) -> AdjustmentSliderSpec {
        var spec = switch slider {
        case .light(let control):
            AdjustmentSliderSpec(title: control.title, range: control.range, step: control.step, arrowStep: control.arrowStep,
                                 smallKeyStep: control.keyStep(large: false), largeKeyStep: control.keyStep(large: true),
                                 fractionDigits: control == .exposure ? 2 : 0, unit: control == .exposure ? " EV" : "",
                                 clipping: control.clipping)
        case .balance(let control):
            AdjustmentSliderSpec(title: control.title, range: control.range, step: control.step, arrowStep: 1,
                                 smallKeyStep: 5, largeKeyStep: 20,
                                 tint: control == .warmth ? .warmth : .magenta)
        case .lens(let control):
            AdjustmentSliderSpec(title: control.title, range: control.range, step: 1, defaultValue: control.defaultValue, arrowStep: 1,
                                 smallKeyStep: 5, largeKeyStep: 20)
        case .geometry(let control):
            geometry(control)
        case .presence(let control):
            AdjustmentSliderSpec(title: control.title, range: control.range, step: control.step, arrowStep: 1, smallKeyStep: 5,
                                 largeKeyStep: 20)
        }
        spec.group = group
        spec.order = ManualAdjustments.Slider.allCases.firstIndex(of: slider) ?? 0
        return spec
    }

    static let maskAmount = AdjustmentSliderSpec(title: "Amount", range: 0...200, step: 1, defaultValue: 100, polarity: .unipolar,
                                                 arrowStep: 1, smallKeyStep: 5, largeKeyStep: 20, group: .mask, order: -1)

    static let halation = AdjustmentSliderSpec(title: "Halation", range: Float(OutputSettings.halationRange.lowerBound)...Float(OutputSettings.halationRange.upperBound),
                                               step: 1, defaultValue: Float(OutputSettings.defaultHalation), polarity: .unipolar,
                                               arrowStep: 1, smallKeyStep: 5, largeKeyStep: 20)

    static func lensAmount(_ control: LensSettings.Control) -> AdjustmentSliderSpec {
        AdjustmentSliderSpec(title: control.title, range: control.range, step: 1, defaultValue: control.defaultValue,
                             polarity: control == .vignette ? .bipolar : .unipolar,
                             arrowStep: 1, smallKeyStep: 5, largeKeyStep: 20, group: .lens,
                             order: LensSettings.Control.allCases.firstIndex(of: control) ?? 0)
    }

    static func geometry(_ control: GeometrySettings.Control) -> AdjustmentSliderSpec {
        AdjustmentSliderSpec(title: control.title, range: control.range, step: control.step, defaultValue: control.defaultValue,
                             polarity: control == .scale ? .unipolar : .bipolar,
                             arrowStep: control == .straighten ? 0.1 : 1,
                             smallKeyStep: control == .straighten ? 0.1 : 5, largeKeyStep: control == .straighten ? 1 : 20,
                             fractionDigits: control == .straighten ? 2 : 0, unit: control == .straighten ? "°" : "",
                             group: .crop, order: GeometrySettings.Control.allCases.firstIndex(of: control) ?? 0,
                             isStraighten: control == .straighten)
    }

    static func maskBalance(_ control: MaskBalanceControl) -> AdjustmentSliderSpec {
        AdjustmentSliderSpec(title: control.title, range: MaskBalance.range, step: 1, arrowStep: 1, smallKeyStep: 5, largeKeyStep: 20,
                             group: .mask, order: ManualAdjustments.Control.allCases.count + (MaskBalanceControl.allCases.firstIndex(of: control) ?? 0),
                             tint: control == .warmth ? .warmth : .magenta)
    }

    func snapped(_ value: Float) -> Float {
        let perUnit = (1 / step).rounded()
        return min(range.upperBound, max(range.lowerBound, (value * perUnit).rounded() / perUnit))
    }

    func keyStep(large: Bool) -> Float { large ? largeKeyStep : smallKeyStep }

    func scrubbed(from start: Float, steps: CGFloat) -> Float {
        snapped(start + Float(steps.rounded(.towardZero)) * step)
    }

    func formatted(_ value: Float) -> String {
        value.formatted(.number.precision(.fractionLength(fractionDigits))
            .sign(strategy: polarity == .bipolar ? .always(includingZero: false) : .automatic))
    }

    func spoken(_ value: Float) -> String { formatted(value) + unit + spokenNote }

    func fraction(of value: Float) -> CGFloat {
        let span = range.upperBound - range.lowerBound
        return span > 0 ? CGFloat((value - range.lowerBound) / span) : 0.5
    }

    func value(at fraction: CGFloat) -> Float {
        Float(Double(range.lowerBound) + Double(fraction) * (Double(range.upperBound) - Double(range.lowerBound)))
    }

    static let dialPitch: CGFloat = 10
    static let dialFineScale = 0.2
    static let dialDetent = 0.12

    func dialed(from angle: Double, by dx: CGFloat, fine: Bool) -> Double {
        let turned = angle - Double(dx / Self.dialPitch) * (fine ? Self.dialFineScale : 1)
        return min(Double(range.upperBound), max(Double(range.lowerBound), turned))
    }

    func dialRest(_ angle: Double, fine: Bool) -> Float {
        snapped(Float(!fine && abs(angle - Double(defaultValue)) < Self.dialDetent ? Double(defaultValue) : angle))
    }

    var fillOrigin: CGFloat { polarity == .bipolar ? fraction(of: defaultValue) : 0 }

    var markFraction: CGFloat? {
        polarity == .unipolar && defaultValue == range.lowerBound ? nil : fraction(of: defaultValue)
    }

    func sliderHelp(_ does: String) -> String {
        let keys = group == nil ? "Arrows step it, Shift in larger steps."
            : "Arrows, = and − step it, Shift in larger steps; . and , move to the next or previous slider."
        return does + " Double-click to reset. " + keys
            + (clipping == .highlights ? " Hold Option as you drag to see clipped highlights."
               : clipping == .shadows ? " Hold Option as you drag to see clipped shadows." : "")
    }

    var entryLimits: String { "Enter \(formatted(range.lowerBound)) to \(formatted(range.upperBound))\(unit)." }

    func entryHelp(_ does: String) -> String { entryLimits + " " + does }
}

/// A slider in a group (`AdjustmentSliderSpec.group`), as Light's six are, also takes
/// Lightroom Classic's keys: = and − step the focused slider (`keyStep`), . and , move focus to the
/// next or previous one in the group, and Option held while one moves shows the clipping view
/// (`LightClipping`).
struct AdjustmentSlider: NSViewRepresentable {
    @Binding var value: Float
    let spec: AdjustmentSliderSpec
    var label: String? = nil
    var gesture = 0
    var glides = false
    let onEditingChanged: (Bool) -> Void
    let onReset: () -> Void
    let onFocusChanged: (Bool) -> Void
    var onClipping: (Bool) -> Void = { _ in }
    var isClippingShown = true
    var menu: (@MainActor () -> [MenuEntry])? = nil
    var showsRuler = false
    var showsEVScale = false
    var limits: ClosedRange<Float>? = nil
    var onWriteQueued: ((@escaping () -> Void) -> Void)? = nil
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.clearsHeldKnobs) private var clearsHeldKnobs

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> AdjustmentSliderControl {
        let slider = AdjustmentSliderControl()
        slider.cell = AdjustmentSliderCell()
        slider.spec = spec
        slider.isVertical = false
        slider.isContinuous = true
        slider.numberOfTickMarks = 0
        slider.focusRingType = .none
        slider.clipsToBounds = false
        slider.target = context.coordinator
        slider.action = #selector(Coordinator.changed(_:))
        slider.setContentHuggingPriority(.defaultLow, for: .horizontal)
        slider.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return slider
    }

    func updateNSView(_ slider: AdjustmentSliderControl, context: Context) {
        let palette = Graphite.palette
        context.coordinator.parent = self
        var redraw = false
        if slider.spec != spec { slider.spec = spec; redraw = true }
        let replaced = slider.gesture != gesture
        if replaced { slider.gesture = gesture; context.coordinator.dropPending() }
        // NSControl draws again on any set, the same value too. While the pointer drags it the slider's own value leads
        // the edit's, which follows at most every `dragWriteInterval`, so the knob is not put back to the last write,
        // unless the gesture was replaced.
        if !slider.isTrackingPointer || replaced, slider.settledValue != Double(value) {
            if glides, !replaced, !slider.isTrackingPointer, slider.hasShownValue, slider.window != nil {
                slider.glide(to: Double(value))
            } else {
                slider.endGlide()
                slider.doubleValue = Double(value)
                redraw = true
            }
        }
        slider.hasShownValue = true
        if slider.isEnabled != isEnabled { slider.isEnabled = isEnabled; redraw = true }
        if slider.drawnPalette != palette { slider.drawnPalette = palette; redraw = true }
        if slider.showsRuler != showsRuler { slider.showsRuler = showsRuler; redraw = true }
        if slider.showsEVScale != showsEVScale { slider.showsEVScale = showsEVScale; redraw = true }
        slider.limits = limits
        slider.showsLens = clearsHeldKnobs && isEnabled
        slider.onEditingChanged = onEditingChanged
        slider.onTrackingEnded = { [weak coordinator = context.coordinator] in coordinator?.writePending() }
        slider.onReset = onReset
        slider.onFocusChanged = onFocusChanged
        slider.onClipping = onClipping
        slider.menuEntries = menu
        if !isEnabled || (!isClippingShown && slider.isClipping) { slider.endClipping() }
        let title = label ?? spec.title
        if slider.accessibilityLabel() != title {
            slider.setAccessibilityLabel(title)
            slider.setAccessibilityCustomActions([
                NSAccessibilityCustomAction(name: "Reset \(title.lowercased())", target: slider,
                                            selector: #selector(AdjustmentSliderControl.resetFromAccessibility(_:)))
            ])
        }
        let spoken = spec.spoken(value)
        if slider.accessibilityValueDescription() != spoken { slider.setAccessibilityValueDescription(spoken) }
        if redraw { slider.needsDisplay = true }
    }

    static func dismantleNSView(_ slider: AdjustmentSliderControl, coordinator: Coordinator) {
        slider.endGlide()
        slider.dropLens()
        slider.endClipping()
        slider.onClipping = nil
        slider.onTrackingEnded = nil
        slider.onEditingChanged = nil
        slider.onReset = nil
        slider.onFocusChanged = nil
        slider.menuEntries = nil
        slider.target = nil
    }

    static let dragWriteInterval = MaskEditor.flushInterval

    @MainActor final class Coordinator: NSObject {
        var parent: AdjustmentSlider
        private var pending: Float?
        private var lastWrite: CFTimeInterval = 0
        private var writeTask: Task<Void, Never>?
        init(_ parent: AdjustmentSlider) { self.parent = parent }

        @objc func changed(_ slider: AdjustmentSliderControl) {
            let value = slider.limited(Float(slider.doubleValue))
            slider.doubleValue = Double(value)
            guard slider.isTrackingPointer else {
                // A key step writes at once; native accessibility can send an action outside mouse/key tracking.
                if !slider.isInteracting { parent.onEditingChanged(true) }
                parent.value = value
                if !slider.isInteracting { parent.onEditingChanged(false) }
                return
            }
            pending = value
            let now = CACurrentMediaTime(), wait = slider.dragWriteInterval - (now - lastWrite)
            if wait <= 0 {
                writePending()
            } else if writeTask == nil {
                writeTask = Task { [weak self] in
                    try? await Task.sleep(for: .seconds(wait))
                    guard let self, !Task.isCancelled else { return }
                    self.writeTask = nil
                    self.writePending()
                }
                parent.onWriteQueued? { [weak self, weak slider] in
                    guard let self, let slider, slider.isTrackingPointer, slider.target === self else { return }
                    self.writePending()
                }
            }
        }

        func writePending() {
            let value = pending
            dropPending()
            guard let value else { return }
            lastWrite = CACurrentMediaTime()
            parent.value = value
        }

        func dropPending() {
            writeTask?.cancel()
            writeTask = nil
            pending = nil
        }
    }
}

final class AdjustmentSliderControl: NSSlider {
    static let trackInset: CGFloat = 6
    static let dialHeight: CGFloat = 40

    var spec = AdjustmentSliderSpec.light(.contrast) {
        didSet {
            minValue = Double(spec.range.lowerBound)
            maxValue = Double(spec.range.upperBound)
            if spec.isStraighten != oldValue.isStraighten { invalidateIntrinsicContentSize(); dropLens() }
            lens?.recenter()
        }
    }
    var drawnPalette: ThemePalette?
    var showsRuler = false
    var showsEVScale = false { didSet { dropLens() } }
    var limits: ClosedRange<Float>?
    var onEditingChanged: ((Bool) -> Void)?
    var onTrackingEnded: (() -> Void)?
    var onReset: (() -> Void)?
    var onFocusChanged: ((Bool) -> Void)?
    var menuEntries: (@MainActor () -> [MenuEntry])?
    var onClipping: ((Bool) -> Void)?
    private(set) var isInteracting = false
    private(set) var isTrackingPointer = false
    private(set) var isClipping = false
    private var optionHold: Task<Void, Never>?
    static let optionSettle: Duration = .milliseconds(250)
    var optionWait = AdjustmentSliderControl.optionSettle
    var dragWriteInterval = AdjustmentSlider.dragWriteInterval
    var gesture = 0
    var isPointerOverArmedCanvas: @MainActor () -> Bool = { MaskCanvasView.pointerOverArmedCanvas }

    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: spec.isStraighten ? Self.dialHeight : 24)
    }

    var hasShownValue = false
    private var glideTarget: Double?
    private var glideSpeed = 0.0
    private var glideTime: CFTimeInterval = 0
    private var glideLink: CADisplayLink?

    var settledValue: Double { glideTarget ?? doubleValue }

    func glide(to value: Double) {
        guard value != settledValue else { return }
        glideTarget = value
        guard glideLink == nil else { return }
        glideSpeed = 0
        glideTime = CACurrentMediaTime()
        let link = displayLink(target: self, selector: #selector(glideStep(_:)))
        link.add(to: .main, forMode: .common)
        glideLink = link
    }

    func endGlide() {
        glideLink?.invalidate()
        glideLink = nil
        guard let target = glideTarget else { return }
        glideTarget = nil
        glideSpeed = 0
        if doubleValue != target { doubleValue = target; needsDisplay = true }
    }

    @objc private func glideStep(_ link: CADisplayLink) {
        guard let target = glideTarget, maxValue > minValue else { endGlide(); return }
        let now = CACurrentMediaTime()
        var time = min(now - glideTime, 1.0 / 30)
        glideTime = now
        let response = 0.36 * Graphite.Motion.slow
        let stiffness = pow(2 * Double.pi / response, 2), damping = 2 * 0.9 * (2 * Double.pi / response)
        var value = doubleValue
        while time > 0 {
            let step = min(time, 0.002)
            glideSpeed += (-stiffness * (value - target) - damping * glideSpeed) * step
            value += glideSpeed * step
            time -= step
        }
        let span = maxValue - minValue
        if abs(value - target) < span * 0.0005, abs(glideSpeed) < span * 0.02 {
            endGlide()
        } else {
            doubleValue = value
            needsDisplay = true
        }
    }

    var showsLens = false { didSet { if !showsLens { dropLens() } } }
    private(set) var lens: SliderLens?

    var knob: NSRect { (cell as? AdjustmentSliderCell)?.knobRect(flipped: isFlipped) ?? .zero }

    override var doubleValue: Double {
        didSet { lens?.follow() }
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        lens?.recenter()
    }

    static let edgeInk: CGFloat = 0.26
    private static let knobLens = HeldMotion.Size(resting: CGSize(width: 11, height: 11), held: CGSize(width: 24, height: 18))
    private static let needleLens = HeldMotion.Size(resting: CGSize(width: 8, height: 18), held: CGSize(width: 26, height: 22))

    private func holdLens() {
        guard showsLens, !spec.isStraighten else { return }
        let lens = lens ?? SliderLens(on: self, size: showsEVScale ? Self.needleLens : Self.knobLens, hasScale: showsEVScale)
        self.lens = lens
        lens.hold(true)
    }

    func drawScaleOnLens() { (cell as? AdjustmentSliderCell)?.drawEVScaleOnLens() }

    func dropLens() {
        guard let lens else { return }
        lens.end()
        self.lens = nil
        needsDisplay = true
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        if let partner = isPartners(event) { return partner.menu(for: event) }
        guard !isInteracting, let entries = menuEntries?(), !entries.isEmpty else { return nil }
        return NSMenu(entries: entries)
    }

    func limited(_ value: Float) -> Float {
        let snapped = spec.snapped(value)
        guard let limits else { return snapped }
        return min(limits.upperBound, max(limits.lowerBound, snapped))
    }

    private var trackPartner: AdjustmentSliderControl? {
        guard let order = spec.trackPartner, let group = spec.group, let content = window?.contentView else { return nil }
        return Self.sliders(in: group, under: content).first { $0.spec.order == order && $0 !== self }
    }

    private func isPartners(_ event: NSEvent) -> AdjustmentSliderControl? {
        guard let partner = trackPartner, partner.isEnabled == isEnabled, let mine = cell as? AdjustmentSliderCell, let theirs = partner.cell as? AdjustmentSliderCell
        else { return nil }
        let x = convert(event.locationInWindow, from: nil).x, other = partner.convert(event.locationInWindow, from: nil).x
        let own = abs(x - mine.knobRect(flipped: isFlipped).midX), far = abs(other - theirs.knobRect(flipped: partner.isFlipped).midX)
        return far < own ? partner : nil
    }

    override func mouseDown(with event: NSEvent) {
        endSwipe()
        if let partner = isPartners(event) { partner.mouseDown(with: event); return }
        if popUpContextMenuForControlClick(event) { return }
        guard isEnabled, let window, let cell = cell as? AdjustmentSliderCell else { return }
        endGlide()
        window.makeFirstResponder(self)
        if event.clickCount == 2 { onReset?(); return }
        isInteracting = true
        isTrackingPointer = true
        onEditingChanged?(true)
        holdLens()
        defer {
            lens?.hold(false)
            isTrackingPointer = false
            onTrackingEnded?()
            endClipping(); onEditingChanged?(false); isInteracting = false
        }
        setClipping(clips(event.modifierFlags))
        if spec.isStraighten { turnDial(from: event, in: window); return }
        let point = convert(event.locationInWindow, from: nil)
        let knob = cell.knobRect(flipped: isFlipped)
        var offset = knob.insetBy(dx: -4, dy: -7).contains(point) ? point.x - knob.midX : 0, pointer = point.x, held = gesture
        trackPointer(at: pointer - offset, in: cell.barRect(flipped: isFlipped))
        // AppKit's stock cell tracks its private knob geometry. Track our drawn geometry
        // through the same native event loop, including release outside the control.
        while let next = window.nextEvent(matching: [.leftMouseDragged, .leftMouseUp, .flagsChanged],
                                          until: .distantFuture, inMode: .eventTracking, dequeue: true) {
            setClipping(clips(next.modifierFlags))
            if next.type == .flagsChanged { continue }
            if gesture != held { held = gesture; offset = pointer - cell.knobRect(flipped: isFlipped).midX }
            pointer = convert(next.locationInWindow, from: nil).x
            trackPointer(at: pointer - offset, in: cell.barRect(flipped: isFlipped))
            if next.type == .leftMouseUp { break }
        }
    }

    override func keyDown(with event: NSEvent) {
        endSwipe()
        endGlide()
        let arrow = Double(spec.arrowStep) * (event.modifierFlags.contains(.shift) ? 10 : 1)
        switch event.specialKey {
        case .leftArrow, .downArrow: step(to: doubleValue - arrow, event); return
        case .rightArrow, .upArrow: step(to: doubleValue + arrow, event); return
        case .home: step(to: minValue, event); return
        case .end: step(to: maxValue, event); return
        default: break
        }
        guard spec.group != nil, event.modifierFlags.isDisjoint(with: [.command, .control]) else { super.keyDown(with: event); return }
        let large = event.modifierFlags.contains(.shift)
        switch event.charactersIgnoringModifiers {
        case "=", "+": step(to: doubleValue + Double(spec.keyStep(large: large)), event)
        case "-", "_": step(to: doubleValue - Double(spec.keyStep(large: large)), event)
        case ".": focusNeighbour(1)
        case ",": focusNeighbour(-1)
        default: super.keyDown(with: event)
        }
    }

    override func flagsChanged(with event: NSEvent) {
        super.flagsChanged(with: event)
        guard isEnabled, clips(event.modifierFlags), window?.firstResponder === self else { endClipping(); return }
        guard !isClipping, optionHold == nil, !isPointerOverArmedCanvas() else { return }
        let wait = optionWait
        optionHold = Task { [weak self] in
            try? await Task.sleep(for: wait)
            guard let self, !Task.isCancelled, self.isEnabled, self.window?.firstResponder === self,
                  !self.isPointerOverArmedCanvas() else { return }
            self.setClipping(true)
        }
    }

    override func accessibilityPerformIncrement() -> Bool {
        guard isEnabled else { return false }
        endGlide()
        change(to: doubleValue + Double(spec.arrowStep))
        return true
    }

    override func accessibilityPerformDecrement() -> Bool {
        guard isEnabled else { return false }
        endGlide()
        change(to: doubleValue - Double(spec.arrowStep))
        return true
    }

    override func setAccessibilityValue(_ accessibilityValue: Any?) {
        guard let value = accessibilityValue as? NSNumber else { return }
        change(to: value.doubleValue)
    }

    @objc func resetFromAccessibility(_ action: NSAccessibilityCustomAction) -> Bool {
        guard isEnabled else { return false }
        onReset?()
        return true
    }

    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted { onFocusChanged?(true); needsDisplay = true }
        return accepted
    }

    override func resignFirstResponder() -> Bool {
        let accepted = super.resignFirstResponder()
        if accepted {
            endClipping()
            onFocusChanged?(false)
            needsDisplay = true
        }
        return accepted
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        let center = NotificationCenter.default
        if let window { center.removeObserver(self, name: NSWindow.didResignKeyNotification, object: window) }
        if let newWindow {
            center.addObserver(self, selector: #selector(windowResignedKey(_:)), name: NSWindow.didResignKeyNotification, object: newWindow)
        } else {
            endSwipe()
            endClipping()
            endGlide()
            dropLens()
        }
    }

    /// Option's release goes to whichever window is key then, so the view ends with the key window.
    @objc private func windowResignedKey(_ notification: Notification) { endClipping() }

    func endClipping() { setClipping(false) }

    private func setClipping(_ on: Bool) {
        optionHold?.cancel()
        optionHold = nil
        guard on != isClipping else { return }
        isClipping = on
        onClipping?(on)
    }

    private func clips(_ flags: NSEvent.ModifierFlags) -> Bool {
        spec.group != nil && flags.contains(.option) && flags.isDisjoint(with: [.command, .control])
    }

    private func step(to value: Double, _ event: NSEvent) {
        if isEnabled, clips(event.modifierFlags) { setClipping(true) }
        change(to: value)
    }

    private func focusNeighbour(_ offset: Int) {
        guard let group = spec.group, let window, let content = window.contentView else { return }
        let sliders = Self.sliders(in: group, under: content).filter(\.isEnabled)
        guard let index = sliders.firstIndex(where: { $0 === self }) else { return }
        let slider = sliders[(index + offset + sliders.count) % sliders.count]
        guard window.makeFirstResponder(slider) else { return }
        slider.scrollToVisible(slider.bounds)
    }

    static func sliders(in group: AdjustmentSliderGroup, under view: NSView) -> [AdjustmentSliderControl] {
        func found(_ view: NSView) -> [AdjustmentSliderControl] {
            if let slider = view as? AdjustmentSliderControl { return slider.spec.group == group ? [slider] : [] }
            return view.subviews.flatMap(found)
        }
        return found(view).sorted { $0.spec.order < $1.spec.order }
    }

    private func change(to value: Double) {
        guard isEnabled, value.isFinite else { return }
        endGlide()
        let snapped = Double(limited(Float(value)))
        guard snapped != doubleValue else { return }
        isInteracting = true
        onEditingChanged?(true)
        doubleValue = snapped
        sendAction(action, to: target)
        onEditingChanged?(false)
        isInteracting = false
        needsDisplay = true
    }

    private func trackPointer(at x: CGFloat, in track: NSRect) {
        guard track.width > 0 else { return }
        let fraction = min(1, max(0, (x - track.minX) / track.width))
        let snapped = Double(limited(spec.value(at: fraction)))
        guard snapped != doubleValue else { return }
        doubleValue = snapped
        sendAction(action, to: target)
        needsDisplay = true
    }

    private func turnDial(from event: NSEvent, in window: NSWindow) {
        var last = convert(event.locationInWindow, from: nil).x, angle = doubleValue, held = gesture
        NSCursor.closedHand.push()
        defer { NSCursor.pop() }
        while let next = window.nextEvent(matching: [.leftMouseDragged, .leftMouseUp], until: .distantFuture,
                                          inMode: .eventTracking, dequeue: true) {
            if gesture != held { held = gesture; angle = doubleValue }
            let x = convert(next.locationInWindow, from: nil).x, fine = next.modifierFlags.contains(.shift)
            if x != last {
                angle = spec.dialed(from: angle, by: x - last, fine: fine)
                last = x
                setDial(spec.dialRest(angle, fine: fine))
            }
            if next.type == .leftMouseUp { break }
        }
    }

    private func setDial(_ value: Float) {
        let limited = Double(limited(value))
        guard limited != doubleValue else { return }
        doubleValue = limited
        sendAction(action, to: target)
        needsDisplay = true
    }

    private var swipe: (angle: Double, held: Int, end: Task<Void, Never>?)?

    override func scrollWheel(with event: NSEvent) {
        guard spec.isStraighten else { super.scrollWheel(with: event); return }
        guard isEnabled, event.hasPreciseScrollingDeltas, !isTrackingPointer || swipe != nil else {
            nextResponder?.scrollWheel(with: event); return
        }
        if swipe == nil {
            guard event.phase == .began || event.phase == .changed, abs(event.scrollingDeltaX) > abs(event.scrollingDeltaY) else {
                nextResponder?.scrollWheel(with: event); return
            }
            endGlide()
            isInteracting = true
            isTrackingPointer = true
            onEditingChanged?(true)
            swipe = (doubleValue, gesture, nil)
        }
        guard var turn = swipe else { return }
        turn.end?.cancel()
        if gesture != turn.held { turn.held = gesture; turn.angle = doubleValue }
        turn.angle = spec.dialed(from: turn.angle, by: event.scrollingDeltaX, fine: event.modifierFlags.contains(.shift))
        // The fingers have lifted, or the glide after them has run out. A glide begins within a frame of the lift.
        let over = event.phase == .cancelled || event.momentumPhase == .ended || event.momentumPhase == .cancelled
        let wait: Duration = event.phase == .ended ? .milliseconds(60) : .milliseconds(250)
        turn.end = over ? nil : Task { [weak self] in
            try? await Task.sleep(for: wait)
            guard !Task.isCancelled else { return }
            self?.endSwipe()
        }
        swipe = turn
        setDial(spec.dialRest(turn.angle, fine: event.modifierFlags.contains(.shift)))
        if over { endSwipe() }
    }

    private func endSwipe() {
        guard let turn = swipe else { return }
        turn.end?.cancel()
        swipe = nil
        isTrackingPointer = false
        onTrackingEnded?()
        onEditingChanged?(false)
        isInteracting = false
    }

    override func resetCursorRects() {
        if spec.isStraighten, isEnabled { addCursorRect(bounds, cursor: .openHand) } else { super.resetCursorRects() }
    }
}

private final class AdjustmentSliderCell: NSSliderCell {
    private static let knob: CGFloat = 11
    private static let fill: CGFloat = 3
    private static let tinted: CGFloat = 3
    private static let divisions = 20
    private static let tick: CGFloat = 3

    override func barRect(flipped: Bool) -> NSRect {
        guard let view = controlView else { return .zero }
        let inset = AdjustmentSliderControl.trackInset
        let middle = (view as? AdjustmentSliderControl)?.spec.isStraighten == true
            ? (flipped ? Self.dialMiddle : view.bounds.height - Self.dialMiddle) : view.bounds.midY
        return NSRect(x: inset, y: middle - 1, width: max(0, view.bounds.width - 2 * inset), height: 2)
    }

    override func knobRect(flipped: Bool) -> NSRect {
        let track = barRect(flipped: flipped)
        let spec = (controlView as? AdjustmentSliderControl)?.spec
        let fraction = spec?.isStraighten == true ? 0.5 : spec?.fraction(of: floatValue) ?? 0.5
        return NSRect(x: track.minX + CGFloat(fraction) * track.width - Self.knob / 2,
                      y: track.midY - Self.knob / 2, width: Self.knob, height: Self.knob)
    }

    override func drawBar(inside rect: NSRect, flipped: Bool) {
        let track = barRect(flipped: flipped)
        let alpha: CGFloat = isEnabled ? 1 : 0.4
        let control = controlView as? AdjustmentSliderControl
        let spec = control?.spec ?? .light(.contrast)
        if spec.isStraighten {
            drawAngleScale(spec, in: track, alpha: alpha)
            return
        }
        if control?.showsEVScale == true {
            drawEVScale(in: track, alpha: alpha, except: control?.lens?.frame)
            return
        }
        if spec.trackPartner != nil { return }
        let rail = NSRect(x: 0, y: track.minY, width: controlView?.bounds.width ?? track.width, height: track.height)
        if control?.showsRuler == true, isEnabled {
            Graphite.inkNSColor(0.3).setFill()
            let top = flipped ? track.maxY + 2.5 : track.minY - 2.5 - Self.tick
            for division in 0...Self.divisions {
                let x = track.minX + CGFloat(division) / CGFloat(Self.divisions) * track.width
                NSRect(x: x - 0.5, y: top, width: 1, height: Self.tick).fill()
            }
        }
        if let tint = spec.tint {
            let bar = NSRect(x: rail.minX, y: track.midY - Self.tinted / 2, width: rail.width, height: Self.tinted)
            let colors = Self.colors(of: tint).map { $0.withAlphaComponent(alpha) }
            NSGradient(colors: colors)?.draw(in: NSBezierPath(roundedRect: bar, xRadius: Self.tinted / 2, yRadius: Self.tinted / 2), angle: 0)
            return
        }
        Graphite.inkNSColor(0.17 * alpha).setFill()
        NSBezierPath(roundedRect: rail, xRadius: 1, yRadius: 1).fill()
        let knob = knobRect(flipped: flipped)
        let origin = spec.fillOrigin == 0 ? rail.minX : track.minX + spec.fillOrigin * track.width
        let fill = NSRect(x: min(origin, knob.midX), y: track.midY - Self.fill / 2, width: abs(knob.midX - origin), height: Self.fill)
        NSColor(Graphite.selection).withAlphaComponent(0.9 * alpha).setFill()
        NSBezierPath(roundedRect: fill, xRadius: Self.fill / 2, yRadius: Self.fill / 2).fill()
        if let mark = spec.markFraction {
            Graphite.inkNSColor(0.34 * alpha).setFill()
            NSRect(x: track.minX + mark * track.width - 0.5, y: track.midY - 4, width: 1, height: 8).fill()
        }
    }

    private static let dialMiddle: CGFloat = 11
    private static let dialFigures: CGFloat = 31

    private func drawAngleScale(_ spec: AdjustmentSliderSpec, in track: NSRect, alpha: CGFloat) {
        guard let view = controlView else { return }
        let flipped = view.isFlipped, bounds = view.bounds, pitch = AdjustmentSliderSpec.dialPitch
        let angle = doubleValue, middle = bounds.midX, reach = bounds.width / 2
        let scale = view.window?.backingScaleFactor ?? 2
        let moved = NSColor(Graphite.selection)
        let figures: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .regular)]
        let first = Int((max(Double(spec.range.lowerBound), angle - Double(reach / pitch))).rounded(.up))
        let last = Int((min(Double(spec.range.upperBound), angle + Double(reach / pitch))).rounded(.down))
        guard first <= last else { return }
        for degree in first...last {
            let x = middle + CGFloat(Double(degree) - angle) * pitch
            let away = min(1, abs(x - middle) / reach), edge = away < 0.5 ? 1 : pow(max(0, 1 - (away - 0.5) / 0.42), 1.4)
            guard edge > 0 else { continue }
            let level = degree == 0, labeled = degree.isMultiple(of: 5)
            let height: CGFloat = level ? 16 : labeled ? 12 : 6
            let isMoved = angle != 0 && degree != 0 && (angle > 0 ? degree > 0 && Double(degree) < angle : degree < 0 && Double(degree) > angle)
            if abs(x - middle) > Self.markerReach {
                let ink = isMoved ? moved.withAlphaComponent((labeled ? 0.95 : 0.7) * edge * alpha)
                    : Graphite.inkNSColor((level ? 0.85 : labeled ? 0.55 : 0.3) * edge * alpha)
                ink.setFill()
                let left = ((x - 0.5) * scale).rounded() / scale
                NSBezierPath(roundedRect: NSRect(x: left, y: track.midY - height / 2, width: 1, height: height), xRadius: 0.5, yRadius: 0.5).fill()
            }
            guard labeled else { continue }
            let text = NSAttributedString(string: degree < 0 ? "\u{2212}\(-degree)" : "\(degree)", attributes: figures.merging([
                .foregroundColor: NSColor(level || isMoved ? Graphite.text : Graphite.secondaryText).withAlphaComponent(edge * alpha),
            ]) { $1 })
            let size = text.size()
            let lead = degree < 0 ? NSAttributedString(string: "\u{2212}", attributes: figures).size().width : 0
            let y = flipped ? Self.dialFigures - size.height / 2 : bounds.height - Self.dialFigures - size.height / 2
            text.draw(at: NSPoint(x: x - (size.width - lead) / 2 - lead, y: y))
        }
    }

    func drawEVScaleOnLens() {
        guard let flipped = controlView?.isFlipped else { return }
        drawEVScale(in: barRect(flipped: flipped), alpha: isEnabled ? 1 : 0.4)
        drawMarker(at: knobRect(flipped: flipped))
    }

    private func drawEVScale(in track: NSRect, alpha: CGFloat, except lens: NSRect? = nil) {
        let divisions = 30
        let marker = knobRect(flipped: controlView?.isFlipped ?? false).midX
        for division in 0...divisions {
            let x = track.minX + CGFloat(division) / CGFloat(divisions) * track.width
            guard abs(x - marker) > Self.markerReach else { continue }
            if let lens, x > lens.minX, x < lens.maxX { continue }
            let wholeStop = division.isMultiple(of: 3)
            let height: CGFloat = wholeStop ? 13 : 5
            Graphite.inkNSColor((wholeStop ? 0.66 : 0.3) * alpha).setFill()
            NSRect(x: x - 0.5, y: track.midY - height / 2, width: 1, height: height).fill()
        }
    }

    private func drawMarker(at knobRect: NSRect) {
        let height = Self.markerHeight
        NSColor(Graphite.text).withAlphaComponent(isEnabled ? 1 : 0.4).setFill()
        let mark = NSRect(x: knobRect.midX - 1, y: knobRect.midY - height / 2, width: 2, height: height)
        NSBezierPath(roundedRect: mark, xRadius: 1, yRadius: 1).fill()
        for y in [mark.minY, mark.maxY - 2] {
            NSBezierPath(roundedRect: NSRect(x: knobRect.midX - 4, y: y, width: 8, height: 2), xRadius: 1, yRadius: 1).fill()
        }
    }

    private static let markerHeight: CGFloat = 18
    private static let markerReach: CGFloat = 3.5
    private static let dialNeedle: CGFloat = 22

    private static func colors(of tint: AdjustmentSliderSpec.Tint) -> [NSColor] {
        let neutral = NSColor(srgbRed: 0.60, green: 0.63, blue: 0.65, alpha: 1)
        switch tint {
        case .warmth: return [NSColor(srgbRed: 0.31, green: 0.53, blue: 0.85, alpha: 1), neutral, NSColor(srgbRed: 0.88, green: 0.64, blue: 0.24, alpha: 1)]
        case .magenta: return [NSColor(srgbRed: 0.30, green: 0.69, blue: 0.42, alpha: 1), neutral, NSColor(srgbRed: 0.78, green: 0.35, blue: 0.75, alpha: 1)]
        case .hue: return stride(from: Float(0), through: 360, by: 30).map { OklabHue.nsColor($0) }
        case .hueShift(let center, let reach):
            return stride(from: -reach, through: reach, by: reach / 2).map { OklabHue.nsColor(center + $0) }
        case .chroma(let hue):
            return [OklabHue.nsColor(hue, chroma: 0.012), OklabHue.nsColor(hue, chroma: OklabHue.vivid / 2), OklabHue.nsColor(hue)]
        }
    }

    override func drawKnob(_ knobRect: NSRect) {
        if let control = controlView as? AdjustmentSliderControl, control.spec.isStraighten {
            NSColor(Graphite.selection).withAlphaComponent(isEnabled ? 1 : 0.4).setFill()
            let needle = NSRect(x: knobRect.midX - 1, y: knobRect.midY - Self.dialNeedle / 2, width: 2, height: Self.dialNeedle)
            NSBezierPath(roundedRect: needle, xRadius: 1, yRadius: 1).fill()
        } else if let control = controlView as? AdjustmentSliderControl, control.showsEVScale {
            if control.lens == nil { drawMarker(at: knobRect) }
        } else if let hold = (controlView as? AdjustmentSliderControl)?.lens?.motion.hold, let context = NSGraphicsContext.current?.cgContext {
            guard hold < 1 else { return }
            let grown = knobRect.width * 0.4 * hold
            context.saveGState()
            context.setAlpha(min(1, 1 - hold))
            context.beginTransparencyLayer(auxiliaryInfo: nil)
            drawRoundKnob(knobRect.insetBy(dx: -grown, dy: -grown))
            context.endTransparencyLayer()
            context.restoreGState()
        } else {
            drawRoundKnob(knobRect)
        }
    }

    private func drawRoundKnob(_ rect: NSRect) {
        super.drawKnob(rect)
        guard !Graphite.isDark else { return }
        // White on a light panel, which can be white too.
        Graphite.inkNSColor(isEnabled ? AdjustmentSliderControl.edgeInk : 0.14).setStroke()
        let edge = NSBezierPath(ovalIn: rect.insetBy(dx: 0.25, dy: 0.25))
        edge.lineWidth = 0.5
        edge.stroke()
    }
}

struct ValueScrubber: NSViewRepresentable {
    let spec: AdjustmentSliderSpec
    let value: Float
    var gesture = 0
    let onEditingChanged: (Bool) -> Void
    let onScrub: (Float) -> Void
    let onClick: () -> Void
    let onClipping: (Bool) -> Void
    var menu: (@MainActor () -> [MenuEntry])? = nil
    @Environment(\.isEnabled) private var isEnabled

    func makeNSView(context: Context) -> ValueScrubView { ValueScrubView() }

    func updateNSView(_ view: ValueScrubView, context: Context) {
        view.spec = spec
        view.value = value
        view.gesture = gesture
        view.isEnabled = isEnabled
        view.onEditingChanged = onEditingChanged
        view.onScrub = onScrub
        view.onClick = onClick
        view.onClipping = onClipping
        view.menuEntries = menu
    }

    static func dismantleNSView(_ view: ValueScrubView, coordinator: ()) {
        view.onEditingChanged = nil; view.onScrub = nil; view.onClick = nil; view.onClipping = nil; view.menuEntries = nil
    }
}

final class ValueScrubView: NSView {
    var spec = AdjustmentSliderSpec.light(.contrast)
    var value: Float = 0
    var gesture = 0
    var isEnabled = true {
        didSet { if isEnabled != oldValue { window?.invalidateCursorRects(for: self) } }
    }
    var onEditingChanged: ((Bool) -> Void)?
    var onScrub: ((Float) -> Void)?
    var onClick: (() -> Void)?
    var onClipping: ((Bool) -> Void)?
    var menuEntries: (@MainActor () -> [MenuEntry])?
    static let dragThreshold: CGFloat = 3

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func resetCursorRects() { if isEnabled { addCursorRect(bounds, cursor: .resizeLeftRight) } }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard let entries = menuEntries?(), !entries.isEmpty else { return nil }
        return NSMenu(entries: entries)
    }

    override func mouseDown(with event: NSEvent) {
        if popUpContextMenuForControlClick(event) { return }
        guard isEnabled, let window else { return }
        let pressed = convert(event.locationInWindow, from: nil).x
        var start = value, held = gesture, last = pressed, steps: CGFloat = 0, dragging = false, clipping = false
        while let next = window.nextEvent(matching: [.leftMouseDragged, .leftMouseUp, .flagsChanged],
                                          until: .distantFuture, inMode: .eventTracking, dequeue: true) {
            if next.type == .leftMouseUp { break }
            let option = next.modifierFlags.contains(.option) && next.modifierFlags.isDisjoint(with: [.command, .control])
            if dragging, option != clipping { clipping = option; onClipping?(option) }
            guard next.type == .leftMouseDragged else { continue }
            if gesture != held { held = gesture; start = value; steps = 0 }
            let x = convert(next.locationInWindow, from: nil).x
            if !dragging {
                guard abs(x - pressed) >= Self.dragThreshold else { continue }
                dragging = true
                last = pressed
                onEditingChanged?(true)
                if option { clipping = true; onClipping?(true) }
            }
            steps += (x - last) * (next.modifierFlags.contains(.shift) ? 10 : 1)
            last = x
            let scrubbed = spec.scrubbed(from: start, steps: steps)
            if scrubbed != value { value = scrubbed; onScrub?(scrubbed) }
        }
        if clipping { onClipping?(false) }
        if dragging { onEditingChanged?(false) } else { onClick?() }
    }
}

/// How each Light control moves. Lightroom Classic 15.6, observed on this Mac: = and − step
/// Exposure by 0.10 EV and Shift-= (+) by 0.33, a third of a stop; the ±100 controls' steps were
/// not measured, so they take 5 and 20, Lightroom's usual pair, as Presence's five do (`AdjustmentSliderSpec.light`).
extension ManualAdjustments.Control {
    func snapped(_ value: Float) -> Float { AdjustmentSliderSpec.light(self).snapped(value) }

    var arrowStep: Float { self == .exposure ? 0.05 : 1 }

    func keyStep(large: Bool) -> Float {
        self == .exposure ? (large ? 0.33 : 0.1) : (large ? 20 : 5)
    }

    func scrubbed(from start: Float, steps: CGFloat) -> Float {
        AdjustmentSliderSpec.light(self).scrubbed(from: start, steps: steps)
    }

    /// The clipping view Option shows while the control moves, as in Lightroom: clipped highlights
    /// for Exposure, Highlights and Whites, clipped shadows for Shadows and Blacks, none for Contrast.
    var clipping: LightClipping? {
        switch self {
        case .exposure, .highlights, .whites: .highlights
        case .shadows, .blacks: .shadows
        case .contrast: nil
        }
    }
}

/// Lightroom's clipping views of the adjusted frame, on the picture the frame view shows: the
/// film preview in 8-bit codes of the colour space a develop is to write (`FilmPreviews.displayImage`).
/// Lightroom marks a channel clipped at its output's ends; a film print ends at its own paper white and
/// deepest black, which can sit inside the display's codes (Portra 400's at 251 and 17 in Display P3;
/// Summer and Bold reach 255), so a channel clips here where its code reaches the print's own end for
/// the frame's stock and settings (`PrintLimits`, from two tiny renders): at or above its white, or at
/// or below its black. A saturated colour the space cannot hold reaches those ends too, and shows as
/// clipped because it is clipped in the file.
enum LightClipping: Equatable, Sendable {
    case highlights
    case shadows

    func mapped(_ code: UInt8, channel: Int, limits: PrintLimits) -> UInt8 {
        switch self {
        case .highlights: code >= limits.white[channel] ? 255 : 0
        case .shadows: code <= limits.black[channel] ? 0 : 255
        }
    }

    func picture(of image: CGImage, limits: PrintLimits = .display) -> CGImage? {
        let width = image.width, height = image.height
        guard width > 0, height > 0, let space = image.colorSpace, space.model == .rgb,
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue),
              let data = context.data else { return nil }
        context.setBlendMode(.copy)
        context.interpolationQuality = .none
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        let limits = (0..<3).allSatisfy { limits.white[$0] > limits.black[$0] } ? limits : .display
        let tables = (0..<3).map { channel in (0...255).map { mapped(UInt8($0), channel: channel, limits: limits) } }
        let opaque = [UInt8](repeating: 255, count: 256)
        var buffer = vImage_Buffer(data: data, height: vImagePixelCount(height), width: vImagePixelCount(width),
                                   rowBytes: context.bytesPerRow)
        // The function names the bytes A, R, G, B; here they are R, G, B and the skipped fourth.
        let error = vImageTableLookUp_ARGB8888(&buffer, &buffer, tables[0], tables[1], tables[2], opaque, vImage_Flags(kvImageNoFlags))
        return error == kvImageNoError ? context.makeImage() : nil
    }
}

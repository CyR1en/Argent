import AppKit
import ArgentCore
import ArgentRoll
import QuartzCore
import SwiftUI

struct MaskCanvasEvent: Equatable {
    enum Phase: Equatable { case press, drag, release }

    var phase: Phase
    var fractions: CGPoint
    var point: CGPoint
    var modifiers: NSEvent.ModifierFlags
    var clickCount: Int
    var time: TimeInterval = 0

    static func == (a: MaskCanvasEvent, b: MaskCanvasEvent) -> Bool {
        a.phase == b.phase && a.fractions == b.fractions && a.point == b.point
            && a.modifiers.rawValue == b.modifiers.rawValue && a.clickCount == b.clickCount
    }
}

/// It is also where the photograph's menu comes from, and a pin's (`PhotographMenu`): a right-click or a Control-click
/// anywhere on the area (`MaskEditor.canvasTakesMenu`). An AppKit view is given the event the menu was asked with, so
/// Actual Size can zoom about the pointer as smart zoom does, and a pin under it is known; SwiftUI's `contextMenu`
/// gives neither. And the canvas already says whose the pointer is, so a click is the menu's or a press's in one place.
struct MaskCanvas: NSViewRepresentable {
    let editor: MaskEditor
    let geometry: @MainActor () -> FrameGeometry
    let onPress: @MainActor () -> Void

    func makeNSView(context: Context) -> MaskCanvasView {
        let view = MaskCanvasView(editor: editor)
        editor.canvas = view
        return view
    }

    func updateNSView(_ view: MaskCanvasView, context: Context) {
        view.geometry = geometry
        view.onPress = onPress
        view.pictureChanged()
    }

    static func dismantleNSView(_ view: MaskCanvasView, coordinator: ()) { view.teardown() }
}

@MainActor
final class MaskCanvasView: NSView {
    static var pointerOverArmedCanvas = false

    var geometry: (@MainActor () -> FrameGeometry)?
    var onPress: (@MainActor () -> Void)?

    private let editor: MaskEditor
    private var tracking: NSTrackingArea?
    private var flagsMonitor: Any?
    private var pointer: CGPoint?
    private var isPressed = false
    private var isPointerOverArmed = false
    private var follows = false, isObserving = false

    private struct RemovePress {
        let frame: Frame
        let subtracts: Bool
        let isSent: Bool
    }

    private var removePress: RemovePress?
    private var removeSize: Double?
    var removeCommands: (any RemoveCommands)?
    private(set) var removeCounts = (press: 0, drag: 0, release: 0)
    private(set) var lastRemoveEvent: MaskCanvasEvent?
    let ring = MaskBrushRing()

    init(editor: MaskEditor) {
        self.editor = editor
        super.init(frame: .zero)
        wantsLayer = true
        layer?.addSublayer(ring.layer)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    func teardown() {
        removeFlagsMonitor()
        removePress = nil
        if editor.canvas === self {
            setPointerOverArmed(false)
            editor.canvas = nil
        }
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let event = NSApp.currentEvent
        return hitTest(point, modifiers: event?.modifierFlags ?? [], menuClick: MaskEditor.isMenuClick(event))
    }

    func hitTest(_ point: NSPoint, modifiers: NSEvent.ModifierFlags, menuClick: Bool = false) -> NSView? {
        guard !isHiddenOrHasHiddenAncestor else { return nil }
        let local = superview.map { convert(point, from: $0) } ?? point
        if menuClick, removePress == nil, editor.canvasTakesMenu(at: local) { return self }
        return takesPress(at: local, command: modifiers.contains(.command)) ? self : nil
    }

    private var removeFrame: Frame? { editor.model.flatMap(RemovePhotograph.frame) }

    private var followsPointer: Bool { editor.followsPointer || removeFrame != nil }

    func takesPress(at point: CGPoint, command: Bool) -> Bool {
        removeTakesPress(at: point, command: command) || editor.canvasTakesPress(at: point, command: command)
    }

    func removeTakesPress(at point: CGPoint, command: Bool) -> Bool {
        if removePress != nil { return true }
        guard !command, removeFrame != nil, let geometry = geometry?() else { return false }
        return geometry.toolPicture.contains(point)
    }

    private(set) var menusGiven = 0
    private(set) weak var lastMenu: NSMenu?

    /// The menu for a right-click or a Control-click, made from its table at the event (`PhotographMenu.entries`) and never kept as the
    /// view's `menu`, so its keys are shown and bind nothing: the menu bar's items keep them. AppKit asks this before it sends a
    /// Control-click's press, and opens what it gets in place of the press (measured: with none, the press came, and a tool drew).
    /// The keyboard stays with the photograph, as after a press.
    override func menu(for event: NSEvent) -> NSMenu? {
        guard removePress == nil, let model = editor.model,
              let entries = PhotographMenu.entries(at: convert(event.locationInWindow, from: nil), model: model),
              !entries.isEmpty else { return nil }
        menusGiven += 1
        onPress?()
        let menu = NSMenu(entries: entries)
        lastMenu = menu
        return menu
    }

    override func mouseDown(with event: NSEvent) {
        // A Control-click comes here only when no menu was given (Space held, a slider's gesture open, the divider): it is no press
        // either, which would draw, paint a dab or place a gradient where the photographer asked for a menu.
        guard !MaskEditor.isMenuClick(event) else { return }
        let point = convert(event.locationInWindow, from: nil), command = event.modifierFlags.contains(.command)
        if removeTakesPress(at: point, command: command), let frame = removeFrame {
            removePress = RemovePress(frame: frame, subtracts: event.modifierFlags.contains(.option),
                                      isSent: !(editor.model?.masksStandDown(frame) ?? true))
        } else if !editor.canvasTakesPress(at: point, command: command) {
            super.mouseDown(with: event)
            return
        }
        isPressed = true
        onPress?()
        send(.press, event)
    }

    override func mouseDragged(with event: NSEvent) {
        guard isPressed else { super.mouseDragged(with: event); return }
        send(.drag, event)
    }

    override func mouseUp(with event: NSEvent) {
        guard isPressed else { super.mouseUp(with: event); return }
        isPressed = false
        send(.release, event)
        if removePress != nil {
            removePress = nil
            updateRing()
        }
        notePins()
    }

    private func send(_ phase: MaskCanvasEvent.Phase, _ event: NSEvent) {
        guard let geometry = geometry?() else { return }
        let point = convert(event.locationInWindow, from: nil)
        self.pointer = point
        updateRing()
        let fractions = removePress == nil ? geometry.normalized(point) : geometry.sourceNormalized(point)
        let step = MaskCanvasEvent(phase: phase, fractions: fractions, point: point,
                                   modifiers: event.modifierFlags, clickCount: event.clickCount, time: event.timestamp)
        if let removePress {
            if removePress.isSent { sendRemove(step, on: removePress.frame) }
        } else {
            editor.canvasEvent(step)
        }
        if phase == .release { updateRing() }
    }

    private func sendRemove(_ step: MaskCanvasEvent, on frame: Frame) {
        switch step.phase {
        case .press: removeCounts.press += 1
        case .drag: removeCounts.drag += 1
        case .release: removeCounts.release += 1
        }
        lastRemoveEvent = step
        (removeCommands ?? editor.model)?.removeBrush(step, on: frame)
    }

    func toolChanged() {
        if !editor.isArmed, editor.press == nil, !editor.brush.isPainting, removePress == nil { isPressed = false }
        if removePress != nil, removeFrame == nil {
            removePress = nil
            isPressed = false
        }
        updateTrackingAreas()
        updateFlagsMonitor()
        if let window, followsPointer {
            pointer = convert(window.mouseLocationOutsideOfEventStream, from: nil)
        }
        pictureChanged()
    }

    func pictureChanged() {
        noteHover()
        updateRing()
        guard followsPointer || hasCursorRect else { return }
        window?.invalidateCursorRects(for: self)
    }

    func brushChanged() { updateRing() }

    func updateRing() {
        let modifiers = NSEvent.modifierFlags
        if let frame = removeFrame, let model = editor.model {
            guard let pointer, let geometry = geometry?(), !modifiers.contains(.command),
                  removePress != nil || geometry.toolPicture.contains(pointer),
                  removePress?.isSent ?? !model.masksStandDown(frame) else {
                ring.hide()
                return
            }
            let radius = RemovePhotograph.brushRadius(size: model.remove.brushSize) * geometry.sourceLongSideScale(at: pointer)
            ring.show(at: pointer, outer: radius, inner: 0, erase: removePress?.subtracts ?? modifiers.contains(.option))
            return
        }
        guard editor.tool == .brush, let pointer, let geometry = geometry?(),
              editor.brush.isPainting || geometry.toolPicture.contains(pointer), !modifiers.contains(.command),
              !(editor.model.flatMap { model in model.shownFrame.map(model.masksStandDown) } ?? false) else {
            ring.hide()
            return
        }
        let brush = editor.brush.settings, profile = brush.profile
        let scale = geometry.sourceLongSideScale(at: pointer)
        ring.show(at: pointer, outer: CGFloat(profile.outer) * scale, inner: CGFloat(profile.inner) * scale,
                  erase: brush.erase != modifiers.contains(.option))
    }

    private func noteHover() {
        guard editor.canvas === self else { return }
        setPointerOverArmed((editor.isArmed || removeFrame != nil)
                            && (pointer.map { takesPress(at: $0, command: NSEvent.modifierFlags.contains(.command)) } ?? false))
        if !isPressed { notePins() }
    }

    private func notePins() {
        guard editor.canvas === self else { return }
        let area = geometry?().area ?? bounds.size
        let inArea = pointer.map { CGRect(origin: .zero, size: area).contains($0) } ?? false
        editor.pointerMoved(inArea: inArea, over: inArea ? pointer.flatMap { editor.pin(at: $0, pressing: false) } : nil)
    }

    private func followFollowsPointer() {
        guard window != nil else { isObserving = false; return }
        isObserving = true
        let now = withObservationTracking {
            (follows: followsPointer, size: removeFrame == nil ? nil : editor.model?.remove.brushSize)
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in self?.followFollowsPointer() }
        }
        let resized = now.size != removeSize
        removeSize = now.size
        if now.follows != follows {
            follows = now.follows
            toolChanged()
        } else if resized {
            updateRing()
        }
    }

    var pointerLocation: CGPoint? { pointer }

    func pointerMoved(to point: CGPoint?) {
        pointer = point
        noteHover()
        updateRing()
    }

    private func setPointerOverArmed(_ over: Bool) {
        guard over != isPointerOverArmed else { return }
        isPointerOverArmed = over
        Self.pointerOverArmedCanvas = over
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if !isObserving { followFollowsPointer() }
        updateFlagsMonitor()
        if let rate = window?.screen?.maximumFramesPerSecond, rate > 0 { editor.overlay.refreshesPerSecond = rate }
        if window != nil, followsPointer { toolChanged() }
    }

    /// Cursor rects do not refresh when a modifier key changes, and Command turns the canvas into a pan,
    /// so a monitor asks AppKit to rebuild them; the grab hand then follows the key.
    private func updateFlagsMonitor() {
        guard window != nil, followsPointer else { removeFlagsMonitor(); return }
        guard flagsMonitor == nil else { return }
        flagsMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            if let self, event.window === self.window { self.pictureChanged() }
            return event
        }
    }

    private func removeFlagsMonitor() {
        if let flagsMonitor { NSEvent.removeMonitor(flagsMonitor) }
        flagsMonitor = nil
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        tracking = nil
        guard followsPointer else { pointer = nil; return }
        let area = NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) { track(event) }
    override func mouseMoved(with event: NSEvent) { track(event) }

    override func mouseExited(with event: NSEvent) {
        if !editor.brush.isPainting, removePress == nil { pointer = nil }
        noteHover()
        updateRing()
    }

    private func track(_ event: NSEvent) {
        pointer = convert(event.locationInWindow, from: nil)
        noteHover()
        updateRing()
    }

    private var hasCursorRect = false

    /// A crosshair over the picture while a tool is armed; with Command held the press is the frame
    /// view's, so the grab hand where a drag would pan and otherwise whatever the frame view shows. With no
    /// tool, over the selected gradient's handles only: an open hand on what moves it whole, a crosshair on
    /// the rest. The rect beats the frame view's own pointer style (measured, P0-S2).
    override func resetCursorRects() {
        hasCursorRect = false
        guard followsPointer, let geometry = geometry?() else { return }
        let command = NSEvent.modifierFlags.contains(.command)
        if let frame = removeFrame {
            guard !command || geometry.canPan else { return }
            let standsDown = editor.model?.masksStandDown(frame) ?? false
            addCursor(geometry.toolPicture, command ? .openHand : standsDown ? .crosshair : Self.blankCursor)
            return
        }
        guard editor.isArmed else {
            guard !command, let frame = editor.model?.shownFrame else { return }
            let option = NSEvent.modifierFlags.contains(.option), reach = MaskHandleModel.hitRadius
            let pins = MaskPinVisibility.isLive(editor.pinInputs(on: frame)) ? editor.pins(on: frame, geometry: geometry) : []
            let pinOnHandle = pins.contains(where: \.isOnHandle)
            if let shape = editor.shapeUnderHandles(in: frame) {
                for (handle, point) in MaskHandleModel.handles(of: shape, in: geometry) {
                    let cursor: NSCursor = handle.movesWhole ? (option && pinOnHandle ? .resizeLeftRight : .openHand) : .crosshair
                    addCursor(CGRect(x: point.x - reach, y: point.y - reach, width: 2 * reach, height: 2 * reach), cursor)
                }
            }
            for pin in pins where !pin.isOnHandle {
                addCursor(CGRect(x: pin.point.x - reach, y: pin.point.y - reach, width: 2 * reach, height: 2 * reach),
                          option ? .resizeLeftRight : .pointingHand)
            }
            return
        }
        guard !command || geometry.canPan else { return }
        // The brush's ring is its cursor, so the system's is blank over the picture; the rect beats the frame view's pointer style
        // (P0-S2). Not while the masks stand down, when no ring shows.
        let standsDown = editor.model.flatMap { model in model.shownFrame.map(model.masksStandDown) } ?? false
        let armed: NSCursor = editor.tool == .brush && !standsDown ? Self.blankCursor : .crosshair
        addCursor(geometry.toolPicture, command ? .openHand : armed)
    }

    /// A cursor with nothing to see, for the brush, whose ring stands in for it. A cursor rect, not `NSCursor.hide()`, whose unbalanced
    /// calls can leave the cursor lost (R7 5.2).
    static let blankCursor = NSCursor(image: NSImage(size: NSSize(width: 1, height: 1)), hotSpot: .zero)

    /// `rect`'s part of this view, if it has one. A handle zoomed out of the area has none, and the null rectangle
    /// `intersection` gives then is one AppKit throws on, in the display cycle (measured: it took the app down).
    private func addCursor(_ rect: CGRect, _ cursor: NSCursor) {
        let shown = rect.intersection(bounds)
        guard !shown.isNull, !shown.isEmpty else { return }
        addCursorRect(shown, cursor: cursor)
        hasCursorRect = true
    }
}

@MainActor
final class MaskBrushRing {
    let layer = CALayer()
    private let dark = CAShapeLayer(), light = CAShapeLayer()
    private var drawn: (outer: CGFloat, inner: CGFloat, erase: Bool)?

    static let lineWidth: CGFloat = 1, shadowWidth: CGFloat = 2.5
    static let markReach: CGFloat = 4

    private var firm = false

    init() {
        for (shape, colour, width) in [(dark, NSColor.black.withAlphaComponent(MaskOnPicture.hairline(increased: false)), Self.shadowWidth),
                                       (light, NSColor.white.withAlphaComponent(0.95), Self.lineWidth)] {
            shape.fillColor = nil
            shape.strokeColor = colour.cgColor
            shape.lineWidth = width
            layer.addSublayer(shape)
        }
        layer.isHidden = true
        layer.zPosition = 10
    }

    var isShown: Bool { !layer.isHidden }
    var position: CGPoint { layer.position }
    var radii: (outer: CGFloat, inner: CGFloat)? { drawn.map { ($0.outer, $0.inner) } }

    func show(at point: CGPoint, outer: CGFloat, inner: CGFloat, erase: Bool) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let increased = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
        if increased != firm {
            firm = increased
            dark.strokeColor = NSColor.black.withAlphaComponent(MaskOnPicture.hairline(increased: increased)).cgColor
        }
        if drawn.map({ $0.outer != outer || $0.inner != inner || $0.erase != erase }) ?? true {
            let path = CGMutablePath()
            path.addEllipse(in: CGRect(x: -outer, y: -outer, width: 2 * outer, height: 2 * outer))
            if inner > 0.5, outer - inner > 1.5 { path.addEllipse(in: CGRect(x: -inner, y: -inner, width: 2 * inner, height: 2 * inner)) }
            let reach = Self.markReach
            path.move(to: CGPoint(x: -reach, y: 0)); path.addLine(to: CGPoint(x: reach, y: 0))
            if !erase { path.move(to: CGPoint(x: 0, y: -reach)); path.addLine(to: CGPoint(x: 0, y: reach)) }
            dark.path = path
            light.path = path
            drawn = (outer, inner, erase)
        }
        layer.position = point
        layer.isHidden = false
        CATransaction.commit()
    }

    func hide() {
        guard !layer.isHidden else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.isHidden = true
        CATransaction.commit()
    }
}

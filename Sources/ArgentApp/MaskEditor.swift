import AppKit
import ArgentCore
import ArgentRoll
import CoreGraphics
import Observation
import QuartzCore

enum MaskCompilerGate: Equatable, Sendable {
    case open
    case movesToCurrent
    case needsUpdate

    static func forFirstMask(curveVersion: String?, adjustments: ManualAdjustments) -> MaskCompilerGate {
        switch curveVersion {
        case nil, ManualRenderSettings.currentVersion:
            return .open
        case ManualRenderSettings.exposedBaseVersion:
            let readsDifferently = adjustments.exposureEV != 0 && (adjustments.highlights != 0 || adjustments.shadows != 0)
            return readsDifferently ? .needsUpdate : .movesToCurrent
        default:
            return .needsUpdate
        }
    }
}

@MainActor @Observable
final class MaskEditor {
    enum Tool: String, CaseIterable, Sendable {
        case brush, linear, radial

        var title: String {
            switch self {
            case .brush: "Brush"
            case .linear: "Linear"
            case .radial: "Radial"
            }
        }

        func actionName(adding operation: MaskOperation?) -> String {
            guard let operation else { return "Add \(title) Gradient" }
            return "\(operation.title) \(title)"
        }
    }

    struct Selection: Equatable, Sendable {
        var mask: UUID
        var component: Int?
    }

    enum Hover: Equatable, Sendable {
        case mask(UUID)
        case component(UUID, Int)
    }

    struct Press {
        enum Kind: Equatable {
            case draw(Tool, MaskOperation?)
            case handle(MaskHandle)
            case pin(UUID)
            case amount(UUID, from: Float)
        }

        var kind: Kind
        let frame: Frame
        let from: MaskPoint
        let fromPoint: CGPoint
        var target: Selection?
        let selectionBefore: Selection?
        var startShape: MaskShape?
        var live: MaskShape?
        var lastFlush: CFTimeInterval = 0
        var moved = false
        var stackedNext: UUID?

        var isPin: Bool {
            switch kind {
            case .pin, .amount: true
            case .draw, .handle: false
            }
        }
    }

    struct Printed: Equatable {
        let frame: URL
        let mask: UUID
        let component: Int
        let shape: MaskShape
    }

    private(set) var printed: Printed?

    func print(_ printed: Printed?) {
        if self.printed != printed { self.printed = printed }
    }

    struct PrintedValues: Equatable {
        let frame: URL
        let mask: UUID
        var amount: Float
        var adjustments: ManualAdjustments
        var balance: MaskBalance
    }

    private(set) var printedValues: PrintedValues?

    func print(_ values: PrintedValues) {
        if printedValues != values { printedValues = values }
    }

    func printedShape(of mask: UUID, component: Int, on frame: Frame) -> MaskShape? {
        guard let printed, printed.frame == frame.url, printed.mask == mask, printed.component == component else { return nil }
        return printed.shape
    }

    static let flushInterval: CFTimeInterval = 1.0 / 30

    struct PictureLens: Hashable, Sendable {
        let frame: URL
        let lens: MaskLens
        let settings: LensSettings
    }

    private var pictureLens: PictureLens?

    func pictureLens(on frame: Frame) -> PictureLens? {
        pictureLens?.frame == frame.url ? pictureLens : nil
    }

    func lens(on frame: Frame) -> MaskLens? {
        pictureLens(on: frame)?.lens
    }

    private func editingLens(on frame: Frame) -> MaskLens? {
        lens(on: frame) ?? model.flatMap { $0.maskLens(for: frame, settings: $0.lensSettings(for: frame)) }
    }

    private func inPicture(_ shape: MaskShape, on frame: Frame) -> MaskShape {
        editingLens(on: frame).flatMap { $0.toPicture(shape) == nil ? nil : shape.moved(in: $0) { measured, _ in measured } } ?? shape
    }

    @ObservationIgnored private(set) var printSeconds: CFTimeInterval = 0

    func pictureShown(for frame: Frame, settings: DevelopSettings, picture: FilmPreviews.FilmPicture? = nil) {
        let now = model?.maskLens(for: frame, settings: settings.lens, picture: picture).map {
            PictureLens(frame: frame.url, lens: $0, settings: settings.lens)
        }
        if pictureLens != now {
            pictureLens = now
            canvas?.pictureChanged()
        }
    }

    func pictureHidden() {
        pictureLens = nil
    }

    func filmShown(for frame: Frame, settings: DevelopSettings, picture: FilmPreviews.FilmPicture? = nil, renderedIn seconds: CFTimeInterval) {
        pictureShown(for: frame, settings: settings, picture: picture)
        guard press?.frame.url == frame.url || brush.stroke?.frame.url == frame.url else { return }
        printSeconds = max(0, seconds)
        brush.filmShown(renderedIn: seconds)
    }

    private(set) var tool: Tool?
    private(set) var pendingOperation: MaskOperation?
    var selection: Selection? {
        didSet {
            guard selection != oldValue else { return }
            if tool == .brush, let model, let frame = model.shownFrame,
               let target = brush.target(on: frame, model: model), selection?.mask != target.mask {
                putDownTool()
            }
            canvas?.toolChanged()
        }
    }
    var hover: Hover?
    var isPickerOpen = false
    var face = MaskFace.adjust
    var renaming: UUID?
    var isOverlayOn = false
    var overlayColour: MaskOverlayColour {
        didSet { defaults.set(overlayColour.rawValue, forKey: MaskOverlayColour.storageKey) }
    }
    private(set) var arePinsHidden = false
    private(set) var isPointerInArea = false
    private(set) var hoveredPin: UUID?
    private(set) var pinDragAmount: Float?
    @ObservationIgnored private var pinAmountFlushed: CFTimeInterval = -.infinity
    @ObservationIgnored let pinSeeds = MaskPinSeeds()
    @ObservationIgnored private var pinMemo: (masks: [Mask], seeds: [MaskPinSeeds.Key: CGPoint?], anchors: [PinAnchor])?
    private(set) var justPlaced = false
    private(set) var isAdjusting = false
    private(set) var isShaping = false
    private(set) var press: Press?
    private(set) var photographFocusRequests = 0

    @ObservationIgnored weak var canvas: MaskCanvasView?
    @ObservationIgnored weak var model: RollModel?
    @ObservationIgnored let overlay: MaskOverlayStore
    let brush: MaskBrush
    @ObservationIgnored var clock: () -> CFTimeInterval = CACurrentMediaTime
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var flushTask: Task<Void, Never>?

    @ObservationIgnored private(set) var canvasCounts = (press: 0, drag: 0, release: 0)
    @ObservationIgnored private(set) var lastCanvasEvent: MaskCanvasEvent?
    @ObservationIgnored private(set) var flushCount = 0
    #if DEBUG
    @ObservationIgnored private(set) var deletePresses = 0
    #endif

    init(defaults: UserDefaults = .standard, overlay: MaskOverlayStore = MaskOverlayStore()) {
        self.defaults = defaults
        self.overlay = overlay
        brush = MaskBrush(defaults: defaults)
        overlayColour = defaults.string(forKey: MaskOverlayColour.storageKey).flatMap(MaskOverlayColour.init(rawValue:)) ?? .red
        brush.editor = self
    }

    var isArmed: Bool { tool != nil }
    var isPlacing: Bool { press?.live != nil || isShaping || brush.isPainting }
    var followsPointer: Bool { isArmed || selection != nil || arePinsWanted }
    var componentIndex: Int { selection?.component ?? 0 }

    func arm(_ tool: Tool, operation: MaskOperation? = nil) {
        guard self.tool != tool || pendingOperation != operation else { return }
        self.tool = tool
        pendingOperation = operation
        isPickerOpen = false
        justPlaced = false
        canvas?.toolChanged()
    }

    func putToolAway() { putDownTool() }

    private func putDownTool() {
        guard tool != nil else { return }
        tool = nil
        pendingOperation = nil
        brush.target = nil
        canvas?.toolChanged()
    }

    func reset() {
        finishPress()
        tool = nil
        pendingOperation = nil
        brush.target = nil
        selection = nil
        hover = nil
        if hoveredPin != nil { hoveredPin = nil }
        isPickerOpen = false
        renaming = nil
        justPlaced = false
        isAdjusting = false
        isShaping = false
        canvas?.toolChanged()
    }

    func requestPhotographFocus() { photographFocusRequests &+= 1 }

    /// The canvas's hit test asks it, and so do
    /// `FrameView`'s pan and double-click, since SwiftUI feeds them the same events even when an AppKit child took
    /// them (measured, P0-S2: a stroke panned a zoomed frame).
    func canvasTakesPress(at point: CGPoint, command: Bool) -> Bool {
        if press != nil || brush.isPainting { return true }
        guard !command, let geometry = canvas?.geometry?() else { return false }
        if isArmed { return geometry.toolPicture.contains(point) }
        if selection != nil, let frame = model?.shownFrame, let shape = shapeUnderHandles(in: frame),
           MaskHandleModel.hit(at: point, of: shape, in: geometry) != nil {
            return true
        }
        return pin(at: point, pressing: false) != nil
    }

    static var isCommandHeld: Bool {
        (NSApp.currentEvent?.modifierFlags ?? NSEvent.modifierFlags).contains(.command)
    }

    func canvasTakesMenu(at point: CGPoint) -> Bool {
        guard press == nil, !brush.isPainting, !isAdjusting, !isShaping, let model, let frame = model.shownFrame,
              !model.isComparing, model.manualGestures[frame.url] == nil, let geometry = canvas?.geometry?(),
              CGRect(origin: .zero, size: geometry.area).contains(point) else { return false }
        return !Self.isOnDivider(point, in: geometry)
    }

    static var dividerReach: CGFloat { SplitDivider.reach }

    static func isOnDivider(_ point: CGPoint, in geometry: FrameGeometry) -> Bool {
        guard let edge = geometry.filmEdge else { return false }
        let shown = geometry.visiblePicture
        guard !shown.isNull, point.y >= shown.minY, point.y <= shown.maxY else { return false }
        return abs(point.x - edge) <= dividerReach
    }

    /// A right-click, or a Control-click, which is the Mac's other way to ask for a view's menu: never a press, of the canvas's or of
    /// the frame view's own pan and double-click. AppKit asks a view's menu for a Control-click before it sends the press, but only
    /// of a view that has one, and SwiftUI's gestures see the press either way (P0-S2), so each asks here.
    static func isMenuClick(_ event: NSEvent?) -> Bool {
        guard let event else { return false }
        switch event.type {
        case .rightMouseDown, .rightMouseDragged, .rightMouseUp: return true
        case .leftMouseDown, .leftMouseDragged, .leftMouseUp: return event.modifierFlags.contains(.control)
        default: return false
        }
    }

    static var isHandlingMenuClick: Bool { isMenuClick(NSApp.currentEvent) }

    func shapeUnderHandles(in frame: Frame) -> MaskShape? {
        guard let model, let selection, !isArmed || press?.live != nil, !model.masksStandDown(frame),
              let mask = model.mask(selection.mask, for: frame) else { return nil }
        if let press, let live = press.live, press.target?.mask == selection.mask { return live }
        let index = selection.component ?? 0
        guard mask.components.indices.contains(index) else { return nil }
        switch mask.components[index].shape {
        case .linear, .radial: return inPicture(mask.components[index].shape, on: frame)
        case .brush, .smart: return nil
        }
    }

    func canvasEvent(_ event: MaskCanvasEvent) {
        switch event.phase {
        case .press: canvasCounts.press += 1
        case .drag: canvasCounts.drag += 1
        case .release: canvasCounts.release += 1
        }
        lastCanvasEvent = event
        switch event.phase {
        case .press:
            if tool == .brush { brush.press(event) } else { beginPress(event) }
        case .drag:
            if brush.isPainting { brush.drag(event) } else { movePress(event) }
        case .release:
            if brush.isPainting {
                brush.release(event)
            } else {
                movePress(event)
                finishPress()
            }
        }
    }

    private func beginPress(_ event: MaskCanvasEvent) {
        press = nil
        guard let model, let frame = model.shownFrame, let geometry = canvas?.geometry?(), !model.masksStandDown(frame) else { return }
        let from = geometry.maskPoint(event.point)
        let option = event.modifiers.contains(.option)
        if let tool {
            guard tool != .brush else { return }
            press = Press(kind: .draw(tool, pendingOperation), frame: frame, from: from, fromPoint: event.point, selectionBefore: selection)
        } else if let selection, let shape = shapeUnderHandles(in: frame),
                  let handle = MaskHandleModel.hit(at: event.point, of: shape, in: geometry) {
            if option, handle.movesWhole, let mask = model.mask(selection.mask, for: frame),
               pins(on: frame, geometry: geometry).contains(where: { $0.id == mask.id && $0.isOnHandle }) {
                press = Press(kind: .amount(mask.id, from: mask.amount), frame: frame, from: from, fromPoint: event.point,
                              target: Selection(mask: mask.id, component: nil), selectionBefore: selection)
                return
            }
            press = Press(kind: .handle(handle), frame: frame, from: from, fromPoint: event.point,
                          target: Selection(mask: selection.mask, component: selection.component ?? 0),
                          selectionBefore: selection, startShape: shape)
            if handle.movesWhole, let next = pin(at: event.point, pressing: true), next != selection.mask { press?.stackedNext = next }
        } else if let id = pin(at: event.point, pressing: true), let mask = model.mask(id, for: frame) {
            let gradient: (shape: MaskShape, whole: MaskHandle)? = pins(on: frame, geometry: geometry).first { $0.id == id }.flatMap { pin in
                guard pin.component == 0 else { return nil }
                switch inPicture(mask.components[0].shape, on: frame) {
                case .linear(let g): return (.linear(g), .middle)
                case .radial(let g): return (.radial(g), .center)
                case .brush, .smart: return nil
                }
            }
            let kind: Press.Kind = option ? .amount(id, from: mask.amount) : gradient.map { .handle($0.whole) } ?? .pin(id)
            let pinned = Press(kind: kind, frame: frame, from: from, fromPoint: event.point,
                               target: Selection(mask: id, component: gradient != nil && !option ? 0 : nil), selectionBefore: selection,
                               startShape: option ? nil : gradient?.shape)
            press = pinned
            selection = Selection(mask: id, component: nil)
        }
    }

    private func movePress(_ event: MaskCanvasEvent) {
        guard var press, let model, let geometry = canvas?.geometry?(), !model.masksStandDown(press.frame) else { return }
        switch press.kind {
        case .pin:
            return
        case .amount(let id, let start):
            if !press.moved {
                guard abs(event.point.x - press.fromPoint.x) >= MaskHandleModel.dragThreshold else { return }
                model.beginMaskAdjusting(for: press.frame)
                press.moved = true
                self.press = press
                pinAmountFlushed = -.infinity
            }
            let amount = MaskPinModel.amount(from: start, dragged: event.point.x - press.fromPoint.x)
            if pinDragAmount != amount { pinDragAmount = amount }
            flushPinAmount(of: id, force: false)
            return
        case .draw, .handle:
            break
        }
        if press.live == nil {
            guard hypot(event.point.x - press.fromPoint.x, event.point.y - press.fromPoint.y) >= MaskHandleModel.dragThreshold else { return }
        }
        let to = geometry.maskPoint(event.point), constrain = event.modifiers.contains(.shift)
        switch press.kind {
        case .draw(let tool, let operation):
            guard let shape = MaskHandleModel.drawn(tool, from: press.from, to: to, constrain: constrain)?.stamped(editingLens(on: press.frame)?.picture) else { return }
            if press.target == nil {
                guard let target = model.beginDrawnShape(shape, tool: tool, operation: operation, for: press.frame) else {
                    self.press = nil
                    return
                }
                press.target = target
                press.lastFlush = clock()
                selection = target
            }
            press.live = shape
        case .handle(let handle):
            guard let start = press.startShape else { return }
            if press.live == nil {
                model.beginManualGesture(for: press.frame)
                press.lastFlush = -.infinity
            }
            press.live = MaskHandleModel.dragged(handle, start: start, from: press.from, to: to, constrain: constrain)
        case .pin, .amount:
            return
        }
        self.press = press
        flushIfDue()
    }

    private func flushPinAmount(of id: UUID, force: Bool) {
        guard let press, press.moved, let amount = pinDragAmount, let model else { return }
        let elapsed = clock() - pinAmountFlushed, interval = Self.flushInterval
        if force || elapsed >= interval {
            flushTask?.cancel()
            flushTask = nil
            model.moveMaskAmount(amount, mask: id, for: press.frame)
            pinAmountFlushed = clock()
        } else if flushTask == nil {
            flushTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(interval - elapsed))
                guard let self, !Task.isCancelled else { return }
                self.flushTask = nil
                self.flushPinAmount(of: id, force: true)
            }
        }
    }

    private func flushIfDue() {
        guard let press else { return }
        let elapsed = clock() - press.lastFlush, interval = Self.flushInterval
        if elapsed >= interval {
            flush()
        } else if flushTask == nil {
            flushTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(interval - elapsed))
                guard let self, !Task.isCancelled else { return }
                self.flushTask = nil
                self.flush()
            }
        }
    }

    private func flush() {
        flushTask?.cancel()
        flushTask = nil
        guard var press, let live = press.live, let target = press.target else { return }
        flushCount += 1
        let flushed = Printed(frame: press.frame.url, mask: target.mask, component: target.component ?? 0, shape: live)
        if printed != flushed { printed = flushed }
        press.lastFlush = clock()
        self.press = press
    }

    func finishPress() {
        brush.finish()
        guard let done = press else { return }
        if done.isPin {
            if done.moved, case .amount(let id, _) = done.kind { flushPinAmount(of: id, force: true) }
            press = nil
            pinDragAmount = nil
            if done.moved { model?.endMaskAdjusting(for: done.frame) }
            canvas?.pictureChanged()
            return
        }
        flushTask?.cancel()
        flushTask = nil
        guard let live = done.live, let target = done.target, let model else {
            press = nil
            printed = nil
            if let next = done.stackedNext { selection = Selection(mask: next, component: nil) }
            return
        }
        if live != done.startShape {
            model.setComponentShape(live, of: target.mask, component: target.component ?? 0, for: done.frame)
        }
        press = nil
        printed = nil
        switch done.kind {
        case .draw(let tool, let operation):
            model.endManualGesture(for: done.frame, actionName: tool.actionName(adding: operation))
            putDownTool()
        case .handle:
            model.endManualGesture(for: done.frame, actionName: "Adjust Gradient")
        case .pin, .amount:
            break
        }
        justPlaced = true
        canvas?.pictureChanged()
    }

    func cancelPress() {
        brush.cancel()
        guard let done = press else { return }
        if done.isPin {
            flushTask?.cancel()
            flushTask = nil
            press = nil
            pinDragAmount = nil
            guard done.moved else { return }
            sliderEnded()
            model?.cancelManualGesture(for: done.frame)
            canvas?.pictureChanged()
            return
        }
        flushTask?.cancel()
        flushTask = nil
        press = nil
        printed = nil
        guard done.live != nil else { return }
        model?.cancelManualGesture(for: done.frame)
        selection = done.selectionBefore
        canvas?.pictureChanged()
    }

    func didPaint() { justPlaced = true }

    func didPlace(_ target: Selection) {
        selection = target
        putDownTool()
        justPlaced = true
    }

    func sliderBegan() {
        isAdjusting = true
        justPlaced = false
    }

    func sliderEnded() {
        isAdjusting = false
        printedValues = nil
    }

    func shapeRowBegan() { isShaping = true }

    func shapeRowEnded() {
        isShaping = false
        justPlaced = true
    }

    struct PinAnchor: Equatable {
        let mask: Mask
        let anchor: MaskPinAnchor
        let component: Int
    }

    func togglePins() {
        arePinsHidden.toggle()
        if arePinsHidden, let pin = hoveredPin {
            hoveredPin = nil
            if hover == .mask(pin) { hover = nil }
        }
        canvas?.toolChanged()
    }

    func pointerMoved(inArea: Bool, over pin: UUID?) {
        if isPointerInArea != inArea { isPointerInArea = inArea }
        guard hoveredPin != pin else { return }
        if let old = hoveredPin, hover == .mask(old) { hover = nil }
        hoveredPin = pin
        if let pin { hover = .mask(pin) }
    }

    var arePinsWanted: Bool {
        guard !arePinsHidden, let model, let frame = model.shownFrame, model.openAdjustSection == .masks, model.isAdjustmentsShown else { return false }
        return !model.masks(for: frame).isEmpty
    }

    func pinInputs(on frame: Frame) -> MaskPinVisibility.Inputs {
        guard let model else { return MaskPinVisibility.Inputs() }
        let shown = model.openAdjustSection == .masks && model.isAdjustmentsShown && model.shownFrame?.url == frame.url
        return MaskPinVisibility.Inputs(isMasksTabShown: shown, hasMasks: !model.masks(for: frame).isEmpty, isHidden: arePinsHidden,
                                        standsDown: shown && model.masksStandDown(frame), isArmed: isArmed, isPlacing: isPlacing,
                                        isPointerInArea: isPointerInArea, isPinPressed: press?.isPin == true)
    }

    func pinAnchors(on frame: Frame) -> [PinAnchor] {
        guard let model else { return [] }
        let masks = model.masks(for: frame), seeds = pinSeeds.points
        if let memo = pinMemo, memo.masks == masks, memo.seeds == seeds { return memo.anchors }
        let anchors = masks.compactMap { mask in
            MaskPinPlacement.anchor(of: mask, seed: pinSeeds.point(for:)).map { PinAnchor(mask: mask, anchor: $0.anchor, component: $0.component) }
        }
        pinMemo = (masks, seeds, anchors)
        return anchors
    }

    func pins(on frame: Frame, geometry: FrameGeometry) -> [MaskPin] {
        let anchors = pinAnchors(on: frame)
        guard !anchors.isEmpty else { return [] }
        let handled = shapeUnderHandles(in: frame) != nil
        return anchors.map { entry in
            let selected = selection?.mask == entry.mask.id
            let shape = entry.mask.components[entry.component].shape
            let gradient = switch shape {
            case .linear, .radial: true
            case .brush, .smart: false
            }
            let point: CGPoint
            if let remap = lens(on: frame)?.toPicture(shape) {
                let sourcePoint: MaskPoint = switch entry.anchor {
                case .space(let position): position
                case .fractions(let fractions): geometry.maskPoint(forSourceNormalized: fractions)
                }
                point = geometry.point(for: remap.point(sourcePoint))
            } else {
                point = entry.anchor.point(in: geometry)
            }
            return MaskPin(id: entry.mask.id, point: point, component: entry.component, isSelected: selected,
                           isHovered: hoveredPin == entry.mask.id, isEnabled: entry.mask.isEnabled,
                           isOnHandle: selected && handled && gradient && entry.component == componentIndex,
                           isPressed: isPressing(pinOf: entry.mask.id))
        }
    }

    private func isPressing(pinOf mask: UUID) -> Bool {
        guard let press else { return false }
        switch press.kind {
        case .pin(let id), .amount(let id, _): return id == mask
        case .handle(let handle): return press.target?.mask == mask && (handle == .middle || handle == .center)
        case .draw: return false
        }
    }

    func shownPins(on frame: Frame, geometry: FrameGeometry) -> [MaskPin] {
        guard MaskPinVisibility.isShown(pinInputs(on: frame)) else { return [] }
        let reach = MaskPinModel.selectedDiameter
        let area = CGRect(origin: .zero, size: geometry.area).insetBy(dx: -reach, dy: -reach)
        return pins(on: frame, geometry: geometry).filter { $0.point.x.isFinite && $0.point.y.isFinite && area.contains($0.point) }
    }

    func pin(at point: CGPoint, pressing: Bool) -> UUID? {
        guard let model, let frame = model.shownFrame, let geometry = canvas?.geometry?(), MaskPinVisibility.isLive(pinInputs(on: frame)) else {
            return nil
        }
        let pins = pins(on: frame, geometry: geometry)
        return pressing ? MaskPinModel.pressed(at: point, in: pins, area: geometry.area) : MaskPinModel.hovered(at: point, in: pins, area: geometry.area)
    }

    func pinAmountTagPlace(on frame: Frame, geometry: FrameGeometry) -> (mask: UUID, point: CGPoint)? {
        guard let press, press.moved, case .amount(let id, _) = press.kind, press.frame.url == frame.url,
              let pin = pins(on: frame, geometry: geometry).first(where: { $0.id == id }) else {
            return nil
        }
        let above = MaskPinModel.selectedDiameter / 2 + 20
        let x = min(max(pin.point.x, 48), geometry.area.width - 48), y = pin.point.y - above < 16 ? pin.point.y + above : pin.point.y - above
        return (id, CGPoint(x: x, y: y))
    }

    func pinAmountTagText(for mask: UUID) -> String? {
        guard let press, case .amount(let id, _) = press.kind, id == mask, let amount = pinDragAmount else { return nil }
        return MaskPinModel.tag(amount)
    }

    func pinAmountTag(on frame: Frame, geometry: FrameGeometry) -> (text: String, point: CGPoint)? {
        guard let place = pinAmountTagPlace(on: frame, geometry: geometry), let text = pinAmountTagText(for: place.mask) else { return nil }
        return (text, place.point)
    }

    func toggleOverlay() {
        if isOverlayOn || justPlaced {
            isOverlayOn = false
            justPlaced = false
        } else {
            isOverlayOn = true
        }
    }

    func setOverlay(on: Bool) {
        isOverlayOn = on
        if !on { justPlaced = false }
    }

    func nextOverlayColour() { overlayColour = overlayColour.next }

    func escape() -> Bool {
        // The name field's own Escape never fires: its field editor has the key and sends it on, here, past the row (measured, task R).
        if renaming != nil {
            renaming = nil
            return true
        }
        if press != nil || brush.isPainting { cancelPress(); return true }
        if isArmed { putDownTool(); return true }
        if isPickerOpen { isPickerOpen = false; return true }
        if selection?.component != nil { selection?.component = nil; return true }
        if selection != nil {
            selection = nil
            justPlaced = false
            return true
        }
        return false
    }

    func deleteSelection() -> Bool {
        #if DEBUG
        deletePresses += 1
        #endif
        guard let model, let frame = model.shownFrame, selection != nil else { return false }
        return model.deleteSelection(for: frame)
    }

    static func reconciled(_ selection: Selection?, from old: [Mask], to new: [Mask]) -> Selection? {
        let known = Set(old.map(\.id))
        if let added = new.first(where: { !known.contains($0.id) }) { return Selection(mask: added.id, component: nil) }
        let changed = new.filter { mask in old.first { $0.id == mask.id }.map { $0 != mask } ?? false }
        if changed.count == 1, changed[0].id != selection?.mask { return Selection(mask: changed[0].id, component: nil) }
        return kept(selection, in: new)
    }

    static func kept(_ selection: Selection?, in masks: [Mask]) -> Selection? {
        guard let selection, let mask = masks.first(where: { $0.id == selection.mask }) else { return nil }
        if let component = selection.component, !mask.components.indices.contains(component) {
            return Selection(mask: selection.mask, component: nil)
        }
        return selection
    }
}

extension MaskOperation {
    var title: String {
        switch self {
        case .add: "Add"
        case .subtract: "Subtract"
        case .intersect: "Intersect"
        }
    }

    var symbol: String {
        switch self {
        case .add: "plus"
        case .subtract: "minus"
        case .intersect: "multiply"
        }
    }
}

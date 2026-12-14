import AppKit
import ArgentCore
import ArgentRoll
import SwiftUI

struct CropCanvas: NSViewRepresentable {
    let editor: CropEditor
    let model: RollModel
    let frame: Frame
    let geometry: @MainActor () -> FrameGeometry
    let nativeLongSide: Int?
    let horizonSample: HorizonSample?
    let onPress: @MainActor () -> Void

    func makeNSView(context: Context) -> CropCanvasView {
        let view = CropCanvasView(editor: editor)
        editor.canvas = view
        return view
    }

    func updateNSView(_ view: CropCanvasView, context: Context) {
        view.model = model
        view.targetFrame = frame
        view.geometry = geometry
        view.nativeLongSide = nativeLongSide
        view.horizonSample = horizonSample
        view.onPress = onPress
        view.window?.invalidateCursorRects(for: view)
    }

    static func dismantleNSView(_ view: CropCanvasView, coordinator: ()) { view.teardown() }
}

@MainActor
final class CropCanvasView: NSView {
    private enum Gesture {
        case resize(CropHandle), pan, rotate, level, drawGuide, guideEndpoint(Int, isStart: Bool), quadCorner(Int)

        var actionName: String {
            switch self {
            case .resize: "Crop"
            case .pan: "Move Crop"
            case .rotate, .level: "Straighten"
            case .drawGuide, .guideEndpoint: "Guided Upright"
            case .quadCorner: "4-Corner Warp"
            }
        }
    }

    private struct Drag {
        let gesture: Gesture
        let frame: Frame
        let settings: GeometrySettings
        let geometry: FrameGeometry
        let start: CGPoint
        let startNormalized: CGPoint
        let sourceWidth: Int
        let sourceHeight: Int
        let resolved: ResolvedGeometry?
        let constraint: [SIMD2<Double>]?
        let guides: [GeometrySettings.GuideLine]
        let pendingFirstGuide: GeometrySettings.GuideLine?
        var hasMoved = false

        var canvasWidth: Int { settings.orientation.swapsAxes ? sourceHeight : sourceWidth }
        var canvasHeight: Int { settings.orientation.swapsAxes ? sourceWidth : sourceHeight }
        var canvasAspect: CGFloat { CGFloat(canvasWidth) / CGFloat(canvasHeight) }
    }

    weak var model: RollModel?
    var targetFrame: Frame?
    var geometry: (@MainActor () -> FrameGeometry)?
    var nativeLongSide: Int?
    var horizonSample: HorizonSample?
    var onPress: (@MainActor () -> Void)?

    private let editor: CropEditor
    private var drag: Drag?
    private var eventMonitor: Any?

    init(editor: CropEditor) {
        self.editor = editor
        super.init(frame: .zero)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    func takesPress(at point: CGPoint, command: Bool) -> Bool {
        if drag != nil { return true }
        guard !command, let geometry = geometry?(), let model, let frame = targetFrame,
              model.isCropTabShown, model.shownFrame?.url == frame.url, model.canAdjust(frame) else { return false }
        let tool = editor.activeTool
        let radius = CropInteraction.handleHitRadius
        let nearPicture = geometry.picture.insetBy(dx: -radius, dy: -radius).contains(point)
        if tool == .level { return nearPicture }
        let settings = model.geometrySettings(for: frame)
        let size = model.cropSourceSize(for: frame, nativeLongSide: nativeLongSide)
        let (width, height) = (size.width, size.height)
        let resolved = tool == .guided ? try? ResolvedGeometry(settings, sourceWidth: width, sourceHeight: height, applyCrop: false) : nil
        let handle = CropInteraction.hitTest(point: point, picture: geometry.picture, settings: settings, tool: tool,
                                             pendingFirstGuide: editor.pendingFirstGuide, resolved: resolved)
        if tool == .guided {
            switch handle {
            case .guideStart, .guideEnd: return true
            default: return nearPicture
            }
        }
        return handle != nil
    }

    func canFinishCrop(at point: CGPoint) -> Bool {
        guard editor.activeTool == .crop, let geometry = geometry?(), let model, let frame = targetFrame else { return false }
        return CropInteraction.hitTest(point: point, picture: geometry.picture, settings: model.geometrySettings(for: frame),
                                       tool: .crop) == .interior
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let event = NSApp.currentEvent
        guard !isHiddenOrHasHiddenAncestor, !MaskEditor.isMenuClick(event) else { return nil }
        let local = superview.map { convert(point, from: $0) } ?? point
        let modifiers = event?.modifierFlags ?? NSEvent.modifierFlags
        return takesPress(at: local, command: modifiers.contains(.command)) ? self : nil
    }

    func cancelDrag() {
        guard let drag else { return }
        self.drag = nil
        if editor.canvas == nil || editor.canvas === self {
            if case .guideEndpoint = drag.gesture { editor.pendingFirstGuide = drag.pendingFirstGuide }
            editor.clearDragState()
            editor.validationMessage = nil
        }
        model?.cancelCropAdjusting(for: drag.frame)
        window?.invalidateCursorRects(for: self)
    }

    func teardown() {
        cancelDrag()
        removeEventMonitor()
        horizonSample = nil
        if editor.canvas === self { editor.canvas = nil }
    }

    override func mouseDown(with event: NSEvent) {
        guard drag == nil, !MaskEditor.isMenuClick(event) else { return }
        let point = convert(event.locationInWindow, from: nil)
        guard takesPress(at: point, command: event.modifierFlags.contains(.command)),
              let model, let frame = targetFrame, let geometry = geometry?() else {
            super.mouseDown(with: event)
            return
        }
        onPress?()
        let settings = model.geometrySettings(for: frame)
        let guides = currentGuides(in: settings)
        let size = model.cropSourceSize(for: frame, nativeLongSide: nativeLongSide)
        let (width, height) = (size.width, size.height)
        let resolved = try? ResolvedGeometry(settings, sourceWidth: width, sourceHeight: height, applyCrop: false)
        let handle = CropInteraction.hitTest(point: point, picture: geometry.picture, settings: settings,
                                             tool: editor.activeTool, pendingFirstGuide: editor.pendingFirstGuide, resolved: resolved)
        guard let gesture = gesture(for: handle, guideCount: guides.count) else { return }
        let constraint: [SIMD2<Double>]?
        switch gesture {
        case .resize where settings.constrainToImage, .pan where settings.constrainToImage:
            constraint = resolved?.orientedQuadInCanvas.map { SIMD2(Double($0.x), Double($0.y)) }
        default:
            constraint = nil
        }
        let start = geometry.normalized(point)
        drag = Drag(gesture: gesture, frame: frame, settings: settings, geometry: geometry, start: point,
                    startNormalized: start, sourceWidth: width, sourceHeight: height, resolved: resolved, constraint: constraint,
                    guides: guides, pendingFirstGuide: editor.pendingFirstGuide)
        model.beginCropAdjusting(for: frame)
        editor.isDragging = true
        editor.activeHandle = handle
        editor.validationMessage = nil
        switch gesture {
        case .pan, .resize:
            if model.frameZoom.isFitted { editor.heldFit = geometry.picture }
        case .level:
            editor.levelLine = (start: start, end: start)
        case .drawGuide:
            editor.selectedGuide = nil
            updateDraftGuide(from: start, to: start)
        case .guideEndpoint(let index, let isStart):
            editor.selectedGuide = index
            guard guides.indices.contains(index) else { return }
            let line = guides[index]
            let end = isStart ? line.start : line.end
            let display = resolved?.orientedToCanvas(end) ?? end
            editor.loupePoint = CGPoint(x: CGFloat(display.x), y: CGFloat(display.y))
        default:
            break
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard let drag else { return }
        self.drag?.hasMoved = true
        updateDrag(drag, point: convert(event.locationInWindow, from: nil), modifiers: event.modifierFlags)
    }

    override func mouseUp(with event: NSEvent) {
        guard let drag, let model else { return }
        let point = convert(event.locationInWindow, from: nil)
        let end = drag.geometry.normalized(point)
        defer {
            self.drag = nil
            editor.clearDragState()
            window?.invalidateCursorRects(for: self)
        }
        switch drag.gesture {
        case .level:
            if let delta = CropInteraction.levelAngle(from: drag.startNormalized, to: end, canvasAspect: drag.canvasAspect) {
                applyStraighten(drag.settings.straighten + delta, during: drag)
            }
            editor.activeTool = .crop
        case .drawGuide:
            finishGuide(drag, at: end)
        default:
            if point != drag.start || drag.hasMoved {
                updateDrag(drag, point: point, modifiers: event.modifierFlags)
            }
        }
        model.endCropAdjusting(for: drag.frame, actionName: drag.gesture.actionName)
        if editor.heldFit != nil, model.cropFace == .crop {
            let edit = model.geometrySettings(for: drag.frame)
            if edit.crop != drag.settings.crop {
                editor.placement = edit.constrainToImage && !edit.crop.isFull
                    ? FrameGeometry.CropPlacement(edit, in: drag.geometry) : nil
            }
        }
    }

    private func gesture(for handle: CropHandle?, guideCount: Int) -> Gesture? {
        switch editor.activeTool {
        case .crop, .quad:
            switch handle {
            case .topLeft, .topRight, .bottomRight, .bottomLeft, .top, .right, .bottom, .left:
                return handle.map(Gesture.resize)
            case .interior: return .pan
            case .rotate: return .rotate
            case .quadCorner(let index): return .quadCorner(index)
            default: return nil
            }
        case .level: return .level
        case .guided:
            switch handle {
            case .guideStart(let index): return .guideEndpoint(index, isStart: true)
            case .guideEnd(let index): return .guideEndpoint(index, isStart: false)
            default: return guideCount < GeometrySettings.WarpMode.guideCount.upperBound ? .drawGuide : nil
            }
        }
    }

    private func updateDrag(_ drag: Drag, point: CGPoint, modifiers: NSEvent.ModifierFlags) {
        let end = drag.geometry.normalized(point)
        let delta = CGSize(width: end.x - drag.startNormalized.x, height: end.y - drag.startNormalized.y)
        let crop = drag.settings.crop
        switch drag.gesture {
        case .resize(let handle):
            let currentAspect = Double(crop.width) * Double(drag.canvasWidth) / (Double(crop.height) * Double(drag.canvasHeight))
            let aspect = drag.settings.aspectLock.ratio(canvasWidth: drag.canvasWidth, canvasHeight: drag.canvasHeight)
                ?? (modifiers.contains(.shift) ? currentAspect : nil)
            let constrainCoverage: ((GeometrySettings.CropRect) -> ResolvedGeometry.CropCoverage)? = drag.settings.constrainToImage
                ? drag.resolved.map { resolved in { resolved.cropCoverage($0) } }
                : nil
            let resized = CropInteraction.resizedCrop(from: crop, handle: handle, deltaNormalized: delta,
                                                      aspectRatio: aspect, symmetric: modifiers.contains(.option),
                                                      canvasWidth: drag.canvasWidth, canvasHeight: drag.canvasHeight,
                                                      constrainPolygon: drag.constraint,
                                                      constrainCoverage: constrainCoverage)
            model?.moveGeometry(drag.settings.settingCrop(resized), for: drag.frame)
        case .pan:
            let constrainCoverage: ((GeometrySettings.CropRect) -> ResolvedGeometry.CropCoverage)? = drag.settings.constrainToImage
                ? drag.resolved.map { resolved in { resolved.cropCoverage($0) } }
                : nil
            let panned = CropInteraction.pannedCrop(from: crop, deltaNormalized: delta, constrainPolygon: drag.constraint,
                                                    constrainCoverage: constrainCoverage)
            model?.moveGeometry(drag.settings.settingCrop(panned), for: drag.frame)
        case .rotate:
            let center = drag.geometry.point(forNormalized: CGPoint(x: CGFloat(crop.midX), y: CGFloat(crop.midY)))
            let angle = CropInteraction.straightenDelta(startPoint: drag.start, currentPoint: point, center: center)
            let degrees = drag.settings.straighten + angle
            applyStraighten(abs(degrees) < 0.12 ? 0 : degrees, during: drag)
        case .level:
            editor.levelLine = (start: drag.startNormalized, end: end)
            editor.straightenAnglePill = CropInteraction.levelAngle(from: drag.startNormalized, to: end, canvasAspect: drag.canvasAspect)
                .map { clampedStraighten(drag.settings.straighten + $0) }
        case .drawGuide:
            updateDraftGuide(from: drag.startNormalized, to: end)
        case .guideEndpoint(let index, let isStart):
            moveGuide(drag, index: index, isStart: isStart, delta: delta)
        case .quadCorner(let index):
            moveQuad(drag, index: index, delta: delta)
        }
    }

    private func clampedStraighten(_ angle: Float) -> Float {
        let range = GeometrySettings.straightenRange
        return min(max((angle * 100).rounded() / 100, range.lowerBound), range.upperBound)
    }

    private func applyStraighten(_ value: Float, during drag: Drag) {
        let angle = clampedStraighten(value)
        editor.straightenAnglePill = angle
        do {
            let next = try drag.settings.straightened(to: angle, sourceWidth: drag.sourceWidth, sourceHeight: drag.sourceHeight)
            model?.moveGeometry(next, for: drag.frame)
            editor.validationMessage = nil
        } catch {
            editor.validationMessage = error.localizedDescription
        }
    }

    private func currentGuides(in settings: GeometrySettings) -> [GeometrySettings.GuideLine] {
        if case .guided(let lines) = settings.warpMode { return lines }
        return editor.pendingFirstGuide.map { [$0] } ?? []
    }

    private func guidePoint(_ point: CGPoint) -> MaskPoint {
        MaskPoint(x: Float(point.x), y: Float(point.y))
    }

    private func updateDraftGuide(from start: CGPoint, to end: CGPoint) {
        editor.draftGuide = (start: guidePoint(start), end: guidePoint(end))
        editor.loupePoint = end
    }

    private func finishGuide(_ drag: Drag, at end: CGPoint) {
        let displayStart = guidePoint(drag.startNormalized), displayEnd = guidePoint(end)
        let start: MaskPoint, orientedEnd: MaskPoint
        if let resolved = drag.resolved {
            guard let mappedStart = resolved.canvasToOriented(drag.startNormalized), let mappedEnd = resolved.canvasToOriented(end) else {
                editor.validationMessage = "Draw guides inside the visible photograph."
                return
            }
            (start, orientedEnd) = (mappedStart, mappedEnd)
        } else {
            (start, orientedEnd) = (displayStart, displayEnd)
        }
        let axis = CropInteraction.guideAxis(from: displayStart, to: displayEnd, canvasAspect: drag.canvasAspect)
        do {
            let guide = try GeometrySettings.GuideLine(axis: axis, start: start, end: orientedEnd)
            if drag.guides.isEmpty {
                editor.pendingFirstGuide = guide
                editor.selectedGuide = 0
            } else if applyValidatedGeometry(during: drag, { try drag.settings.settingWarpMode(.guided(drag.guides + [guide])) }) {
                editor.pendingFirstGuide = nil
                editor.selectedGuide = drag.guides.count
            }
        } catch {
            editor.validationMessage = error.localizedDescription
        }
    }

    private func moveGuide(_ drag: Drag, index: Int, isStart: Bool, delta: CGSize) {
        guard drag.guides.indices.contains(index) else { return }
        var guides = drag.guides
        let line = guides[index], original = isStart ? line.start : line.end
        let displayStart = drag.resolved?.orientedToCanvas(original) ?? original
        let displayTarget = CGPoint(x: CGFloat(displayStart.x) + delta.width, y: CGFloat(displayStart.y) + delta.height)
        let moved: MaskPoint
        if let resolved = drag.resolved {
            guard let orientedTarget = resolved.canvasToOriented(displayTarget) else {
                editor.validationMessage = "Keep guide handles inside the visible photograph."
                return
            }
            moved = orientedTarget
        } else {
            moved = guidePoint(displayTarget)
        }
        editor.loupePoint = displayTarget
        do {
            guides[index] = try GeometrySettings.GuideLine(axis: line.axis, start: isStart ? moved : line.start,
                                                           end: isStart ? line.end : moved)
            if guides.count == 1 {
                editor.pendingFirstGuide = guides[index]
                editor.validationMessage = nil
            } else {
                applyValidatedGeometry(during: drag) { try drag.settings.settingWarpMode(.guided(guides)) }
            }
        } catch {
            editor.validationMessage = error.localizedDescription
        }
    }

    private func moveQuad(_ drag: Drag, index: Int, delta: CGSize) {
        let quad: GeometrySettings.CornerQuad = if case .quad(let quad) = drag.settings.warpMode { quad }
            else { CropInteraction.defaultQuad() }
        var corners = quad.corners
        guard corners.indices.contains(index) else { return }
        let original = corners[index]
        corners[index] = MaskPoint(x: min(1, max(0, original.x + Float(delta.width))),
                                  y: min(1, max(0, original.y + Float(delta.height))))
        applyValidatedGeometry(during: drag) {
            let moved = try GeometrySettings.CornerQuad(topLeft: corners[0], topRight: corners[1],
                                                       bottomRight: corners[2], bottomLeft: corners[3])
            return try drag.settings.settingWarpMode(.quad(moved))
        }
    }

    @discardableResult
    private func applyValidatedGeometry(during drag: Drag, _ makeSettings: () throws -> GeometrySettings) -> Bool {
        do {
            let settings = try makeSettings()
            let width = drag.sourceWidth, height = drag.sourceHeight
            _ = try ResolvedGeometry(settings, sourceWidth: width, sourceHeight: height, applyCrop: false)
            let constrained = settings.constrained(sourceWidth: width, sourceHeight: height)
            if settings.constrainToImage {
                _ = try ResolvedGeometry(constrained, sourceWidth: width, sourceHeight: height)
            }
            model?.moveGeometry(constrained, for: drag.frame)
            editor.validationMessage = nil
            return true
        } catch {
            editor.validationMessage = error.localizedDescription
            return false
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        removeEventMonitor()
        guard window != nil else { return }
        eventMonitor = NSEvent.addLocalMonitorForEvents(matching: [.flagsChanged, .keyDown]) { [weak self] event in
            guard let self, let window = self.window, event.window === window else { return event }
            if event.type == .flagsChanged {
                window.invalidateCursorRects(for: self)
                return event
            }
            // An AppKit slider or a recently resigned pixel field can own focus instead of
            // FrameView. Never take text commands or the sheet's own Return and Escape.
            guard window.attachedSheet == nil, !(window.firstResponder is NSText),
                  let model = self.model, let frame = self.targetFrame, !model.isSheetShown,
                  model.isCropTabShown, model.shownFrame?.url == frame.url,
                  event.modifierFlags.isDisjoint(with: [.command, .control, .option]) else { return event }
            switch event.charactersIgnoringModifiers?.lowercased() {
            case "\u{1b}": return CropKeys.handleEscape(for: frame, model: model) ? nil : event
            case "\r", "\u{3}": return CropKeys.handleReturn(for: frame, model: model) ? nil : event
            case String(CropKeys.toggleCrop.key): model.exitCropTab(for: frame)
            case String(CropKeys.cycleGrid.key): self.editor.cycleGrid()
            case String(CropKeys.swapOrientation.key) where !self.editor.isDragging:
                model.swapCropOrientation(for: frame)
            default: return event
            }
            return nil
        }
    }

    private func removeEventMonitor() {
        if let eventMonitor { NSEvent.removeMonitor(eventMonitor) }
        eventMonitor = nil
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        guard !NSEvent.modifierFlags.contains(.command), let geometry = geometry?(), let model, let frame = targetFrame,
              model.isCropTabShown, model.shownFrame?.url == frame.url, model.canAdjust(frame) else { return }
        let settings = model.geometrySettings(for: frame)
        let radius = CropInteraction.handleHitRadius
        switch editor.activeTool {
        case .crop:
            let band = CropInteraction.outerRotateBand
            addCursor(geometry.picture.insetBy(dx: -band, dy: -band), Self.rotateCursor)
            addCropCursors(CropInteraction.cropRectInArea(settings.crop, picture: geometry.picture))
        case .quad:
            if case .quad(let quad) = settings.warpMode {
                for corner in quad.corners { addHandleCursor(corner, geometry: geometry, cursor: .openHand) }
            } else {
                let band = CropInteraction.outerRotateBand
                addCursor(geometry.picture.insetBy(dx: -band, dy: -band), Self.rotateCursor)
                addCropCursors(CropInteraction.cropRectInArea(settings.crop, picture: geometry.picture))
            }
        case .level, .guided:
            addCursor(geometry.picture.insetBy(dx: -radius, dy: -radius), .crosshair)
            if editor.activeTool == .guided {
                let size = model.cropSourceSize(for: frame, nativeLongSide: nativeLongSide)
                let resolved = try? ResolvedGeometry(settings, sourceWidth: size.width, sourceHeight: size.height, applyCrop: false)
                for guide in currentGuides(in: settings) {
                    if let start = CropInteraction.displayGuidePoint(guide.start, resolved: resolved) {
                        addHandleCursor(start, geometry: geometry, cursor: .openHand)
                    }
                    if let end = CropInteraction.displayGuidePoint(guide.end, resolved: resolved) {
                        addHandleCursor(end, geometry: geometry, cursor: .openHand)
                    }
                }
            }
        }
    }

    private static let rotateCursor: NSCursor = {
        let size = CGSize(width: 24, height: 24)
        let image = NSImage(size: size, flipped: false) { _ in
            let path = NSBezierPath()
            path.appendArc(withCenter: NSPoint(x: 12, y: 10), radius: 8, startAngle: 180, endAngle: 0, clockwise: true)
            for x in [CGFloat(4), 20] {
                path.move(to: CGPoint(x: x - 3, y: 12))
                path.line(to: CGPoint(x: x, y: 8))
                path.line(to: CGPoint(x: x + 3, y: 12))
            }
            path.lineCapStyle = .round
            path.lineJoinStyle = .round
            NSColor.black.setStroke()
            path.lineWidth = 3.5
            path.stroke()
            NSColor.white.setStroke()
            path.lineWidth = 1.7
            path.stroke()
            return true
        }
        return NSCursor(image: image, hotSpot: NSPoint(x: 12, y: 12))
    }()

    private func addCropCursors(_ crop: CGRect) {
        let edge = CropInteraction.edgeThickness(in: crop)
        addCursor(crop.insetBy(dx: edge, dy: edge), drag == nil ? .openHand : .closedHand)
        addCursor(CGRect(x: crop.minX, y: crop.minY - edge, width: crop.width, height: 2 * edge), .frameResize(position: .top, directions: .all))
        addCursor(CGRect(x: crop.minX, y: crop.maxY - edge, width: crop.width, height: 2 * edge), .frameResize(position: .bottom, directions: .all))
        addCursor(CGRect(x: crop.minX - edge, y: crop.minY, width: 2 * edge, height: crop.height), .frameResize(position: .left, directions: .all))
        addCursor(CGRect(x: crop.maxX - edge, y: crop.minY, width: 2 * edge, height: crop.height), .frameResize(position: .right, directions: .all))

        let corners: [(CGPoint, NSCursor.FrameResizePosition)] = [
            (CGPoint(x: crop.minX, y: crop.minY), .topLeft), (CGPoint(x: crop.maxX, y: crop.minY), .topRight),
            (CGPoint(x: crop.maxX, y: crop.maxY), .bottomRight), (CGPoint(x: crop.minX, y: crop.maxY), .bottomLeft),
        ]
        for (point, position) in corners {
            addCursor(handleRect(at: point, radius: CropInteraction.cornerRadius(in: crop)), .frameResize(position: position, directions: .all))
        }
    }

    private func addHandleCursor(_ point: MaskPoint, geometry: FrameGeometry, cursor: NSCursor) {
        let center = geometry.point(forNormalized: CGPoint(x: CGFloat(point.x), y: CGFloat(point.y)))
        addCursor(handleRect(at: center), cursor)
    }

    private func handleRect(at center: CGPoint, radius: CGFloat = CropInteraction.handleHitRadius) -> CGRect {
        CGRect(x: center.x - radius, y: center.y - radius, width: 2 * radius, height: 2 * radius)
    }

    private func addCursor(_ rect: CGRect, _ cursor: NSCursor) {
        guard !rect.isNull, !rect.isEmpty else { return }
        let visible = rect.intersection(bounds)
        if !visible.isNull, !visible.isEmpty { addCursorRect(visible, cursor: cursor) }
    }
}

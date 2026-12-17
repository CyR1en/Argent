import AppKit
import ArgentCore
import ArgentRoll
import SwiftUI

struct FrameZoom: Equatable {
    private enum Mode: Equatable {
        case fit
        case zoom
        case actualSize
        case pinching(minimum: CGFloat)
    }

    private var mode: Mode = .fit
    private var pendingSmartAnchor: CGPoint?
    var scale: CGFloat = 1
    var offset: CGSize = .zero
    var renderedScale: CGFloat = 1
    private(set) var isRenderedFitted = true

    init() {}

    var isFitted: Bool { mode == .fit }
    var isZoomed: Bool { scale > 1 }

    struct Room: Equatable {
        var area: CGSize
        var fitted: CGSize
        var fitPixels: Int
        var fullPixels: Int
        var displayScale: CGFloat
        var fullPixelsKnown = true

        var actualScale: CGFloat { CGFloat(max(1, fullPixels)) / CGFloat(max(1, fitPixels)) }
        var minimumScale: CGFloat { min(1, actualScale) }
        var maximumScale: CGFloat { max(1, 4 * actualScale) }
    }

    enum Step: Equatable { case zoomIn, zoomOut, actualSize, fit }

    static let pinchFloor: CGFloat = 0.8

    static func fullSize(of url: URL) -> ARWLayout.Size? {
        guard let layout = try? ARWLayout.read(from: MergeDocument.baseURL(of: url)) else { return nil }
        if let picture = BodyProfile.named(layout.model)?.mode(for: layout)?.filled(for: layout, longSide: .max) {
            return .init(width: picture.width, height: picture.height)
        }
        return layout.cropSize
    }

    static func outputFullPixels(nativeLongSide: Int, frame: Frame, geometry: GeometrySettings, showingUncropped: Bool = false) -> Int {
        FrameAspect.outputLongSide(nativeLongSide: nativeLongSide, frame: frame, geometry: geometry, showingUncropped: showingUncropped)
    }

    func pixels(in room: Room) -> Int {
        max(1, Int((CGFloat(room.fitPixels) * renderedScale).rounded()))
    }

    func zoomed(to scale: CGFloat, around anchor: CGPoint, in room: Room, floor: CGFloat? = nil) -> FrameZoom {
        var zoom = self
        zoom.pendingSmartAnchor = nil
        let minimum: CGFloat
        if let floor {
            if case .pinching(let startingMinimum) = mode { minimum = startingMinimum }
            else { minimum = min(room.minimumScale, self.scale) }
            zoom.mode = .pinching(minimum: minimum)
            zoom.scale = min(max(scale, minimum * floor), room.maximumScale)
        } else {
            zoom.mode = .zoom
            zoom.scale = min(max(scale, room.minimumScale), room.maximumScale)
        }
        let ratio = zoom.scale / self.scale
        let x = anchor.x - room.area.width / 2, y = anchor.y - room.area.height / 2
        zoom.offset = CGSize(width: x - (x - offset.width) * ratio, height: y - (y - offset.height) * ratio)
        return zoom.clamped(in: room)
    }

    func panned(by delta: CGSize, in room: Room) -> FrameZoom {
        var zoom = self
        zoom.offset = CGSize(width: offset.width + delta.width, height: offset.height + delta.height)
        return zoom.clamped(in: room)
    }

    func clamped(in room: Room) -> FrameZoom {
        func clamp(_ offset: CGFloat, _ fitted: CGFloat, _ area: CGFloat) -> CGFloat {
            let reach = max(0, (fitted * scale - area) / 2)
            return min(max(offset, -reach), reach)
        }
        var zoom = self
        zoom.offset = CGSize(width: clamp(offset.width, room.fitted.width, room.area.width),
                             height: clamp(offset.height, room.fitted.height, room.area.height))
        return zoom
    }

    func settled(in room: Room) -> FrameZoom {
        if isFitted { return FrameZoom() }
        var zoom = self
        var minimum = 1 / CGFloat(max(1, room.fitPixels))
        if case .pinching(let startingMinimum) = mode {
            if startingMinimum == 1, scale <= 1 { return FrameZoom() }
            minimum = max(minimum, startingMinimum)
        }
        zoom.mode = .zoom
        zoom.isRenderedFitted = false
        zoom.scale = mode == .actualSize ? room.actualScale : min(max(scale, minimum), room.maximumScale)
        zoom.renderedScale = min(zoom.scale, room.actualScale)
        zoom.renderedScale = CGFloat(zoom.pixels(in: room)) / CGFloat(room.fitPixels)
        if zoom.scale <= room.actualScale { zoom.scale = zoom.renderedScale }
        if zoom.scale == room.actualScale { zoom.mode = .actualSize }
        zoom = zoom.clamped(in: room)
        func whole(_ value: CGFloat) -> CGFloat { (value * room.displayScale).rounded(.towardZero) / room.displayScale }
        zoom.offset = CGSize(width: whole(zoom.offset.width), height: whole(zoom.offset.height))
        return zoom
    }

    func reframed(from previous: Room, to room: Room) -> FrameZoom {
        if previous == room { return self }
        if isFitted { return FrameZoom() }
        var zoom = self
        let fitRatio = CGFloat(previous.fitPixels) / CGFloat(room.fitPixels)
        zoom.scale = mode == .actualSize ? room.actualScale : scale * fitRatio
        let oldWidth = previous.fitted.width * scale, oldHeight = previous.fitted.height * scale
        zoom.offset = CGSize(width: oldWidth > 0 ? offset.width * (room.fitted.width * zoom.scale / oldWidth) : 0,
                             height: oldHeight > 0 ? offset.height * (room.fitted.height * zoom.scale / oldHeight) : 0)
        if let anchor = pendingSmartAnchor, room.fullPixelsKnown {
            let x = anchor.x - previous.area.width / 2, y = anchor.y - previous.area.height / 2
            zoom.offset = CGSize(width: anchor.x - room.area.width / 2 - (x - offset.width) * (room.fitted.width * zoom.scale / oldWidth),
                                 height: anchor.y - room.area.height / 2 - (y - offset.height) * (room.fitted.height * zoom.scale / oldHeight))
            zoom.pendingSmartAnchor = nil
        }
        if case .pinching(let minimum) = mode {
            zoom.mode = .pinching(minimum: min(minimum * fitRatio, room.minimumScale))
            zoom.renderedScale = renderedScale * fitRatio
            if zoom.scale > room.maximumScale {
                let ratio = room.maximumScale / zoom.scale
                zoom.scale = room.maximumScale
                zoom.offset = CGSize(width: zoom.offset.width * ratio, height: zoom.offset.height * ratio)
            }
            return zoom.clamped(in: room)
        }
        return zoom.settled(in: room)
    }

    static func levels(in room: Room) -> [CGFloat] {
        let native = [0.125, 0.25, 0.5, 1, 2, 4].map { $0 * room.actualScale }
            .filter { $0 >= room.minimumScale && $0 <= room.maximumScale }
        return Array(Set([CGFloat(1)] + native)).sorted()
    }

    func stepped(_ step: Step, in room: Room) -> FrameZoom {
        let target: CGFloat
        switch step {
        case .fit: return FrameZoom()
        case .actualSize: target = room.actualScale
        case .zoomIn: target = Self.levels(in: room).first { $0 > scale * 1.01 } ?? room.maximumScale
        case .zoomOut:
            guard let smaller = Self.levels(in: room).last(where: { $0 < scale / 1.01 }) else { return self }
            target = smaller
        }
        if target == 1, step != .actualSize { return FrameZoom() }
        let middle = CGPoint(x: room.area.width / 2, y: room.area.height / 2)
        var zoom = zoomed(to: target, around: middle, in: room)
        if target == room.actualScale { zoom.mode = .actualSize }
        return zoom.settled(in: room)
    }

    func toggled(around anchor: CGPoint, in room: Room) -> FrameZoom {
        if !isFitted { return FrameZoom() }
        let target = room.fullPixelsKnown && room.actualScale == 1 ? 2 : room.actualScale
        var zoom = zoomed(to: target, around: anchor, in: room)
        if target == room.actualScale { zoom.mode = .actualSize }
        if !room.fullPixelsKnown { zoom.pendingSmartAnchor = anchor }
        return zoom.settled(in: room)
    }

    func actualSize(around anchor: CGPoint, in room: Room) -> FrameZoom {
        zoomed(to: room.actualScale, around: anchor, in: room).settled(in: room)
    }
}

extension RollModel {
    private var zoomAnimation: Animation? {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? nil : Graphite.Motion.settle
    }

    func zoomFrame(_ step: FrameZoom.Step) {
        if let stockBuilderSession {
            stockBuilderSession.zoom(step)
            return
        }
        guard let room = frameZoomRoom else { return }
        withAnimation(zoomAnimation) { frameZoom = frameZoom.stepped(step, in: room) }
    }

    func pinchFrame(by magnification: CGFloat, at anchor: CGPoint, ended: Bool) {
        guard let room = frameZoomRoom else { return }
        if magnification != 0 {
            frameZoom = frameZoom.zoomed(to: frameZoom.scale * (1 + magnification), around: anchor, in: room,
                                         floor: FrameZoom.pinchFloor)
        }
        if ended { withAnimation(zoomAnimation) { frameZoom = frameZoom.settled(in: room) } }
    }

    func smartZoomFrame(at anchor: CGPoint) {
        guard let room = frameZoomRoom else { return }
        withAnimation(zoomAnimation) { frameZoom = frameZoom.toggled(around: anchor, in: room) }
    }

    func zoomFrame(toActualSizeAt anchor: CGPoint) {
        guard let room = frameZoomRoom else { return }
        withAnimation(zoomAnimation) { frameZoom = frameZoom.actualSize(around: anchor, in: room) }
    }

    @discardableResult
    func panFrame(by delta: CGSize, ended: Bool) -> Bool {
        guard let room = frameZoomRoom, frameZoom.isZoomed else { return false }
        frameZoom = frameZoom.panned(by: delta, in: room)
        if ended { frameZoom = frameZoom.settled(in: room) }
        return true
    }
}

/// The trackpad's pinch, smart zoom and two-finger scroll over the frame view. SwiftUI offers no
/// gesture for the last two, so a view behind the frame that takes no clicks watches its window's
/// events and hands on those over it, with their locations in its own space from the top left.
struct TrackpadEvents: NSViewRepresentable {
    var magnify: (CGFloat, CGPoint, Bool) -> Void
    var smartMagnify: (CGPoint) -> Void
    var scroll: (CGSize, Bool) -> Bool

    func makeNSView(context: Context) -> EventView { EventView() }

    func updateNSView(_ view: EventView, context: Context) { view.events = self }

    final class EventView: NSView {
        var events: TrackpadEvents?
        private var monitor: Any?
        private var pinching = false
        private var scrolling = false

        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.magnify, .smartMagnify, .scrollWheel]) { [weak self] event in
                guard let self, self.handle(event) else { return event }
                return nil
            }
        }

        private func handle(_ event: NSEvent) -> Bool {
            guard let events, event.window === window, !isHiddenOrHasHiddenAncestor else { return false }
            let location = convert(event.locationInWindow, from: nil)
            let over = bounds.contains(location)
            switch event.type {
            case .magnify:
                guard over || pinching else { return false }
                let ended = event.phase.contains(.ended) || event.phase.contains(.cancelled)
                pinching = !ended
                events.magnify(event.magnification, location, ended)
                return true
            case .smartMagnify:
                guard over else { return false }
                events.smartMagnify(location)
                return true
            case .scrollWheel:
                guard over || scrolling else { return false }
                // A wheel's notches come as lines, a trackpad's movement as points.
                let step: CGFloat = event.hasPreciseScrollingDeltas ? 1 : 12
                let phases = event.phase.union(event.momentumPhase)
                let ended = phases.isEmpty || event.momentumPhase.contains(.ended) || phases.contains(.cancelled)
                    || (event.phase.contains(.ended) && event.momentumPhase.isEmpty)
                let used = events.scroll(CGSize(width: event.scrollingDeltaX * step, height: event.scrollingDeltaY * step), ended)
                scrolling = used && !ended
                return used
            default:
                return false
            }
        }
    }
}

import AppKit
import ArgentCore
import ArgentRoll
import CoreGraphics
import Observation
import os
import QuartzCore

struct MaskBrushSettings: Equatable, Sendable {
    static let sizeRange: ClosedRange<Float> = 0.2...40
    static let featherRange: ClosedRange<Float> = 0...100
    static let flowRange: ClosedRange<Float> = 1...100
    static let sizeFactor: Float = 1.25
    static let sizeStep: Float = 0.1
    static let featherStep: Float = 10
    static let standard = MaskBrushSettings(size: 6, feather: 50, flow: 100)

    var size: Float
    var feather: Float
    var flow: Float
    var erase = false
    var followEdges = false

    var radius: Float {
        min(MaskSpace.brushRadiusRange.upperBound, max(MaskSpace.brushRadiusRange.lowerBound, size / 200))
    }

    func engine(option: Bool) -> BrushSettings {
        BrushSettings(radius: radius, feather: min(1, max(0, feather / 100)), flow: min(1, max(0.01, flow / 100)), erase: erase != option,
                      followEdges: followEdges)
    }

    var profile: BrushDabProfile { BrushDabProfile(radius: radius, feather: min(1, max(0, feather / 100))) }

    private static func snappedSize(_ value: Float) -> Float {
        min(sizeRange.upperBound, max(sizeRange.lowerBound, (value / sizeStep).rounded() * sizeStep))
    }

    func larger() -> MaskBrushSettings {
        var next = self
        next.size = Self.snappedSize(max(size * Self.sizeFactor, size + Self.sizeStep))
        return next
    }

    func smaller() -> MaskBrushSettings {
        var next = self
        next.size = Self.snappedSize(min(size / Self.sizeFactor, size - Self.sizeStep))
        return next
    }

    func feathered(by steps: Int) -> MaskBrushSettings {
        var next = self
        next.feather = min(Self.featherRange.upperBound, max(Self.featherRange.lowerBound, feather + Float(steps) * Self.featherStep))
        return next
    }

    func flow(digit: Int) -> MaskBrushSettings {
        var next = self
        next.flow = digit == 0 ? 100 : Float(min(9, max(1, digit)) * 10)
        return next
    }

    static let sizeKey = "maskBrushSize", featherKey = "maskBrushFeather", flowKey = "maskBrushFlow", followEdgesKey = "maskBrushFollowEdges"

    init(size: Float, feather: Float, flow: Float, erase: Bool = false, followEdges: Bool = false) {
        self.size = size; self.feather = feather; self.flow = flow; self.erase = erase; self.followEdges = followEdges
    }

    init(defaults: UserDefaults) {
        func read(_ key: String, _ range: ClosedRange<Float>, _ standard: Float) -> Float {
            guard let value = defaults.object(forKey: key) as? NSNumber, value.floatValue.isFinite else { return standard }
            return min(range.upperBound, max(range.lowerBound, value.floatValue))
        }
        self.init(size: read(Self.sizeKey, Self.sizeRange, Self.standard.size),
                  feather: read(Self.featherKey, Self.featherRange, Self.standard.feather),
                  flow: read(Self.flowKey, Self.flowRange, Self.standard.flow),
                  followEdges: defaults.bool(forKey: Self.followEdgesKey))
    }

    func save(to defaults: UserDefaults) {
        defaults.set(size, forKey: Self.sizeKey)
        defaults.set(feather, forKey: Self.featherKey)
        defaults.set(flow, forKey: Self.flowKey)
        defaults.set(followEdges, forKey: Self.followEdgesKey)
    }
}

extension AdjustmentSliderSpec {
    static let brushSize = AdjustmentSliderSpec(title: "Size", range: MaskBrushSettings.sizeRange, step: MaskBrushSettings.sizeStep,
                                                defaultValue: MaskBrushSettings.standard.size, polarity: .unipolar, arrowStep: 0.1,
                                                smallKeyStep: 1, largeKeyStep: 5, fractionDigits: 1, group: .brush, order: 0)
    static let brushFeather = AdjustmentSliderSpec(title: "Feather", range: MaskBrushSettings.featherRange, step: 1,
                                                   defaultValue: MaskBrushSettings.standard.feather, polarity: .unipolar, arrowStep: 1,
                                                   smallKeyStep: 5, largeKeyStep: 20, group: .brush, order: 1)
    static let brushFlow = AdjustmentSliderSpec(title: "Flow", range: MaskBrushSettings.flowRange, step: 1,
                                                defaultValue: MaskBrushSettings.standard.flow, polarity: .unipolar, arrowStep: 1,
                                                smallKeyStep: 5, largeKeyStep: 20, group: .brush, order: 2)
}

protocol MaskBrushCanvasSource: AnyObject {
    func brushPicture(for frame: Frame, lens: LensSettings) -> (picture: MaskSpace, frame: MaskFrame)?
    func wantFrameDecode(_ frame: Frame, lens: LensSettings, pixels: Int)
    func brushStrokeSession(frame: Frame, lens: LensSettings, picture: MaskSpace, mask: Mask, component: Int, settings: BrushSettings,
                            constraint: StrokeSampler.Constraint) throws -> BrushStrokeSession
}

extension FilmPreviews: MaskBrushCanvasSource {}

final class MaskBrushLane: @unchecked Sendable {
    private static let log = Logger(subsystem: "camera.argent.Argent", category: "masks")
    private let queue: DispatchQueue?
    private let session: BrushStrokeSession
    private let shapes: MaskRasterStore?
    private let resolvedGeometry: ResolvedGeometry?
    private var overlay: CGContext?
    private var sourceOverlay: [UInt8] = []
    private var ticks: [Double] = []
    private var waits = (tick: 0.0, overlay: 0.0, print: 0.0)

    init(session: BrushStrokeSession, inline: Bool, shapes: MaskRasterStore? = nil, resolvedGeometry: ResolvedGeometry? = nil) {
        self.session = session
        self.shapes = shapes
        self.resolvedGeometry = resolvedGeometry.flatMap { $0.isIdentity ? nil : $0 }
        queue = inline ? nil : DispatchQueue(label: "camera.argent.brush-stroke", qos: .userInteractive)
    }

    var isInline: Bool { queue == nil }

    func async(_ body: @escaping @Sendable (MaskBrushLane) -> Void) {
        guard let queue else { return body(self) }
        queue.async { body(self) }
    }

    func sync<T>(_ body: (MaskBrushLane) throws -> T) rethrows -> T {
        guard let queue else { return try body(self) }
        return try queue.sync { try body(self) }
    }

    func mask(with stroke: BrushStroke) -> Mask { session.mask(with: stroke) }

    func add(_ point: MaskPoint) {
        let began = CACurrentMediaTime()
        defer { waits.tick += CACurrentMediaTime() - began }
        do {
            try session.add(point)
            ticks.append(session.lastTickSeconds)
        } catch {
            Self.log.error("brush tick failed: \(String(describing: error), privacy: .public)")
        }
    }

    func overlayImage(always: Bool = false) -> CGImage? {
        let began = CACurrentMediaTime()
        defer { waits.overlay += CACurrentMediaTime() - began }
        if let resolved = resolvedGeometry {
            let size = session.size
            guard size.width > 0, size.height > 0 else { return nil }
            if sourceOverlay.isEmpty {
                sourceOverlay = [UInt8](repeating: 0, count: size.width * size.height)
            }
            do {
                let changed = try sourceOverlay.withUnsafeMutableBytes { bytes in
                    try session.overlay(into: bytes.baseAddress!, bytesPerRow: size.width)
                }
                guard changed != nil || always else { return nil }
            } catch {
                Self.log.error("brush overlay failed: \(String(describing: error), privacy: .public)")
                return nil
            }
            let (outW, outH) = GeometryCoverageWarp.outputDimensions(for: resolved, maxLongSide: MaskOverlayRequest.settledLongSide)
            if overlay == nil {
                overlay = CGContext(data: nil, width: outW, height: outH, bitsPerComponent: 8, bytesPerRow: 0,
                                    space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.alphaOnly.rawValue)
            }
            guard let context = overlay, let data = context.data else { return nil }
            let warped = GeometryCoverageWarp.warp(sourceOverlay, sourceWidth: size.width, sourceHeight: size.height, resolved: resolved,
                                                   outputWidth: outW, outputHeight: outH)
            let row = context.bytesPerRow
            warped.withUnsafeBytes { source in
                for y in 0..<outH {
                    (data + y * row).copyMemory(from: source.baseAddress! + y * outW, byteCount: outW)
                }
            }
            return context.makeImage()
        }
        if overlay == nil {
            overlay = CGContext(data: nil, width: session.size.width, height: session.size.height, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.alphaOnly.rawValue)
        }
        guard let context = overlay, let data = context.data else { return nil }
        do {
            guard try session.overlay(into: data, bytesPerRow: context.bytesPerRow) != nil || always else { return nil }
        } catch {
            Self.log.error("brush overlay failed: \(String(describing: error), privacy: .public)")
            return nil
        }
        return context.makeImage()
    }

    func snapshot() -> Mask? {
        let began = CACurrentMediaTime()
        defer { waits.print += CACurrentMediaTime() - began }
        do { return try session.printSnapshot() } catch {
            Self.log.error("brush snapshot failed: \(String(describing: error), privacy: .public)")
            return nil
        }
    }

    func end() throws -> (stroke: BrushStroke?, image: CGImage?) {
        guard let stroke = try session.end() else { return (nil, nil) }
        if let measured = session.measurement {
            guard let shapes else { throw MaskRasterStore.Failure.unwritable("no library to keep it in") }
            try shapes.store(measured.raster)
        }
        return (stroke, overlayImage(always: true))
    }

    var measureSeconds: (whole: Double, refinement: Double) { (session.measureSeconds, session.measurement?.build.gpuSeconds ?? 0) }

    func cancel() { session.cancel() }

    var report: (ticks: [Double], waits: (tick: Double, overlay: Double, print: Double)) { (ticks, waits) }
}

@MainActor @Observable
final class MaskBrush {
    private static let log = Logger(subsystem: "camera.argent.Argent", category: "masks")

    final class Stroke {
        let frame: Frame
        let target: MaskEditor.Selection
        let component: Int
        let erase: Bool
        let made: Bool
        let selectionBefore: MaskEditor.Selection?
        let picture: MaskSpace
        let settings: BrushSettings
        var lane: MaskBrushLane?
        var heldShift: (point: CGPoint, at: MaskPoint, from: MaskPoint)?
        var lastPublish: CFTimeInterval = -.infinity
        var lastFlush: CFTimeInterval = -.infinity
        var unpublished = false
        var unflushed = false
        var overlayInFlight = false
        var printInFlight = false
        var eventTimes: [TimeInterval] = []
        var landing: Double = 0
        var publishes = 0
        var flushes = 0
        var flushTimes: [CFTimeInterval] = []
        var printLags: [Double] = []
        var pressShape: Double = 0
        var pressSession: Double = 0

        init(frame: Frame, target: MaskEditor.Selection, erase: Bool, made: Bool, selectionBefore: MaskEditor.Selection?,
             picture: MaskSpace, settings: BrushSettings) {
            self.frame = frame; self.target = target; component = target.component ?? 0; self.erase = erase; self.made = made
            self.selectionBefore = selectionBefore; self.picture = picture; self.settings = settings
        }
    }

    static let shiftDragThreshold: CGFloat = MaskHandleModel.dragThreshold

    var settings: MaskBrushSettings {
        didSet {
            guard settings != oldValue else { return }
            settings.save(to: defaults)
            editor?.canvas?.brushChanged()
        }
    }
    var target: MaskEditor.Selection?
    private(set) var stroke: Stroke?
    @ObservationIgnored private(set) var lastReport = "no stroke"
    @ObservationIgnored private(set) var lastRefusal: String?
    @ObservationIgnored private(set) var counts = (ended: 0, cancelled: 0, refused: 0)

    @ObservationIgnored weak var editor: MaskEditor?
    @ObservationIgnored var source: (any MaskBrushCanvasSource)?
    @ObservationIgnored var clock: () -> CFTimeInterval = CACurrentMediaTime
    @ObservationIgnored var runsInline = false
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var followUp: Task<Void, Never>?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        settings = MaskBrushSettings(defaults: defaults)
    }

    var isPainting: Bool { stroke != nil }

    struct Making: Equatable {
        var target: MaskEditor.Selection
        var before: MaskEditor.Selection?
        var frame: URL
    }

    private(set) var making: Making?

    func shown(_ mask: Mask) -> Mask {
        guard let making, making.target.mask == mask.id, let index = making.target.component, index > 0,
              mask.components.indices.contains(index) else { return mask }
        var held = mask
        held.components.remove(at: index)
        return held
    }

    func target(on frame: Frame, model: RollModel) -> MaskEditor.Selection? {
        guard let target, let mask = model.mask(target.mask, for: frame), let index = target.component,
              mask.components.indices.contains(index), case .brush = mask.components[index].shape else { return nil }
        return target
    }

    fileprivate func selectedBrush(matching operation: MaskOperation?, model: RollModel, frame: Frame) -> MaskEditor.Selection? {
        guard let operation, let selection = editor?.selection, selection != making?.target, let index = selection.component,
              let component = model.mask(selection.mask, for: frame)?.components[safe: index],
              case .brush = component.shape, component.operation == operation || index == 0 && operation == .add else { return nil }
        return selection
    }

    func press(_ event: MaskCanvasEvent) {
        lastRefusal = nil
        guard let editor, let model = editor.model, let frame = model.shownFrame, let geometry = editor.canvas?.geometry?(),
              !model.masksStandDown(frame) else { return refuse("the masks stand down") }
        guard let films = source ?? model.films, let held = films.brushPicture(for: frame, lens: editor.pictureLens(on: frame)?.settings ?? model.lensSettings(for: frame)) else {
            let cropGeometry = model.geometrySettings(for: frame)
            if let renderPixels = model.frameLayout?.pixels(frame, geometry: cropGeometry) ?? Self.pixels(of: geometry) {
                let pixels = FilmPreviews.frameDecodeSide(forPixels: renderPixels, frame: frame, geometry: cropGeometry, cropped: true)
                (source ?? model.films)?.wantFrameDecode(frame, lens: editor.pictureLens(on: frame)?.settings ?? model.lensSettings(for: frame), pixels: pixels)
            }
            return refuse("the frame's picture is not ready")
        }
        let point = geometry.maskPoint(event.point)
        let pressed = CACurrentMediaTime()
        let option = event.modifiers.contains(.option), engine = settings.engine(option: option)
        let made: Bool, target: MaskEditor.Selection
        let selectionBefore = editor.selection
        if let existing = self.target(on: frame, model: model) {
            model.beginManualGesture(for: frame)
            model.moveMaskToPicture(existing.mask, for: frame)
            guard let shape = model.mask(existing.mask, for: frame)?.components[existing.component ?? 0].shape,
                  editor.lens(on: frame)?.toPicture(shape) == nil else {
                model.cancelManualGesture(for: frame)
                return refuse("this brush’s measured shapes cannot be read")
            }
            target = existing
            made = false
        } else {
            let shape = MaskShape.brush(BrushPaint(frame: held.frame))
            guard let drawn = model.beginDrawnShape(shape, tool: .brush, operation: editor.pendingOperation, for: frame) else {
                return refuse("the frame cannot take this mask")
            }
            target = MaskEditor.Selection(mask: drawn.mask, component: drawn.component ?? 0)
            editor.selection = drawn
            made = true
        }
        let stroke = Stroke(frame: frame, target: target, erase: engine.erase, made: made, selectionBefore: selectionBefore,
                            picture: held.picture, settings: engine)
        stroke.pressShape = CACurrentMediaTime() - pressed
        stroke.eventTimes.append(event.time)
        let last = lastPoint(of: target, on: frame, model: model)
        if made { making = Making(target: target, before: selectionBefore, frame: frame.url) }
        if event.modifiers.contains(.shift), let last {
            stroke.heldShift = (event.point, point, last)
            self.stroke = stroke
            self.target = target
            return
        }
        let starting = CACurrentMediaTime()
        guard start(stroke, constraint: event.modifiers.contains(.shift) ? .axis : .none, model: model) else { return }
        stroke.pressSession = CACurrentMediaTime() - starting
        self.target = target
        self.stroke = stroke
        add(point, to: stroke)
    }

    fileprivate static func pixels(of geometry: FrameGeometry) -> Int? {
        geometry.longSide > 0 ? Int(geometry.longSide * geometry.displayScale) : nil
    }

    func drag(_ event: MaskCanvasEvent) {
        guard let stroke, let editor, let model = editor.model, let geometry = editor.canvas?.geometry?() else { return }
        stroke.eventTimes.append(event.time)
        guard !model.masksStandDown(stroke.frame) else { return }
        if let held = stroke.heldShift {
            guard hypot(event.point.x - held.point.x, event.point.y - held.point.y) >= Self.shiftDragThreshold else { return }
            stroke.heldShift = nil
            guard start(stroke, constraint: .axis, model: model) else { return }
            add(held.at, to: stroke)
        }
        add(geometry.maskPoint(event.point), to: stroke)
    }

    func release(_ event: MaskCanvasEvent) {
        guard let stroke else { return }
        if let held = stroke.heldShift, let model = editor?.model {
            stroke.heldShift = nil
            stroke.eventTimes.append(event.time)
            guard start(stroke, constraint: .line(from: held.from), model: model) else { return }
            add(held.at, to: stroke)
        } else {
            drag(event)
        }
        finish()
    }

    private func start(_ stroke: Stroke, constraint: StrokeSampler.Constraint, model: RollModel) -> Bool {
        guard let films = source ?? model.films, let mask = model.mask(stroke.target.mask, for: stroke.frame) else {
            abandon(stroke, why: "the mask has gone")
            return false
        }
        do {
            let session = try films.brushStrokeSession(frame: stroke.frame, lens: editor?.pictureLens(on: stroke.frame)?.settings ?? model.lensSettings(for: stroke.frame), picture: stroke.picture, mask: mask, component: stroke.component,
                                                       settings: stroke.settings, constraint: constraint)
            stroke.lane = MaskBrushLane(session: session, inline: runsInline, shapes: model.maskSeedStore,
                                       resolvedGeometry: editor?.canvas?.geometry?().resolvedGeometry)
            return true
        } catch {
            abandon(stroke, why: "\(error)")
            return false
        }
    }

    private func add(_ point: MaskPoint, to stroke: Stroke) {
        guard let lane = stroke.lane else { return }
        lane.async { $0.add(point) }
        stroke.unpublished = true
        stroke.unflushed = true
        keepUp()
    }

    nonisolated private static func onMain(_ inline: Bool, _ body: @escaping @MainActor @Sendable () -> Void) {
        if inline {
            MainActor.assumeIsolated(body)
        } else {
            DispatchQueue.main.async { MainActor.assumeIsolated(body) }
        }
    }

    private func keepUp() {
        guard let stroke, let editor else { return }
        let now = clock()
        let publishInterval = MaskOverlayStore.publishInterval(refreshesPerSecond: editor.overlay.refreshesPerSecond)
        let flushInterval = MaskEditor.flushInterval
        if stroke.unpublished, !stroke.overlayInFlight, now - stroke.lastPublish >= publishInterval { publish(stroke) }
        if stroke.unflushed, !stroke.printInFlight, now - stroke.lastFlush >= flushInterval { flush(stroke) }
        let overlayWaits = stroke.unpublished && !stroke.overlayInFlight, printWaits = stroke.unflushed && !stroke.printInFlight
        guard followUp == nil, overlayWaits || printWaits else { return }
        let wait = min(overlayWaits ? stroke.lastPublish + publishInterval - now : .infinity,
                       printWaits ? stroke.lastFlush + flushInterval - now : .infinity)
        followUp = Task { [weak self] in
            try? await Task.sleep(for: .seconds(max(0, wait)))
            guard let self, !Task.isCancelled else { return }
            self.followUp = nil
            self.keepUp()
        }
    }

    private func publish(_ stroke: Stroke) {
        guard let lane = stroke.lane else { return }
        stroke.unpublished = false
        stroke.lastPublish = clock()
        stroke.overlayInFlight = true
        let inline = lane.isInline
        lane.async { [weak self] lane in
            let image = lane.overlayImage()
            Self.onMain(inline) { self?.published(image, from: lane) }
        }
    }

    private func published(_ image: CGImage?, from lane: MaskBrushLane) {
        guard let stroke, stroke.lane === lane else { return }
        stroke.overlayInFlight = false
        if let image, let editor {
            stroke.publishes += 1
            editor.overlay.showLive(image)
        }
        keepUp()
    }

    private func flush(_ stroke: Stroke) {
        guard let lane = stroke.lane else { return }
        stroke.unflushed = false
        stroke.lastFlush = clock()
        stroke.printInFlight = true
        let inline = lane.isInline
        lane.async { [weak self] lane in
            let mask = lane.snapshot()
            Self.onMain(inline) { self?.snapshotted(mask, from: lane) }
        }
    }

    private func snapshotted(_ mask: Mask?, from lane: MaskBrushLane) {
        guard let stroke, stroke.lane === lane else { return }
        stroke.printInFlight = false
        if let mask, let editor {
            stroke.flushes += 1
            stroke.flushTimes.append(clock())
            editor.print(MaskEditor.Printed(frame: stroke.frame.url, mask: mask.id, component: stroke.component,
                                            shape: mask.components[stroke.component].shape))
        }
        keepUp()
    }

    func filmShown(renderedIn seconds: CFTimeInterval) {
        guard let stroke else { return }
        let now = clock(), requested = now - seconds
        if let flushed = stroke.flushTimes.last(where: { $0 <= requested }) { stroke.printLags.append(now - flushed) }
    }

    func finish() {
        guard let stroke, let editor, let model = editor.model else { return }
        followUp?.cancel()
        followUp = nil
        guard let lane = stroke.lane else {
            return abandon(stroke, why: nil)
        }
        let landing = CACurrentMediaTime()
        let ended: (stroke: BrushStroke?, image: CGImage?)
        do { ended = try lane.sync { try $0.end() } } catch {
            Self.log.error("brush end failed: \(String(describing: error), privacy: .public)")
            return abandon(stroke, why: "\(error)")
        }
        stroke.landing = CACurrentMediaTime() - landing
        guard let painted = ended.stroke else { return abandon(stroke, why: nil) }
        let finalImage = ended.image
        if let finalImage { editor.overlay.showLive(finalImage) }
        self.stroke = nil
        making = nil
        let mask = lane.mask(with: painted)
        model.setComponentShape(mask.components[stroke.component].shape, of: stroke.target.mask, component: stroke.component, for: stroke.frame)
        editor.print(nil)
        model.endManualGesture(for: stroke.frame, actionName: stroke.erase ? "Erase from Mask" : "Paint Mask")
        counts.ended += 1
        report(stroke, lane: lane, painted: painted)
        let components = model.mask(stroke.target.mask, for: stroke.frame)?.components
        let request = components.flatMap { components in
            (editor.canvas?.geometry?()).map { geometry in
                let overlayGeometry = geometry.resolvedGeometry == nil ? GeometrySettings.identity : model.geometrySettings(for: stroke.frame)
                return MaskOverlayRequest(components: components, picture: geometry.picture.size,
                                          longSide: MaskOverlayRequest.settledLongSide, frame: stroke.frame,
                                          lens: editor.pictureLens(on: stroke.frame), geometry: overlayGeometry,
                                          sourcePortrait: stroke.frame.info.isPortrait)
            }
        }
        editor.overlay.endLive(keeping: finalImage, for: request)
        editor.didPaint()
    }

    func cancel() {
        guard let stroke else { return }
        abandon(stroke, why: nil)
    }

    private func abandon(_ stroke: Stroke, why: String?) {
        followUp?.cancel()
        followUp = nil
        stroke.lane?.sync { $0.cancel() }
        if self.stroke === stroke { self.stroke = nil }
        if making?.target == stroke.target { making = nil }
        guard let editor else { return }
        editor.print(nil)
        editor.overlay.endLive(keeping: nil, for: nil)
        editor.model?.cancelManualGesture(for: stroke.frame)
        if stroke.made { editor.selection = stroke.selectionBefore }
        if let why {
            refuse(why)
        } else {
            counts.cancelled += 1
        }
    }

    private func refuse(_ why: String) {
        counts.refused += 1
        lastRefusal = why
        Self.log.info("brush press refused: \(why, privacy: .public)")
    }

    private func lastPoint(of target: MaskEditor.Selection, on frame: Frame, model: RollModel) -> MaskPoint? {
        guard let index = target.component, let component = model.mask(target.mask, for: frame)?.components[safe: index],
              case .brush(let paint) = component.shape else { return nil }
        return paint.strokes.last?.points.points.last
    }

    /// What the pointer gave the stroke and what it cost, in the log for every stroke, so the first strokes on the owner's trackpad
    /// say how often it reports (P0-S2: AppKit coalesces drags to one a display refresh at most).
    private func report(_ stroke: Stroke, lane: MaskBrushLane, painted: BrushStroke) {
        let times = stroke.eventTimes, lanes = lane.sync { $0.report }, tickSeconds = lanes.ticks, waits = lanes.waits
        let intervals = zip(times.dropFirst(), times).map { ($0 - $1) * 1000 }.sorted()
        func at(_ share: Double) -> Double { intervals.isEmpty ? 0 : intervals[min(intervals.count - 1, Int(Double(intervals.count) * share))] }
        let ticks = tickSeconds.sorted(), lags = stroke.printLags.sorted()
        func lag(_ share: Double) -> Double { lags.isEmpty ? 0 : lags[min(lags.count - 1, Int(Double(lags.count) * share))] * 1000 }
        let duration = (times.last ?? 0) - (times.first ?? 0)
        let measured = lane.sync { $0.measureSeconds }
        lastReport = String(format: "events %d over %.2f s (%.0f a second), interval median %.1f p95 %.1f max %.1f ms; points %d;"
                            + " tick median %.2f max %.2f ms; overlay %d, print %d, films %d lag median %.0f p95 %.0f ms;"
                            + " on its lane %.0f ms (ticks %.0f, overlay %.0f, print %.0f), the release waited %.1f ms;"
                            + " the press %.1f ms (%@ %.1f, session %.1f); %@%@",
                            times.count, duration, duration > 0 ? Double(times.count - 1) / duration : 0, at(0.5), at(0.95),
                            intervals.last ?? 0, painted.points.count, (ticks.isEmpty ? 0 : ticks[ticks.count / 2]) * 1000,
                            (ticks.last ?? 0) * 1000, stroke.publishes, stroke.flushes, lags.count, lag(0.5), lag(0.95),
                            (waits.tick + waits.overlay + waits.print) * 1000, waits.tick * 1000, waits.overlay * 1000, waits.print * 1000,
                            stroke.landing * 1000, (stroke.pressShape + stroke.pressSession) * 1000,
                            stroke.made ? "making the shape" : "the edit", stroke.pressShape * 1000, stroke.pressSession * 1000,
                            stroke.erase ? "erase" : "paint",
                            painted.followEdges ? String(format: ", following edges: measured in %.1f ms (refinement GPU %.1f)",
                                                         measured.whole * 1000, measured.refinement * 1000) : "")
        Self.log.info("brush stroke: \(self.lastReport, privacy: .public)")
    }
}

extension RollModel {
    func armBrush(adding operation: MaskOperation? = nil) {
        guard let frame = shownFrame else { return }
        let editor = maskEditor
        let wasPainting = editor.brush.isPainting
        if !wasPainting { showInspector(tab: .masks) }
        let canArm = if operation == nil {
            canAddMask(frame)
        } else if editor.brush.selectedBrush(matching: operation, model: self, frame: frame) != nil {
            canAdjust(frame)
        } else {
            canAddComponent(for: frame)
        }
        guard canArm else { return }
        editor.finishPress()
        if wasPainting { showInspector(tab: .masks) }
        editor.brush.target = editor.brush.selectedBrush(matching: operation, model: self, frame: frame)
        if operation == nil { editor.selection = nil }
        editor.arm(.brush, operation: operation)
        editor.requestPhotographFocus()
        guard let films else { return }
        if let held = films.brushPicture(for: frame, lens: maskEditor.pictureLens(on: frame)?.settings ?? lensSettings(for: frame)) {
            Task { await films.prepareBrush(picture: held.picture, followEdges: true) }
        } else {
            let cropGeometry = geometrySettings(for: frame)
            guard let renderPixels = frameLayout?.pixels(frame, geometry: cropGeometry)
                ?? (editor.canvas?.geometry?()).flatMap(MaskBrush.pixels(of:)) else { return }
            let pixels = FilmPreviews.frameDecodeSide(forPixels: renderPixels, frame: frame, geometry: cropGeometry, cropped: true)
            Task {
                await films.holdFrameDecode(frame, lens: maskEditor.pictureLens(on: frame)?.settings ?? lensSettings(for: frame), pixels: pixels)
                if let held = films.brushPicture(for: frame, lens: maskEditor.pictureLens(on: frame)?.settings ?? lensSettings(for: frame)) { await films.prepareBrush(picture: held.picture, followEdges: true) }
            }
        }
    }

    /// ] [ ⇧] ⇧[ and Flow's digits, with the brush in hand; asked of the live tool, since a key can beat the menu's refresh.
    /// On the Remove tab ] and [ are its brush's, which has a size and nothing else: the same steps, on the session's size.
    func stepBrush(_ change: (MaskBrushSettings) -> MaskBrushSettings) {
        if RemovePhotograph.frame(self) != nil {
            let stepped = change(MaskBrushSettings(size: Float(remove.brushSize), feather: 0, flow: 100)).size
            let size = (Double(stepped) * 10).rounded() / 10
            if size != remove.brushSize { remove.brushSize = size }
            return
        }
        guard maskEditor.tool == .brush else { return }
        maskEditor.brush.settings = change(maskEditor.brush.settings)
    }

    func toggleFollowEdges() {
        guard maskEditor.tool == .brush else { return }
        stepBrush { var next = $0; next.followEdges.toggle(); return next }
        if maskEditor.brush.settings.followEdges, let frame = shownFrame, let films, let held = films.brushPicture(for: frame, lens: maskEditor.pictureLens(on: frame)?.settings ?? lensSettings(for: frame)) {
            Task { await films.prepareBrush(picture: held.picture, followEdges: true) }
        }
    }

    func brushIsPending(on frame: Frame) -> Bool {
        maskEditor.tool == .brush && maskEditor.brush.target(on: frame, model: self) == nil
    }
}

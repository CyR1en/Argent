import AppKit
import ArgentCore
import ArgentRoll
import Foundation
import SwiftUI
import Testing
@testable import ArgentApp

@MainActor @Suite(.serialized) struct CropCanvasTests {
    private func sourceFrame(portrait: Bool = false) -> Frame {
        Frame(id: 0, url: URL(fileURLWithPath: "/tmp/crop-canvas/DSC1.ARW"),
              info: ARWFrameInfo(orientation: portrait ? .right : .up))
    }

    private func writeHeader(to url: URL) throws {
        func u16(_ n: Int) -> [UInt8] { [UInt8(n & 255), UInt8(n >> 8 & 255)] }
        func u32(_ n: Int) -> [UInt8] { (0..<4).map { UInt8(n >> (8 * $0) & 255) } }
        var bytes: [UInt8] = [0x49, 0x49] + u16(42) + u32(8)
        bytes += u16(1) + u16(0x8769) + u16(4) + u32(1) + u32(26) + u32(0)
        bytes += u16(1) + u16(0x8827) + u16(3) + u32(1) + u16(100) + u16(0) + u32(0)
        try Data(bytes).write(to: url, options: .atomic)
    }

    private func withRoll(_ body: (RollModel, [Frame], UndoManager) async throws -> Void) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("argent-crop-canvas-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try writeHeader(to: folder.appendingPathComponent("DSC1.ARW"))
        try writeHeader(to: folder.appendingPathComponent("DSC2.ARW"))
        let model = RollModel(bookmarks: BookmarkStore(file: folder.appendingPathComponent("bookmarks.json"), securityScoped: false),
                              stocksDirectory: folder, decisions: AutoDecisionStore(library: folder), flagStore: FlagStore(library: folder),
                              recipeLibrary: folder, previewCache: folder.appendingPathComponent("Linear Previews"), digestsFile: nil,
                              presetStore: PresetStore(folder: folder.appendingPathComponent("Presets", isDirectory: true)))
        await model.open(folder)
        if let restore = model.manualRestoreTask { await restore.value }
        let frames = try #require(model.roll?.frames)
        try #require(frames.count == 2)
        for frame in frames {
            let verified = try SourceDigests.shared.digest(of: frame.url)
            model.manualReadySources[frame.url] = verified
            model.record(FrameMeasurement(analysis: ExposureAnalysis(meanStops: 0.3, validWeight: 1), source: verified.source), for: frame)
            let pin = AutomaticBaseline(sourceSHA256: verified.sha256, stockID: "test", stockDigest: "digest",
                controls: .init(), aim: PrintAim(level: -0.5, cast: .zero), analysisVersion: ExposureAnalysis.currentVersion,
                baseRender: Recipe.Render(settings: DevelopSettings(), grain: .off))
            model.manualEdits[frame.url] = ManualEdit(adjustments: try ManualAdjustments(exposureEV: 0.3), baseline: pin)
            try #require(model.canAdjust(frame))
        }
        let undo = UndoManager()
        undo.groupsByEvent = false
        model.manualUndoManager = undo
        try await body(model, frames, undo)
    }

    private func withOpenCrop(_ model: RollModel, frame: Frame, body: () throws -> Void) rethrows {
        let defaults = UserDefaults.standard
        let storedTab = defaults.object(forKey: AdjustInspectorTab.storageKey)
        let storedShown = defaults.object(forKey: "manualInspectorShown")
        defer {
            defaults.set(storedTab, forKey: AdjustInspectorTab.storageKey)
            defaults.set(storedShown, forKey: "manualInspectorShown")
        }
        model.selection = frame.id
        model.openFrame()
        model.showInspector(tab: .crop)
        #expect(model.isCropTabShown && model.shownFrame?.url == frame.url)
        try body()
    }

    private func cropCanvas(_ model: RollModel, frame: Frame, geometry: FrameGeometry) -> CropCanvasView {
        let canvas = CropCanvasView(editor: model.cropEditor)
        canvas.frame = CGRect(origin: .zero, size: geometry.area)
        canvas.model = model
        canvas.targetFrame = frame
        canvas.geometry = { geometry }
        return canvas
    }

    private func mouse(_ type: NSEvent.EventType, on canvas: CropCanvasView, at point: CGPoint) throws -> NSEvent {
        try #require(NSEvent.mouseEvent(with: type, location: canvas.convert(point, to: nil), modifierFlags: [], timestamp: 0,
                                        windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1,
                                        pressure: type == .leftMouseUp ? 0 : 1))
    }

    @Test func layoutUsesTheCropShapeAndTheUncroppedCanvasKeepsItsOrientation() throws {
        let landscape = sourceFrame(), portrait = sourceFrame(portrait: true)
        let rotated = try GeometrySettings(orientation: .init(quarterTurns: 1))
        let landscapeRatio: CGFloat = 3.0 / 2.0, portraitRatio: CGFloat = 2.0 / 3.0
        #expect(FrameAspect.ratio(for: landscape) == landscapeRatio)
        #expect(FrameAspect.ratio(for: portrait) == portraitRatio)
        #expect(FrameAspect.ratio(for: landscape, geometry: rotated) == portraitRatio)
        #expect(FrameAspect.ratio(for: portrait, geometry: rotated) == landscapeRatio)

        let crops: [(GeometrySettings.AspectRatio, GeometrySettings.CropRect, CGFloat)] = [
            (.square, try .init(width: 0.5, height: 0.75), 1),
            (.fourByFive, try .init(width: 0.375, height: 0.703125), 4.0 / 5.0),
            (.xpan, try .init(width: 0.8125, height: 0.45), 65.0 / 24.0),
        ]
        for (lock, crop, expected) in crops {
            let settings = try GeometrySettings(crop: crop, aspectLock: lock)
            #expect(abs(FrameAspect.ratio(for: landscape, geometry: settings, showingUncropped: false) - expected) < 1e-6)
            #expect(FrameAspect.ratio(for: landscape, geometry: settings, showingUncropped: true) == landscapeRatio)
        }
        let rotatedSquare = try rotated.settingCrop(.init(width: 0.75, height: 0.5))
        #expect(FrameAspect.ratio(for: landscape, geometry: rotatedSquare) == 1)
        #expect(FrameAspect.ratio(for: landscape, geometry: rotatedSquare, showingUncropped: true) == portraitRatio)
    }

    @Test func wellsCenterPortraitLandscapeSquareAndPanoramicPictures() {
        let cases: [(aspect: CGFloat, horizontal: CGFloat, vertical: CGFloat)] = [
            (2.0 / 3.0, 50, 0), (3.0 / 2.0, 0, 0), (1, 30, 0), (65.0 / 24.0, 0, 27),
        ]
        for (aspect, horizontal, vertical) in cases {
            let insets = FrameAspect.wellInsets(aspectRatio: aspect, wellWidth: 180)
            #expect(insets.horizontal == horizontal)
            #expect(insets.vertical == vertical)
        }
    }

    @Test func actualSizeUsesTheCroppedOutputPixelsUntilTheFullCanvasIsShown() throws {
        let frame = sourceFrame()
        let settings = try GeometrySettings(crop: .init(x: 0.25, y: 0.25, width: 0.5, height: 0.5))
        let layout = FrameLayout(area: CGSize(width: 900, height: 700), displayScale: 2)
        for (uncropped, width, height) in [(false, 3000, 2000), (true, 6000, 4000)] {
            let room = layout.zoomRoom(frame, fullPixels: 6000, geometry: settings, showingUncropped: uncropped)
            let actual = FrameZoom().stepped(.actualSize, in: room)
            #expect(room.fullPixels == width)
            #expect(actual.pixels(in: room) == width)
            #expect(!actual.isFitted)
            #expect(abs(room.fitted.width * actual.scale * room.displayScale - CGFloat(width)) < 1e-6)
            #expect(abs(room.fitted.height * actual.scale * room.displayScale - CGFloat(height)) < 1e-6)
        }
    }

    @Test func theHeroMovesTheFittedPictureOntoItsThumbnail() {
        let size = CGSize(width: 780, height: 480 + Graphite.Metric.dockBand)
        let well = CGRect(x: 30, y: 44, width: 195, height: 130)
        let cases: [(aspect: CGFloat, picture: CGSize, thumbnail: CGSize)] = [
            (2.0 / 3.0, CGSize(width: 320, height: 480), CGSize(width: 260.0 / 3.0, height: 130)),
            (1, CGSize(width: 480, height: 480), CGSize(width: 130, height: 130)),
            (65.0 / 24.0, CGSize(width: 780, height: 288), CGSize(width: 195, height: 72)),
        ]
        for (aspect, picture, thumbnail) in cases {
            let move = FrameHero.move(to: well, in: size, aspectRatio: aspect)
            let mappedCenter = CGPoint(x: 390 * move.scale + move.offset.width, y: 240 * move.scale + move.offset.height)
            #expect(abs(mappedCenter.x - well.midX) < 1e-6)
            #expect(abs(mappedCenter.y - well.midY) < 1e-6)
            #expect(abs(picture.width * move.scale - thumbnail.width) < 1e-6)
            #expect(abs(picture.height * move.scale - thumbnail.height) < 1e-6)
        }
    }

    @Test func cropHitTestingPrefersCornersThenEdgesThenTheInterior() throws {
        let picture = CGRect(x: 30, y: 40, width: 400, height: 240)
        let settings = try GeometrySettings(crop: .init(x: 0.25, y: 0.25, width: 0.5, height: 0.5))
        let crop = CropInteraction.cropRectInArea(settings.crop, picture: picture)
        #expect(crop == CGRect(x: 130, y: 100, width: 200, height: 120))
        let hits: [(CGPoint, CropHandle?)] = [
            (CGPoint(x: 133, y: 104), .topLeft), (CGPoint(x: 327, y: 104), .topRight),
            (CGPoint(x: 327, y: 216), .bottomRight), (CGPoint(x: 133, y: 216), .bottomLeft),
            (CGPoint(x: 230, y: 104), .top), (CGPoint(x: 326, y: 160), .right),
            (CGPoint(x: 230, y: 216), .bottom), (CGPoint(x: 134, y: 160), .left),
            (CGPoint(x: 230, y: 160), .interior), (CGPoint(x: 230, y: 76), .rotate),
            (CGPoint(x: -50, y: 160), nil),
        ]
        for (point, handle) in hits {
            #expect(CropInteraction.hitTest(point: point, picture: picture, settings: settings, tool: .crop) == handle, "\(point)")
        }
    }

    @Test func quadAndGuideHandlesTakePrecedenceAndLevelHasNoHandles() throws {
        let picture = CGRect(x: 30, y: 40, width: 400, height: 240)
        let corners = [CGPoint(x: 30, y: 40), CGPoint(x: 430, y: 40), CGPoint(x: 430, y: 280), CGPoint(x: 30, y: 280)]
        let quad = try GeometrySettings(warpMode: .quad(CropInteraction.defaultQuad()))
        for (index, point) in corners.enumerated() {
            #expect(CropInteraction.hitTest(point: point, picture: picture, settings: quad, tool: .quad) == .quadCorner(index))
            #expect(CropInteraction.hitTest(point: point, picture: picture, settings: quad, tool: .level) == nil)
        }
        let left = try GeometrySettings.GuideLine(axis: .vertical, start: .init(x: 0, y: 0), end: .init(x: 0, y: 1))
        let right = try GeometrySettings.GuideLine(axis: .vertical, start: .init(x: 1, y: 0), end: .init(x: 1, y: 1))
        let guided = try GeometrySettings(warpMode: .guided([left, right]))
        for (index, start, end) in [(0, corners[0], corners[3]), (1, corners[1], corners[2])] {
            #expect(CropInteraction.hitTest(point: start, picture: picture, settings: guided, tool: .guided) == .guideStart(index))
            #expect(CropInteraction.hitTest(point: end, picture: picture, settings: guided, tool: .guided) == .guideEnd(index))
        }
        #expect(CropInteraction.hitTest(point: corners[0], picture: picture, settings: .identity,
                                        tool: .guided, pendingFirstGuide: left) == .guideStart(0))
        #expect(CropInteraction.hitTest(point: corners[3], picture: picture, settings: .identity,
                                        tool: .guided, pendingFirstGuide: left) == .guideEnd(0))
        #expect(CropInteraction.hitTest(point: CGPoint(x: 230, y: 160), picture: picture, settings: guided, tool: .level) == nil)
    }

    @Test func guidedHandlesAndGesturesFollowTheWarpedPhotograph() async throws {
        try await withRoll { model, frames, _ in
            let frame = frames[0]
            try withOpenCrop(model, frame: frame) {
                let left = try GeometrySettings.GuideLine(axis: .vertical, start: .init(x: 0.35, y: 0.23), end: .init(x: 0.24, y: 0.72))
                let right = try GeometrySettings.GuideLine(axis: .vertical, start: .init(x: 0.65, y: 0.23), end: .init(x: 0.76, y: 0.72))
                let initial = try GeometrySettings(warpMode: .guided([left, right]), constrainToImage: false)
                model.setGeometry(initial, for: frame)
                model.cropEditor.activeTool = .guided
                let (width, height) = FrameAspect.sourceDimensions(for: frame)
                let resolved = try ResolvedGeometry(initial, sourceWidth: width, sourceHeight: height, applyCrop: false)
                let view = FrameGeometry(area: CGSize(width: 940, height: 640),
                                         picture: CGRect(x: 20, y: 20, width: 900, height: 600), displayScale: 1)
                let canvas = cropCanvas(model, frame: frame, geometry: view)
                defer { canvas.teardown() }
                func normalized(_ point: MaskPoint) -> CGPoint { CGPoint(x: CGFloat(point.x), y: CGFloat(point.y)) }
                func matchesSource(_ stored: MaskPoint, under display: CGPoint, in warp: ResolvedGeometry) -> Bool {
                    let source = warp.outputToSource(display)
                    return abs(Double(stored.x - source.x) * Double(width)) < 0.01
                        && abs(Double(stored.y) * Double(height) - Double(source.y) * Double(width)) < 0.01
                }

                for (index, guide) in [left, right].enumerated() {
                    let start = try #require(resolved.orientedToCanvas(guide.start))
                    let end = try #require(resolved.orientedToCanvas(guide.end))
                    for (raw, projected, handle) in [(guide.start, start, CropHandle.guideStart(index)), (guide.end, end, .guideEnd(index))] {
                        let display = view.point(forNormalized: normalized(projected))
                        let stale = view.point(forNormalized: normalized(raw))
                        #expect(CropInteraction.hitTest(point: display, picture: view.picture, settings: initial,
                                                        tool: .guided, resolved: resolved) == handle)
                        if hypot(display.x - stale.x, display.y - stale.y) > CropInteraction.handleHitRadius {
                            #expect(CropInteraction.hitTest(point: stale, picture: view.picture, settings: initial,
                                                            tool: .guided, resolved: resolved) != handle)
                        }
                    }
                }
                let projectedStart = try #require(resolved.orientedToCanvas(left.start))
                #expect(abs(projectedStart.x - left.start.x) * Float(view.picture.width) > Float(CropInteraction.handleHitRadius))

                let drawStart = CGPoint(x: 0.28, y: 0.45), drawEnd = CGPoint(x: 0.72, y: 0.45)
                canvas.mouseDown(with: try mouse(.leftMouseDown, on: canvas, at: view.point(forNormalized: drawStart)))
                canvas.mouseUp(with: try mouse(.leftMouseUp, on: canvas, at: view.point(forNormalized: drawEnd)))
                let afterDraw = model.geometrySettings(for: frame)
                guard case .guided(let guides) = afterDraw.warpMode else {
                    Issue.record("Expected saved guides")
                    return
                }
                try #require(guides.count == 3)
                #expect(guides[2].axis == .horizontal)
                #expect(matchesSource(guides[2].start, under: drawStart, in: resolved))
                #expect(matchesSource(guides[2].end, under: drawEnd, in: resolved))

                let beforeDrag = try ResolvedGeometry(afterDraw, sourceWidth: width, sourceHeight: height, applyCrop: false)
                let handleStart = normalized(try #require(beforeDrag.orientedToCanvas(left.start)))
                let midway = CGPoint(x: handleStart.x + 0.025, y: handleStart.y + 0.02)
                let target = CGPoint(x: handleStart.x + 0.05, y: handleStart.y + 0.04)
                canvas.mouseDown(with: try mouse(.leftMouseDown, on: canvas, at: view.point(forNormalized: handleStart)))
                #expect(model.cropEditor.activeHandle == .guideStart(0))
                #expect(model.cropEditor.loupePoint == handleStart)
                canvas.mouseDragged(with: try mouse(.leftMouseDragged, on: canvas, at: view.point(forNormalized: midway)))
                #expect(model.geometrySettings(for: frame) != afterDraw)
                canvas.mouseUp(with: try mouse(.leftMouseUp, on: canvas, at: view.point(forNormalized: target)))
                guard case .guided(let moved) = model.geometrySettings(for: frame).warpMode else {
                    Issue.record("Expected moved guides")
                    return
                }
                #expect(matchesSource(moved[0].start, under: target, in: beforeDrag))
                #expect(moved[0].end == left.end)
            }
        }
    }

    @Test func quadCornersStayInOrientedCoordinatesAcrossDragsAndTheToolTogglesOff() async throws {
        try await withRoll { model, frames, _ in
            let frame = frames[0]
            try withOpenCrop(model, frame: frame) {
                let quad = try GeometrySettings.CornerQuad(topLeft: .init(x: 0.0625, y: 0.0625), topRight: .init(x: 0.875, y: 0.125),
                                                          bottomRight: .init(x: 0.9375, y: 0.9375), bottomLeft: .init(x: 0.125, y: 0.875))
                let initial = try GeometrySettings(crop: .init(x: 0.25, y: 0.25, width: 0.5, height: 0.5),
                                                   orientation: .init(quarterTurns: 1), warpMode: .quad(quad), constrainToImage: false)
                model.setGeometry(initial, for: frame)
                CropTransformView.activateQuad(for: frame, model: model)
                #expect(model.cropEditor.activeTool == .quad)
                let view = FrameGeometry(area: CGSize(width: 640, height: 940),
                                         picture: CGRect(x: 20, y: 20, width: 600, height: 900), displayScale: 1)
                let canvas = cropCanvas(model, frame: frame, geometry: view)
                defer { canvas.teardown() }
                let cropCorner = view.point(forNormalized: CGPoint(x: 0.25, y: 0.25))
                #expect(CropInteraction.hitTest(point: cropCorner, picture: view.picture, settings: initial, tool: .quad) == nil)
                #expect(!canvas.takesPress(at: cropCorner, command: false))

                let targets = [MaskPoint(x: 0.125, y: 0.1875), MaskPoint(x: 0.8125, y: 0.0625)]
                for (index, target) in targets.enumerated() {
                    let original = quad.corners[index]
                    let start = view.point(forNormalized: CGPoint(x: CGFloat(original.x), y: CGFloat(original.y)))
                    let end = view.point(forNormalized: CGPoint(x: CGFloat(target.x), y: CGFloat(target.y)))
                    canvas.mouseDown(with: try mouse(.leftMouseDown, on: canvas, at: start))
                    #expect(model.cropEditor.activeHandle == .quadCorner(index))
                    canvas.mouseUp(with: try mouse(.leftMouseUp, on: canvas, at: end))
                    guard case .quad(let moved) = model.geometrySettings(for: frame).warpMode else {
                        Issue.record("Expected a saved quad")
                        return
                    }
                    #expect(moved.corners[index] == target)
                    #expect(moved.topLeft == targets[0])
                }
                let edited = model.geometrySettings(for: frame)
                CropTransformView.activateQuad(for: frame, model: model)
                #expect(model.cropEditor.activeTool == .crop)
                #expect(model.geometrySettings(for: frame) == edited)
                #expect(canvas.takesPress(at: cropCorner, command: false))
            }
        }
    }

    @Test func clampedCornerAndEdgeDragsKeepTheLockedPixelAspect() throws {
        for (aspect, height) in [(4.0 / 5.0, Float(0.46875)), (1, Float(0.375))] {
            let crop = try GeometrySettings.CropRect(x: 0.25, y: 0.25, width: 0.25, height: height)
            for handle in [CropHandle.bottomRight, .right] {
                let resized = CropInteraction.resizedCrop(from: crop, handle: handle, deltaNormalized: CGSize(width: 1, height: 1),
                    aspectRatio: aspect, symmetric: false, canvasWidth: 600, canvasHeight: 400)
                #expect(resized.width > crop.width)
                #expect(abs(Double(resized.width) * 600 / (Double(resized.height) * 400) - aspect) < 1e-6)
                #expect(resized.x == crop.x)
                #expect(resized.x + resized.width <= 1 && resized.y + resized.height <= 1)
                if handle == .bottomRight {
                    #expect(resized.y == crop.y)
                    #expect(abs(resized.y + resized.height - 1) < 1e-6)
                } else {
                    #expect(abs(resized.midY - crop.midY) < 1e-6)
                    #expect(abs(resized.y) < 1e-6)
                }
            }
        }
    }

    @Test func optionDragsKeepTheCropMidpointFixed() throws {
        let crop = try GeometrySettings.CropRect(x: 0.25, y: 0.25, width: 0.25, height: 0.375)
        for handle in [CropHandle.bottomRight, .right] {
            let resized = CropInteraction.resizedCrop(from: crop, handle: handle, deltaNormalized: CGSize(width: 1, height: 1),
                aspectRatio: 1, symmetric: true, canvasWidth: 600, canvasHeight: 400)
            #expect(resized.width > crop.width)
            #expect(abs(resized.midX - crop.midX) < 1e-6)
            #expect(abs(resized.midY - crop.midY) < 1e-6)
            #expect(abs(Double(resized.width) * 600 / (Double(resized.height) * 400) - 1) < 1e-6)
        }
    }

    @Test func resizingAndPanningStopAtTheWarpedImageBoundary() throws {
        let settings = try GeometrySettings(straighten: 15, perspective: .init(vertical: -40))
        let resolved = try ResolvedGeometry(settings, sourceWidth: 600, sourceHeight: 400, applyCrop: false)
        let polygon = resolved.orientedQuadInCanvas.map { SIMD2(Double($0.x), Double($0.y)) }
        let crop = try GeometrySettings.CropRect(x: 0.375, y: 0.375, width: 0.25, height: 0.25)
        let delta = CGSize(width: -1, height: -1)
        try #require(CropInteraction.isRect(crop, insidePolygon: polygon))

        let unconstrainedResize = CropInteraction.resizedCrop(from: crop, handle: .topLeft, deltaNormalized: delta,
            aspectRatio: nil, symmetric: false, canvasWidth: 600, canvasHeight: 400)
        let resized = CropInteraction.resizedCrop(from: crop, handle: .topLeft, deltaNormalized: delta,
            aspectRatio: nil, symmetric: false, canvasWidth: 600, canvasHeight: 400, constrainPolygon: polygon)
        #expect(!CropInteraction.isRect(unconstrainedResize, insidePolygon: polygon))
        #expect(CropInteraction.isRect(resized, insidePolygon: polygon) && resized.width > crop.width)
        #expect(abs(resized.x + resized.width - (crop.x + crop.width)) < 1e-6)
        #expect(abs(resized.y + resized.height - (crop.y + crop.height)) < 1e-6)

        let unconstrainedPan = CropInteraction.pannedCrop(from: crop, deltaNormalized: delta)
        let panned = CropInteraction.pannedCrop(from: crop, deltaNormalized: delta, constrainPolygon: polygon)
        #expect(!CropInteraction.isRect(unconstrainedPan, insidePolygon: polygon))
        #expect(CropInteraction.isRect(panned, insidePolygon: polygon) && panned != crop)
        #expect(panned.width == crop.width && panned.height == crop.height)
    }

    @Test func straightenUsesClockwisePositiveAnglesAndWrapsAcrossTheLeftSide() {
        let center = CGPoint(x: 40, y: 60)
        let east = CGPoint(x: 50, y: 60), south = CGPoint(x: 40, y: 70)
        #expect(CropInteraction.straightenDelta(startPoint: east, currentPoint: south, center: center) == 90)
        #expect(CropInteraction.straightenDelta(startPoint: south, currentPoint: east, center: center) == -90)
        let belowLeft = CGPoint(x: 30, y: 61), aboveLeft = CGPoint(x: 30, y: 59)
        let crossing = Float(2 * atan(0.1) * 180 / Double.pi)
        let clockwise = CropInteraction.straightenDelta(startPoint: belowLeft, currentPoint: aboveLeft, center: center)
        let counterClockwise = CropInteraction.straightenDelta(startPoint: aboveLeft, currentPoint: belowLeft, center: center)
        #expect(abs(clockwise - crossing) < 1e-5)
        #expect(abs(counterClockwise + crossing) < 1e-5)
    }

    @Test func levelCorrectsBothHorizonsAndVerticalsThroughTheGeometrySolver() throws {
        let start = CGPoint(x: 0.25, y: 0.25)
        let magnitude = Float(atan(0.25) * 180 / Double.pi)
        let cases: [(end: CGPoint, angle: Float, isHorizontal: Bool)] = [
            (CGPoint(x: 0.625, y: 0.390625), -magnitude, true),
            (CGPoint(x: 0.3125, y: 0.625), magnitude, false),
        ]
        func sourcePoint(_ point: CGPoint) -> MaskPoint {
            MaskPoint(x: Float(point.x), y: Float(point.y * 2 / 3))
        }
        for (end, expected, isHorizontal) in cases {
            let angle = try #require(CropInteraction.levelAngle(from: start, to: end, canvasAspect: 1.5))
            let reversed = try #require(CropInteraction.levelAngle(from: end, to: start, canvasAspect: 1.5))
            #expect(abs(angle - expected) < 1e-5)
            #expect(abs(reversed - expected) < 1e-5)
            let settings = try GeometrySettings(straighten: angle)
            let resolved = try ResolvedGeometry(settings, sourceWidth: 600, sourceHeight: 400, applyCrop: false)
            let a = resolved.sourceToOutput(sourcePoint(start)), b = resolved.sourceToOutput(sourcePoint(end))
            if isHorizontal {
                #expect(abs(b.y - a.y) < 1e-6 && b.x > a.x)
            } else {
                #expect(abs(b.x - a.x) < 1e-6 && b.y > a.y)
            }
        }
        #expect(CropInteraction.levelAngle(from: start, to: start, canvasAspect: 1.5) == nil)
    }

    @Test func guideAxisUsesThePhysicalCanvasProportions() {
        let start = MaskPoint(x: 0.25, y: 0.25)
        #expect(CropInteraction.guideAxis(from: start, to: MaskPoint(x: 0.3125, y: 0.75), canvasAspect: 1.5) == .vertical)
        #expect(CropInteraction.guideAxis(from: start, to: MaskPoint(x: 0.5, y: 0.5625), canvasAspect: 1.5) == .horizontal)
    }

    @Test func typedSizesRespectTheCurrentSourceAndAreIndividualUndoSteps() async throws {
        try await withRoll { model, frames, undo in
            let frame = frames[0]
            withOpenCrop(model, frame: frame) {
                model.frameNativeSize = .init(request: model.pictureSource(for: frame), size: .init(width: 7008, height: 4672))
                model.resizeCrop(.width, to: 150, for: frame)
                #expect(model.cropEditor.validationMessage != nil && !undo.canUndo)
                let size = checkUndoAndRedo("Resize Crop", model: model, frame: frame, undo: undo) {
                    model.resizeCrop(.width, to: 5400, for: frame)
                }
                #expect(model.cropEditor.validationMessage == nil)
                let source = model.cropSourceSize(for: frame)
                #expect(CropSizing(source: source, settings: size).pixels == .init(width: 5400, height: 3600))
                let unlocked = checkUndoAndRedo("Unlock Aspect Ratio", model: model, frame: frame, undo: undo) {
                    model.toggleCropLock(for: frame)
                }
                #expect(unlocked.crop == size.crop && unlocked.aspectLock == .free)
                let free = checkUndoAndRedo("Resize Crop", model: model, frame: frame, undo: undo) {
                    model.resizeCrop(.height, to: 2222, for: frame)
                }
                #expect(CropSizing(source: source, settings: free).pixels == .init(width: 5400, height: 2222))
                let locked = checkUndoAndRedo("Lock Aspect Ratio", model: model, frame: frame, undo: undo) {
                    model.toggleCropLock(for: frame)
                }
                #expect(locked.crop == free.crop && locked.aspectLock == .custom(width: 2700, height: 1111))
                #expect(model.nativeCropSize(for: frames[1]) == nil)
                model.resizeCrop(.width, to: 4100, for: frames[1])
                #expect(model.geometrySettings(for: frames[1]) == .identity)
            }
        }
    }

    @Test func theCompactInspectorFitsBothFacesAndKeepsTheSlidersStillWhilePlacingGuides() async throws {
        try await withRoll { model, frames, undo in
            let frame = frames[0]
            try withOpenCrop(model, frame: frame) {
                model.frameNativeSize = .init(request: model.pictureSource(for: frame), size: .init(width: 7008, height: 4672))
                let host = NSHostingView(rootView: CropTransformView(frame: frame)
                    .environment(model)
                    .environment(\.isCompactAdjustInspector, true)
                    .frame(width: Graphite.Metric.adjustColumn)
                    .fixedSize(horizontal: false, vertical: true))
                let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: Graphite.Metric.adjustColumn, height: 400),
                                      styleMask: [.borderless], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                defer { window.close() }
                window.contentView?.addSubview(host)

                // The 612 pt window leaves 400 pt between the page title and the fixed actions.
                @MainActor func tracks() -> [CGRect] {
                    host.layoutSubtreeIfNeeded()
                    let size = host.fittingSize
                    #expect(size.height > 0 && size.height <= 400)
                    host.setFrameSize(size)
                    host.layoutSubtreeIfNeeded()
                    let controls = AdjustmentSliderControl.sliders(in: .crop, under: host)
                    return controls.map { $0.convert($0.bounds, to: host) }
                }
                let crop = tracks()
                #expect(crop.count == 1)
                model.cropEditor.activeTool = .level
                #expect(tracks() == crop)
                model.cropEditor.activeTool = .crop
                model.cropFace = .perspective
                let initial = tracks()
                #expect(initial.count == 6)
                model.cropEditor.activeTool = .guided
                #expect(tracks() == initial)
                model.cropEditor.pendingFirstGuide = try .init(axis: .vertical, start: .init(x: 0.2, y: 0), end: .init(x: 0.3, y: 1))
                #expect(tracks() == initial)
                model.clearWarp(for: frame)
                #expect(tracks() == initial)
                #expect(!undo.canUndo)
                undo.beginUndoGrouping()
                CropTransformView.activateQuad(for: frame, model: model)
                undo.endUndoGrouping()
                #expect(tracks() == initial)
                let enabled = AdjustmentSliderControl.sliders(in: .crop, under: host).map(\.isEnabled)
                #expect(enabled == [false, false, true, true, true, true])
            }
        }
    }

    @Test func theInspectorFollowsAnOutsideRotationBeforeTheMouseComesUp() async throws {
        try await withRoll { model, frames, undo in
            let frame = frames[0]
            try withOpenCrop(model, frame: frame) {
                let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 680),
                                      styleMask: [.titled], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                defer { window.close() }
                let host = NSHostingView(rootView: CropTransformView(frame: frame).environment(model))
                window.contentView = host
                host.layoutSubtreeIfNeeded()
                let ruler = try #require(AdjustmentSliderControl.sliders(in: .crop, under: host).first { $0.spec.isStraighten })
                #expect(ruler.settledValue == 0)
                let view = FrameGeometry(area: CGSize(width: 980, height: 680),
                                         picture: CGRect(x: 40, y: 40, width: 900, height: 600), displayScale: 2)
                let canvas = cropCanvas(model, frame: frame, geometry: view)
                defer { canvas.teardown() }
                let start = CGPoint(x: view.center.x, y: 17)
                canvas.mouseDown(with: try mouse(.leftMouseDown, on: canvas, at: start))
                for dx in [32.3, 64.6, -32.3] {
                    let point = CGPoint(x: start.x + dx, y: start.y)
                    canvas.mouseDragged(with: try mouse(.leftMouseDragged, on: canvas, at: point))
                    host.layoutSubtreeIfNeeded()
                    let angle = try #require(model.cropEditor.straightenAnglePill)
                    #expect(Float(ruler.settledValue) == angle)
                    #expect(model.manualAdjustments(for: frame).geometry == .identity && !undo.canUndo)
                }
                canvas.cancelDrag()
                host.layoutSubtreeIfNeeded()
                #expect(ruler.settledValue == 0)
            }
        }
    }

    @Test func outsideRotationAndDrawLineShareTheSameReversibleFit() async throws {
        try await withRoll { model, frames, undo in
            let frame = frames[0]
            try withOpenCrop(model, frame: frame) {
                let view = FrameGeometry(area: CGSize(width: 980, height: 680),
                                         picture: CGRect(x: 40, y: 40, width: 900, height: 600), displayScale: 2)
                let canvas = cropCanvas(model, frame: frame, geometry: view)
                defer { canvas.teardown() }
                #expect(canvas.canFinishCrop(at: view.center))
                #expect(!canvas.canFinishCrop(at: CGPoint(x: 40, y: 40)))
                let start = CGPoint(x: view.center.x, y: 17)
                canvas.mouseDown(with: try mouse(.leftMouseDown, on: canvas, at: start))
                #expect(model.cropEditor.activeHandle == .rotate)
                canvas.mouseUp(with: try mouse(.leftMouseUp, on: canvas, at: CGPoint(x: start.x + 32.3, y: start.y)))
                let turn = model.geometrySettings(for: frame)
                #expect(turn.straighten == 5.71 && turn.straightenReference == .full)
                #expect(undo.undoActionName == "Straighten")
                model.cropEditor.activeTool = .level
                #expect(!canvas.canFinishCrop(at: view.center))
                canvas.mouseDown(with: try mouse(.leftMouseDown, on: canvas, at: CGPoint(x: 100, y: 300)))
                canvas.mouseUp(with: try mouse(.leftMouseUp, on: canvas, at: CGPoint(x: 700, y: 360)))
                #expect(model.geometrySettings(for: frame) == .identity)
                #expect(model.cropEditor.activeTool == .crop && !model.cropEditor.isDragging)
                undo.undo()
                #expect(model.geometrySettings(for: frame) == turn)
                undo.undo()
                #expect(model.geometrySettings(for: frame) == .identity && !undo.canUndo)
            }
        }
    }

    @Test func cancellingAResizeReleasesTheCapturedViewportAndRestoresTheTurn() async throws {
        try await withRoll { model, frames, undo in
            let frame = frames[0]
            try withOpenCrop(model, frame: frame) {
                let turn = try GeometrySettings.identity.straightened(to: 14, sourceWidth: 6000, sourceHeight: 4000)
                let seeded = model.manualAdjustments(for: frame).settingGeometry(turn)
                model.manualEdits[frame.url]?.adjustments = seeded
                let view = FrameGeometry(area: CGSize(width: 980, height: 680),
                                         picture: CGRect(x: 40, y: 40, width: 900, height: 600), displayScale: 2)
                    .fittingCrop(turn, face: .crop)
                let canvas = cropCanvas(model, frame: frame, geometry: view)
                defer { canvas.teardown() }
                let box = CropInteraction.cropRectInArea(turn.crop, picture: view.picture)
                let start = CGPoint(x: box.maxX, y: box.midY)
                canvas.mouseDown(with: try mouse(.leftMouseDown, on: canvas, at: start))
                canvas.mouseDragged(with: try mouse(.leftMouseDragged, on: canvas, at: CGPoint(x: start.x - 200, y: start.y)))
                #expect(model.geometrySettings(for: frame).crop.width < turn.crop.width)
                #expect(model.cropEditor.heldFit == view.picture)
                canvas.cancelDrag()
                #expect(model.cropEditor.heldFit == nil && model.geometrySettings(for: frame) == turn)
                #expect(model.cropEditor.placement == nil)
                #expect(!undo.canUndo)

                canvas.mouseDown(with: try mouse(.leftMouseDown, on: canvas, at: start))
                let end = CGPoint(x: start.x - 200, y: start.y)
                canvas.mouseDragged(with: try mouse(.leftMouseDragged, on: canvas, at: end))
                let trimmed = model.geometrySettings(for: frame)
                canvas.mouseUp(with: try mouse(.leftMouseUp, on: canvas, at: end))
                let placement = try #require(model.cropEditor.placement)
                #expect(model.cropEditor.heldFit == nil)
                #expect(model.geometrySettings(for: frame) == trimmed)
                let released = view.fittingCrop(trimmed, face: .crop, placement: placement)
                #expect(abs(released.picture.width - view.picture.width) < 0.001)
                #expect(abs(released.picture.midX - view.picture.midX) < 0.001)
                #expect(abs(released.picture.midY - view.picture.midY) < 0.001)
                undo.undo()
                #expect(model.geometrySettings(for: frame) == turn && !undo.canUndo)
                #expect(view.fittingCrop(turn, face: .crop, placement: placement) == view.fittingCrop(turn, face: .crop))
                model.cropEditor.reset()
                #expect(model.cropEditor.placement == nil)
            }
        }
    }

    @Test func liveCanvasAndSliderMovesCommitTogetherAsOneUndoStep() async throws {
        try await withRoll { model, frames, undo in
            let frame = frames[0]
            let first = try GeometrySettings(crop: .init(x: 0.125, y: 0.125, width: 0.75, height: 0.75), constrainToImage: false)
            let second = try GeometrySettings(crop: .init(x: 0.25, y: 0.25, width: 0.5, height: 0.5), constrainToImage: false)
            let final = try second.settingStraighten(6).setting(.vertical, to: -12)
            let before = model.manualAdjustments(for: frame)

            model.beginCropAdjusting(for: frame)
            model.moveGeometry(first, for: frame)
            #expect(model.geometrySettings(for: frame) == first)
            model.moveGeometry(second, for: frame)
            model.moveGeometrySlider(.straighten, to: 6, for: frame, nativeLongSide: 600)
            model.moveGeometrySlider(.vertical, to: -12, for: frame, nativeLongSide: 600)
            #expect(model.geometrySettings(for: frame) == final)
            #expect(model.manualAdjustments(for: frame) == before && !undo.canUndo)
            model.endCropAdjusting(for: frame, actionName: "Crop & Transform")

            #expect(model.manualAdjustments(for: frame) == before.settingGeometry(final))
            #expect(undo.canUndo && undo.undoActionName == "Crop & Transform")
            undo.undo()
            #expect(model.manualAdjustments(for: frame) == before && !undo.canUndo)
            undo.redo()
            #expect(model.manualAdjustments(for: frame) == before.settingGeometry(final) && !undo.canRedo)
        }
    }

    @Test func cancellingALiveCropRevertsThePrintWithoutCreatingUndo() async throws {
        try await withRoll { model, frames, undo in
            let frame = frames[0]
            let before = model.manualAdjustments(for: frame)
            let live = try GeometrySettings(crop: .init(x: 0.25, y: 0.25, width: 0.5, height: 0.5))
            model.beginCropAdjusting(for: frame)
            model.moveGeometry(live, for: frame)
            #expect(model.geometrySettings(for: frame) == live)
            model.cancelCropAdjusting(for: frame)
            #expect(model.geometrySettings(for: frame) == before.geometry)
            #expect(model.manualAdjustments(for: frame) == before)
            #expect(!undo.canUndo && !undo.canRedo)
        }
    }

    private func checkUndoAndRedo(
        _ name: String, model: RollModel, frame: Frame, undo: UndoManager, change: () -> Void
    ) -> GeometrySettings {
        let before = model.manualAdjustments(for: frame)
        change()
        let after = model.manualAdjustments(for: frame)
        #expect(after.geometry != before.geometry, "\(name)")
        #expect(after == before.settingGeometry(after.geometry), "\(name)")
        #expect(undo.canUndo && undo.undoActionName == name)
        undo.undo()
        #expect(model.manualAdjustments(for: frame) == before && !undo.canUndo, "\(name)")
        undo.redo()
        #expect(model.manualAdjustments(for: frame) == after && !undo.canRedo, "\(name)")
        undo.removeAllActions()
        return after.geometry
    }

    @Test func eachQuarterTurnAndFlipIsOneUndoableChange() async throws {
        try await withRoll { model, frames, undo in
            let frame = frames[0]
            let initial = try GeometrySettings(crop: .init(x: 0.125, y: 0.25, width: 0.5, height: 0.625), straighten: 5)
            let cases: [(String, GeometrySettings.Orientation, () -> Void)] = [
                ("Rotate Right", .init(quarterTurns: 1), { model.rotateCropClockwise(for: frame) }),
                ("Rotate Left", .init(quarterTurns: 3), { model.rotateCropCounterClockwise(for: frame) }),
                ("Flip Horizontal", .init(flipHorizontal: true), { model.flipCropHorizontal(for: frame) }),
                ("Flip Vertical", .init(flipVertical: true), { model.flipCropVertical(for: frame) }),
            ]
            for (name, orientation, change) in cases {
                let seeded = model.manualAdjustments(for: frame).settingGeometry(initial)
                model.manualEdits[frame.url]?.adjustments = seeded
                let changed = checkUndoAndRedo(name, model: model, frame: frame, undo: undo, change: change)
                #expect(changed == initial.settingOrientation(orientation))
            }
        }
    }

    @Test func orientationChangesKeepAScaledAndShiftedCropInsideTheSource() async throws {
        try await withRoll { model, frames, _ in
            let frame = frames[0]
            let initial = try GeometrySettings(crop: .init(x: 0.625, y: 0.625, width: 0.125, height: 0.125), aspectLock: .free,
                                               perspective: .init(scale: 50, offsetX: 100, offsetY: 100), constrainToImage: true)
            let (width, height) = FrameAspect.sourceDimensions(for: frame)
            let sourceBottom = Float(height) / Float(width)
            let actions: [(GeometrySettings.Orientation, (Frame) -> Void)] = [
                (.init(quarterTurns: 1), model.rotateCropClockwise),
                (.init(quarterTurns: 3), model.rotateCropCounterClockwise),
                (.init(flipHorizontal: true), model.flipCropHorizontal),
                (.init(flipVertical: true), model.flipCropVertical),
            ]
            for (orientation, change) in actions {
                model.setGeometry(initial, for: frame)
                let turned = initial.settingOrientation(orientation)
                let uncroppedTurn = try ResolvedGeometry(turned, sourceWidth: width, sourceHeight: height, applyCrop: false)
                #expect(!uncroppedTurn.containsCrop(turned.crop))
                change(frame)

                let updated = model.geometrySettings(for: frame)
                #expect(updated.orientation == orientation)
                let uncropped = try ResolvedGeometry(updated, sourceWidth: width, sourceHeight: height, applyCrop: false)
                #expect(uncropped.containsCrop(updated.crop))
                let cropped = try ResolvedGeometry(updated, sourceWidth: width, sourceHeight: height, applyCrop: true)
                for corner in [CGPoint.zero, CGPoint(x: 1, y: 0), CGPoint(x: 1, y: 1), CGPoint(x: 0, y: 1)] {
                    let source = cropped.outputToSource(corner)
                    #expect((0...1).contains(source.x) && (0...sourceBottom).contains(source.y))
                }
            }
        }
    }

    @Test func lockingSwappingConstrainingAndResettingEachTakeOneUndoStep() async throws {
        try await withRoll { model, frames, undo in
            let frame = frames[0]
            let locked = checkUndoAndRedo("Aspect Ratio", model: model, frame: frame, undo: undo) {
                model.setCropAspectLock(.fourByFive, for: frame, nativeLongSide: 600)
            }
            #expect(locked.aspectLock == .fourByFive)
            #expect(abs(FrameAspect.ratio(for: frame, geometry: locked) - 0.8) < 1e-6)
            let swapped = checkUndoAndRedo("Swap Crop Orientation", model: model, frame: frame, undo: undo) {
                model.swapCropOrientation(for: frame, nativeLongSide: 600)
            }
            #expect(swapped.aspectLock == .fourByFive.swapped)
            #expect(abs(FrameAspect.ratio(for: frame, geometry: swapped) - 1.25) < 1e-6)

            // Swapping orientation from .original locks to the transposed canvas aspect rather than snapping back on drag.
            let originalSeeded = model.manualAdjustments(for: frame).settingGeometry(.identity)
            model.manualEdits[frame.url]?.adjustments = originalSeeded
            let swappedOriginal = checkUndoAndRedo("Swap Crop Orientation", model: model, frame: frame, undo: undo) {
                model.swapCropOrientation(for: frame, nativeLongSide: 600)
            }
            #expect(swappedOriginal.aspectLock == .custom(width: 2, height: 3))
            #expect(abs(FrameAspect.ratio(for: frame, geometry: swappedOriginal) - 2.0 / 3.0) < 1e-6)

            let unconstrained = try GeometrySettings(straighten: 15, constrainToImage: false)
            let seededUnconstrained = model.manualAdjustments(for: frame).settingGeometry(unconstrained)
            model.manualEdits[frame.url]?.adjustments = seededUnconstrained
            let constrained = checkUndoAndRedo("Constrain to Image", model: model, frame: frame, undo: undo) {
                model.setConstrainToImage(true, for: frame, nativeLongSide: 600)
            }
            #expect(constrained.constrainToImage && !constrained.crop.isFull && constrained.straighten == 15)
            let reset = checkUndoAndRedo("Reset Crop & Transform", model: model, frame: frame, undo: undo) {
                model.resetGeometry(for: frame)
            }
            #expect(reset == .identity)
        }
    }

    @Test func escapeCancelsTheDragThenTheToolThenLeavesCropWithoutClosingTheFrame() async throws {
        try await withRoll { model, frames, undo in
            let frame = frames[0]
            try withOpenCrop(model, frame: frame) {
                let live = try GeometrySettings(crop: .init(x: 0.25, y: 0.25, width: 0.5, height: 0.5))
                model.beginCropAdjusting(for: frame)
                model.moveGeometry(live, for: frame)
                model.cropEditor.isDragging = true
                model.cropEditor.activeHandle = .topLeft
                #expect(CropKeys.handleEscape(for: frame, model: model))
                #expect(model.geometrySettings(for: frame) == .identity && !undo.canUndo)
                #expect(!model.cropEditor.isDragging && model.cropEditor.activeHandle == nil)
                #expect(model.isCropTabShown)

                model.cropEditor.activeTool = .guided
                #expect(CropKeys.handleEscape(for: frame, model: model))
                #expect(model.cropEditor.activeTool == .crop && model.isCropTabShown)

                #expect(CropKeys.handleEscape(for: frame, model: model))
                #expect(!model.isCropTabShown && model.shownFrame?.url == frame.url)
                #expect(!CropKeys.handleEscape(for: frame, model: model))
            }
        }
    }

    @Test func returnCommitsTheGestureAndExitsCrop() async throws {
        try await withRoll { model, frames, undo in
            let frame = frames[0]
            try withOpenCrop(model, frame: frame) {
                let live = try GeometrySettings(crop: .init(x: 0.25, y: 0.25, width: 0.5, height: 0.5))
                model.beginCropAdjusting(for: frame)
                model.moveGeometry(live, for: frame)
                #expect(model.manualAdjustments(for: frame).geometry == .identity)
                #expect(CropKeys.handleReturn(for: frame, model: model))
                #expect(model.manualAdjustments(for: frame).geometry == live)
                #expect(!model.isCropTabShown && model.shownFrame?.url == frame.url)
                #expect(!CropKeys.handleReturn(for: frame, model: model))
                #expect(undo.canUndo)
                undo.undo()
                #expect(model.geometrySettings(for: frame) == .identity && !undo.canUndo)
            }
        }
    }

    @Test func switchingTabsClearsTransientCropStateAndKeepsTheGridChoice() async throws {
        try await withRoll { model, frames, _ in
            try withOpenCrop(model, frame: frames[0]) {
                let editor = model.cropEditor
                let start = MaskPoint(x: 0.25, y: 0.25), end = MaskPoint(x: 0.25, y: 0.75)
                editor.gridMode = .alignment
                editor.activeTool = .guided
                editor.isDragging = true
                editor.activeHandle = .guideEnd(0)
                editor.straightenAnglePill = 6
                editor.levelLine = (.zero, CGPoint(x: 0.5, y: 0.5))
                editor.pendingFirstGuide = try .init(axis: .vertical, start: start, end: end)
                editor.draftGuide = (start, end)
                editor.loupePoint = CGPoint(x: 0.25, y: 0.75)
                editor.validationMessage = "Test validation"
                model.adjustTab = .light
                #expect(!model.isCropTabShown)
                #expect(editor.gridMode == .alignment && editor.activeTool == .crop)
                #expect(!editor.isDragging && editor.activeHandle == nil)
                #expect(editor.straightenAnglePill == nil && editor.levelLine == nil)
                #expect(editor.pendingFirstGuide == nil && editor.draftGuide == nil)
                #expect(editor.loupePoint == nil && editor.validationMessage == nil)
            }
        }
    }

    @Test func gridCyclesThroughAllFiveOverlays() {
        let editor = CropEditor()
        #expect(editor.gridMode == .thirds)
        for mode in [CropGridMode.golden, .diagonal, .alignment, .off, .thirds] {
            editor.cycleGrid()
            #expect(editor.gridMode == mode)
        }
    }

    @Test func pasteOnlyGeometryPreservesLightAndFullPasteClearsAnAbsentCrop() async throws {
        try await withRoll { model, frames, _ in
            let source = frames[0], destination = frames[1]
            let geometry = try GeometrySettings(crop: .init(x: 0.25, y: 0.25, width: 0.5, height: 0.5), straighten: 5)
            let destinationValues = try ManualAdjustments(exposureEV: -0.5, contrast: 20)
            model.manualEdits[source.url]?.adjustments = ManualAdjustments.identity.settingGeometry(geometry)
            model.manualEdits[destination.url]?.adjustments = destinationValues
            model.copyAdjustments(from: source)
            #expect(model.adjustmentsClipboard?.parts == .geometry)
            model.pasteAdjustments(to: destination, parts: .geometry)
            let partial = try #require(await model.pasteTask?.value)
            #expect(partial.pasted == [destination.url])
            #expect(model.manualAdjustments(for: destination) == destinationValues.settingGeometry(geometry))

            // A film control makes Copy available on the source with plain Auto adjustments.
            model.manualEdits[source.url] = nil
            model.overrides[source.url] = FrameControls(halation: 50)
            model.copyAdjustments(from: source)
            #expect(model.adjustmentsClipboard?.parts == .film)
            #expect(model.adjustmentsClipboard?.adjustments.geometry == .identity)
            model.pasteAdjustments(to: destination)
            let full = try #require(await model.pasteTask?.value)
            #expect(full.pasted == [destination.url])
            #expect(model.geometrySettings(for: destination) == .identity)
            #expect(model.frameControls(destination).halation == 50)
        }
    }

    /// Crop's count is everything of Crop's the frame keeps. The aspect lock and Constrain to Image change no pixel, and until
    /// Edits they counted for nothing; but each is the frame's own, kept in its sidecar and cleared by Reset, so Edits lists them
    /// and the spine lights Crop's dot for them: the lock on the Crop line, the constraint off on a line of its own.
    @Test func editedSummaryCountsEveryGeometrySettingTheFrameKeeps() throws {
        #expect(InspectorEdits(.identity).count(in: .crop) == 0 && InspectorEdits(.identity).summary(for: .crop) == "Original")
        let intentOnly = try GeometrySettings(aspectLock: .square, constrainToImage: false)
        let untouched = InspectorEdits(ManualAdjustments.identity.settingGeometry(intentOnly))
        #expect(untouched.count(in: .crop) == 2)
        #expect(untouched.summary(for: .crop) == "2 edits")
        #expect(untouched.lines(in: .crop).map(\.item) == [.crop, .constrainToImage])

        let crop = try GeometrySettings.CropRect(x: 0.25, y: 0.25, width: 0.5, height: 0.5)
        let cropped = InspectorEdits(ManualAdjustments.identity.settingGeometry(intentOnly.settingCrop(crop)))
        #expect(cropped.count(in: .crop) == 2)
        #expect(cropped.summary(for: .crop) == "2 edits")
        #expect(cropped.lines(in: .crop).map(\.item) == [.crop, .constrainToImage])

        let geometry = try GeometrySettings(crop: crop, aspectLock: .square, orientation: .init(quarterTurns: 1),
            straighten: 5, perspective: .init(scale: 110), warpMode: .quad(CropInteraction.defaultQuad()))
        let edited = InspectorEdits(ManualAdjustments.identity.settingGeometry(geometry))
        #expect(edited.count(in: .crop) == 5 && edited.count == 5)
        #expect(edited.summary(for: .crop) == "5 edits")
    }

    @Test func quadToolFallsBackWithoutAQuadAndReconcilesOnUndoAndSliderEdits() async throws {
        // Kody R2-#2: hitTest with .quad tool on a frame whose warpMode is .sliders falls through to normal crop handles.
        let picture = CGRect(x: 30, y: 40, width: 400, height: 240)
        let cropped = try GeometrySettings(crop: .init(x: 0.25, y: 0.25, width: 0.5, height: 0.5))
        #expect(!CropInteraction.isQuadToolActive(tool: .quad, settings: cropped))
        #expect(CropInteraction.hitTest(point: CGPoint(x: 130, y: 100), picture: picture, settings: cropped, tool: .quad) == .topLeft)
        #expect(CropInteraction.hitTest(point: CGPoint(x: 230, y: 160), picture: picture, settings: cropped, tool: .quad) == .interior)

        // Devin R2-#3: undoing initial 4-Corner activation exits .quad back to .crop so the canvas stays active.
        try await withRoll { model, frames, undo in
            let frame = frames[0]
            model.selection = frame.id
            model.openFrame()
            model.isAdjustmentsShown = true
            model.adjustTab = .crop
            model.setGeometry(cropped, for: frame, actionName: "Crop")
            undo.removeAllActions()

            CropTransformView.activateQuad(for: frame, model: model)
            #expect(model.cropEditor.activeTool == .quad)
            #expect(CropInteraction.isQuadToolActive(tool: model.cropEditor.activeTool, settings: model.geometrySettings(for: frame)))

            undo.undo()
            #expect(model.geometrySettings(for: frame) == cropped)
            #expect(model.cropEditor.activeTool == .crop)
            #expect(!CropInteraction.isQuadToolActive(tool: model.cropEditor.activeTool, settings: model.geometrySettings(for: frame)))

            // Devin R2-#2: moving Straighten or Transform sliders while 4-Corner is active exits .quad so edits are immediately visible.
            CropTransformView.activateQuad(for: frame, model: model)
            #expect(model.cropEditor.activeTool == .quad)
            model.beginCropAdjusting(for: frame)
            model.moveGeometrySlider(.straighten, to: 3.5, for: frame, nativeLongSide: 600)
            #expect(model.cropEditor.activeTool == .crop)
            #expect(model.geometrySettings(for: frame).straighten == 3.5)
            model.endCropAdjusting(for: frame, actionName: "Straighten")
        }
    }

    @Test func constrainedPanAndResizeFromAnOutOfBoundsStartAllowMovingBackInButNeverFartherOut() throws {
        let settings = try GeometrySettings(perspective: .init(scale: 62.5, offsetX: 25), constrainToImage: true)
        let resolved = try ResolvedGeometry(settings, sourceWidth: 6000, sourceHeight: 4000, applyCrop: false)
        // Starts slightly past the sampling boundary (left edge flush at geometric boundary 0.3125).
        let edgeStart = try GeometrySettings.CropRect(x: 0.3125, y: 0.375, width: 0.1875, height: 0.25)
        #expect(!resolved.containsCrop(edgeStart))
        let startOverflow = resolved.cropSamplingOverflow(edgeStart)
        #expect(startOverflow > 0)

        // Panning or resizing farther left must not increase overflow.
        let pannedOut = CropInteraction.pannedCrop(from: edgeStart, deltaNormalized: CGSize(width: -0.1, height: 0),
                                                   constrainCoverage: { resolved.cropCoverage($0) })
        #expect(resolved.cropSamplingOverflow(pannedOut) <= startOverflow)
        #expect(pannedOut.x >= edgeStart.x - 1e-6)

        let resizedOut = CropInteraction.resizedCrop(from: edgeStart, handle: .left, deltaNormalized: CGSize(width: -0.1, height: 0),
                                                     aspectRatio: nil, symmetric: false, canvasWidth: 6000, canvasHeight: 4000,
                                                     constrainCoverage: { resolved.cropCoverage($0) })
        #expect(resolved.cropSamplingOverflow(resizedOut) <= startOverflow)
        #expect(resizedOut.x >= edgeStart.x - 1e-6)

        // Moving back right into full coverage is allowed cleanly.
        let pannedIn = CropInteraction.pannedCrop(from: edgeStart, deltaNormalized: CGSize(width: 0.05, height: 0),
                                                  constrainCoverage: { resolved.cropCoverage($0) })
        #expect(resolved.containsCrop(pannedIn) && pannedIn.x > edgeStart.x)

        // Devin R6: inward trim on an adjacent edge when one edge already overhangs must be allowed even though
        // the worst overhang on the overhanging edge stays unchanged; growing that overhanging edge outward stays blocked.
        let halfSettings = try GeometrySettings(perspective: .init(scale: 50), constrainToImage: true)
        let halfResolved = try ResolvedGeometry(halfSettings, sourceWidth: 6000, sourceHeight: 4000, applyCrop: false)
        let overhangLeft = try GeometrySettings.CropRect(x: 0.2408, y: 0.2503, width: 0.05, height: 0.45)
        let trimmedUp = CropInteraction.resizedCrop(from: overhangLeft, handle: .bottom, deltaNormalized: CGSize(width: 0, height: -0.2),
                                                    aspectRatio: nil, symmetric: false, canvasWidth: 6000, canvasHeight: 4000,
                                                    constrainCoverage: { halfResolved.cropCoverage($0) })
        #expect(abs(trimmedUp.height - 0.25) < 1e-5 && trimmedUp.x == overhangLeft.x && trimmedUp.y == overhangLeft.y)
        let grownDown = CropInteraction.resizedCrop(from: overhangLeft, handle: .bottom, deltaNormalized: CGSize(width: 0, height: 0.1),
                                                    aspectRatio: nil, symmetric: false, canvasWidth: 6000, canvasHeight: 4000,
                                                    constrainCoverage: { halfResolved.cropCoverage($0) })
        #expect(abs(grownDown.height - overhangLeft.height) < 1e-6)

        // Kody R6: dragging a less-clipped edge inward (resize or pan) clears that edge even when another edge is more clipped.
        let overhangTopAndLeft = try GeometrySettings.CropRect(x: 0.23, y: 0.15, width: 0.2, height: 0.3)
        let clearedLeft = CropInteraction.resizedCrop(from: overhangTopAndLeft, handle: .left, deltaNormalized: CGSize(width: 0.05, height: 0),
                                                      aspectRatio: nil, symmetric: false, canvasWidth: 6000, canvasHeight: 4000,
                                                      constrainCoverage: { halfResolved.cropCoverage($0) })
        #expect(abs(clearedLeft.x - 0.28) < 1e-5)
        #expect(halfResolved.cropCoverage(clearedLeft).sampling.sourceSides.x == 0)
        let pannedClearLeft = CropInteraction.pannedCrop(from: overhangTopAndLeft, deltaNormalized: CGSize(width: 0.05, height: 0),
                                                         constrainCoverage: { halfResolved.cropCoverage($0) })
        #expect(abs(pannedClearLeft.x - 0.28) < 1e-5)
        #expect(halfResolved.cropCoverage(pannedClearLeft).sampling.sourceSides.x == 0)
        let pushedLeft = CropInteraction.resizedCrop(from: overhangTopAndLeft, handle: .left, deltaNormalized: CGSize(width: -0.05, height: 0),
                                                     aspectRatio: nil, symmetric: false, canvasWidth: 6000, canvasHeight: 4000,
                                                     constrainCoverage: { halfResolved.cropCoverage($0) })
        #expect(abs(pushedLeft.x - overhangTopAndLeft.x) < 1e-6)

        // Devin R5/R7: edge drag on 7008×4672 stays inside the geometric boundary, keeps full coverage at 7008 and 4912,
        // and reduced preview renders keep identical crop framing/coordinates while enabling edge coverage clamping.
        let offsetSettings = try GeometrySettings(crop: .init(x: 0.4, y: 0.4, width: 0.2, height: 0.2),
                                                  perspective: .init(scale: 50, offsetX: -1.8), constrainToImage: true)
        let native7008 = try ResolvedGeometry(offsetSettings, sourceWidth: 7008, sourceHeight: 4672, applyCrop: false)
        let dragged = CropInteraction.pannedCrop(from: offsetSettings.crop, deltaNormalized: CGSize(width: -0.5, height: 0),
                                                 constrainCoverage: { native7008.cropCoverage($0) })
        #expect(dragged.x >= 0.241 - 1e-6)
        #expect(native7008.containsCrop(dragged))
        #expect((try ResolvedGeometry(offsetSettings.settingCrop(dragged), sourceWidth: 7008, sourceHeight: 4672, applyCrop: true)).resolvedSamplingOverflow == 0)
        #expect((try ResolvedGeometry(offsetSettings.settingCrop(dragged), sourceWidth: 4912, sourceHeight: 3275, applyCrop: true)).resolvedSamplingOverflow == 0)
        for (w, h) in [(4840, 3227), (2560, 1707), (1400, 933)] {
            let unsnapped = try ResolvedGeometry(offsetSettings.settingCrop(dragged), sourceWidth: w, sourceHeight: h, applyCrop: true)
            let rendered = try ResolvedGeometry(offsetSettings.settingCrop(dragged), sourceWidth: w, sourceHeight: h,
                                                applyCrop: true, clampConstrainedEdges: true)
            #expect(rendered.cropOriginX == unsnapped.cropOriginX && rendered.cropOriginY == unsnapped.cropOriginY)
            #expect(rendered.outputWidth == unsnapped.outputWidth && rendered.outputHeight == unsnapped.outputHeight)
            #expect(rendered.clampEdgeCoverage)
            let sample = CGPoint(x: 0.25, y: 0.5)
            #expect(rendered.outputToSource(sample) == unsnapped.outputToSource(sample))
        }
        // Straightened top-edge drag also enables edge clamping even when reduced decode height rounds aspect slightly.
        let tiltedSettings = try GeometrySettings(crop: .init(x: 0.4, y: 0.4, width: 0.2, height: 0.2),
                                                  straighten: 10, constrainToImage: true)
        let nativeTilted = try ResolvedGeometry(tiltedSettings, sourceWidth: 7008, sourceHeight: 4672, applyCrop: false)
        let draggedTop = CropInteraction.pannedCrop(from: tiltedSettings.crop, deltaNormalized: CGSize(width: 0, height: -0.5),
                                                    constrainCoverage: { nativeTilted.cropCoverage($0) })
        for (w, h) in [(7008, 4672), (4912, 3275), (1400, 933)] {
            let unsnapped = try ResolvedGeometry(tiltedSettings.settingCrop(draggedTop), sourceWidth: w, sourceHeight: h, applyCrop: true)
            let rendered = try ResolvedGeometry(tiltedSettings.settingCrop(draggedTop), sourceWidth: w, sourceHeight: h,
                                                applyCrop: true, clampConstrainedEdges: true)
            #expect(rendered.cropOriginX == unsnapped.cropOriginX && rendered.cropOriginY == unsnapped.cropOriginY)
            #expect(rendered.clampEdgeCoverage)
        }
    }
}

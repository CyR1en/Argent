import AppKit
import ArgentCore
import ArgentRoll
import Foundation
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

    @Test func editedSummaryCountsVisibleGeometryEdits() throws {
        let intentOnly = try GeometrySettings(aspectLock: .square, constrainToImage: false)
        let untouched = InspectorEdits(ManualAdjustments.identity.settingGeometry(intentOnly))
        #expect(untouched.count(in: .crop) == 0)
        #expect(untouched.summary(for: .crop, hasLensProfile: nil) == "Original")

        let crop = try GeometrySettings.CropRect(x: 0.25, y: 0.25, width: 0.5, height: 0.5)
        let cropped = InspectorEdits(ManualAdjustments.identity.settingGeometry(intentOnly.settingCrop(crop)))
        #expect(cropped.count(in: .crop) == 1)
        #expect(cropped.summary(for: .crop, hasLensProfile: nil) == "1 edit")

        let geometry = try GeometrySettings(crop: crop, aspectLock: .square, orientation: .init(quarterTurns: 1),
            straighten: 5, perspective: .init(scale: 110), warpMode: .quad(CropInteraction.defaultQuad()))
        let edited = InspectorEdits(ManualAdjustments.identity.settingGeometry(geometry))
        #expect(edited.count(in: .crop) == 5 && edited.count == 5)
        #expect(edited.summary(for: .crop, hasLensProfile: nil) == "5 edits")
    }
}

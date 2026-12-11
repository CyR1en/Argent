import AppKit
import ArgentCore
import CoreGraphics
import Foundation
import os
import SwiftUI
import Testing
@testable import ArgentApp
@testable import ArgentRoll

@MainActor @Suite(.serialized) struct GeometryMaskBridgeTests {
    private let nativeLongSide = 6000
    private let quarterTurn = GeometrySettings.Orientation(quarterTurns: 1)
    private let unitFrame = CGRect(x: 0, y: 0, width: 1, height: 1)

    private func geometry(_ settings: GeometrySettings = .identity, portrait: Bool = false,
                          zoom scale: CGFloat = 1, showingUncropped: Bool = false) -> FrameGeometry {
        let frame = Frame(id: 0, url: URL(fileURLWithPath: "/tmp/geometry-mask-bridge/DSC1.ARW"),
                          info: ARWFrameInfo(orientation: portrait ? .right : .up))
        let layout = FrameLayout(area: CGSize(width: 900, height: 700), displayScale: 2)
        let room = layout.zoomRoom(frame, fullPixels: nativeLongSide, geometry: settings,
                                   showingUncropped: showingUncropped)
        let zoom = scale == 1 ? FrameZoom() : FrameZoom().zoomed(
            to: scale, around: CGPoint(x: layout.area.width / 2, y: layout.area.height / 2), in: room)
        return FrameGeometry.make(layout: layout, zoom: zoom, room: room, frame: frame, isDeveloping: false,
                                  rendered: [], geometry: settings, showingUncropped: showingUncropped,
                                  nativeLongSide: nativeLongSide)
    }

    private func halfCrop(x: Float = 0.25, y: Float = 0.25) throws -> GeometrySettings.CropRect {
        try .init(x: x, y: y, width: 0.5, height: 0.5)
    }

    private func squareCrop() throws -> GeometrySettings {
        try GeometrySettings(crop: .init(x: 0.25, y: 0.125, width: 0.5, height: 0.75), aspectLock: .square)
    }

    private func panoramicCrop() throws -> GeometrySettings {
        try GeometrySettings(crop: .init(x: 0.09375, y: 0.275, width: 0.8125, height: 0.45), aspectLock: .xpan)
    }

    private func constrained(_ settings: GeometrySettings) -> GeometrySettings {
        settings.constrained(sourceWidth: nativeLongSide, sourceHeight: 4000)
    }

    private func keystone(orientation: GeometrySettings.Orientation = .identity,
                          crop: GeometrySettings.CropRect = .full) throws -> GeometrySettings {
        try constrained(GeometrySettings(crop: crop, orientation: orientation,
                                         perspective: .init(vertical: -35, horizontal: 25), constrainToImage: true))
    }

    private func close(_ a: CGPoint, _ b: CGPoint, tolerance: CGFloat = 1e-3) -> Bool {
        abs(a.x - b.x) < tolerance && abs(a.y - b.y) < tolerance
    }

    private func close(_ a: MaskPoint, _ b: MaskPoint) -> Bool {
        abs(a.x - b.x) < 1e-4 && abs(a.y - b.y) < 1e-4
    }

    @Test func identityAndTheUncroppedCanvasKeepTheLegacyCoordinates() throws {
        let croppedWarp = try keystone(orientation: quarterTurn, crop: halfCrop())
        let views = [geometry(), geometry(portrait: true, zoom: 2),
                     geometry(croppedWarp, showingUncropped: true)]
        let fractions = CGPoint(x: 0.375, y: 0.625)
        let maskPosition = MaskPoint(x: 0.25, y: 0.375)
        for view in views {
            #expect(view.resolvedGeometry == nil)
            let extent = MaskPoint(x: Float(view.picture.width / view.longSide), y: Float(view.picture.height / view.longSide))
            #expect(view.maskExtent == extent)
            for point in [view.picture.origin, view.center, CGPoint(x: -17, y: 729)] {
                let expectedMask = MaskPoint(x: Float((point.x - view.picture.minX) / view.longSide),
                                             y: Float((point.y - view.picture.minY) / view.longSide))
                #expect(view.maskPoint(point) == expectedMask)
                #expect(view.sourceNormalized(point) == view.normalized(point))
                #expect(view.sourceLongSideScale(at: point) == view.longSide)
            }
            let expectedPoint = CGPoint(x: view.picture.minX + CGFloat(maskPosition.x) * view.longSide,
                                        y: view.picture.minY + CGFloat(maskPosition.y) * view.longSide)
            #expect(view.point(for: maskPosition) == expectedPoint)
            #expect(view.point(forSourceNormalized: fractions) == view.point(forNormalized: fractions))
            #expect(close(view.sourceNormalized(for: maskPosition), view.normalized(expectedPoint), tolerance: 1e-4))
            #expect(close(view.maskPoint(forSourceNormalized: fractions), view.maskPoint(view.point(forNormalized: fractions))))
            #expect(view.sourceLongSideScale() == view.longSide)
        }
    }

    @Test func coordinatesRoundTripThroughRotationsFlipsCropsAndWarps() throws {
        let cases: [(name: String, settings: GeometrySettings)] = try [
            ("90° CW", GeometrySettings(orientation: quarterTurn)),
            ("180°", GeometrySettings(orientation: .init(quarterTurns: 2))),
            ("270° CW", GeometrySettings(orientation: .init(quarterTurns: 3))),
            ("horizontal flip", GeometrySettings(orientation: .init(flipHorizontal: true))),
            ("vertical flip", GeometrySettings(orientation: .init(flipVertical: true))),
            ("50% crop", GeometrySettings(crop: halfCrop())),
            ("1:1 crop", squareCrop()),
            ("65:24 crop", panoramicCrop()),
            ("+12° straighten", constrained(GeometrySettings(straighten: 12, constrainToImage: true))),
            ("keystone", keystone()),
            ("90° CW, crop and keystone", keystone(orientation: quarterTurn, crop: halfCrop())),
        ]
        let samples = [CGPoint(x: 0.17, y: 0.23), CGPoint(x: 0.51, y: 0.42), CGPoint(x: 0.76, y: 0.81)]
        let positions = [MaskPoint(x: 0.31, y: 0.22), MaskPoint(x: 0.63, y: 0.41)]

        for (name, settings) in cases {
            for scale: CGFloat in [1, 2] {
                let view = geometry(settings, zoom: scale)
                let resolved = try #require(view.resolvedGeometry, "\(name) at \(scale)×")
                for fractions in samples {
                    let point = view.point(forNormalized: fractions)
                    let maskPosition = view.maskPoint(point)
                    #expect(close(maskPosition, resolved.outputToSource(fractions)), "\(name) at \(scale)×, \(fractions)")
                    #expect(close(view.point(for: maskPosition), point), "\(name) at \(scale)×, \(fractions)")
                    #expect(close(view.point(forSourceNormalized: view.sourceNormalized(point)), point), "\(name) at \(scale)×, \(fractions)")

                    let projected = view.point(forSourceNormalized: fractions)
                    #expect(close(view.sourceNormalized(projected), fractions, tolerance: 1e-4), "\(name) at \(scale)×, \(fractions)")
                }
                for position in positions {
                    #expect(close(view.maskPoint(view.point(for: position)), position), "\(name) at \(scale)×, \(position)")
                }
            }
        }
    }

    @Test func theSourceTopLeftMovesToTheCorrectCorner() throws {
        let cases: [(GeometrySettings.Orientation, CGPoint)] = [
            (quarterTurn, CGPoint(x: 1, y: 0)),
            (.init(quarterTurns: 2), CGPoint(x: 1, y: 1)),
            (.init(quarterTurns: 3), CGPoint(x: 0, y: 1)),
            (.init(flipHorizontal: true), CGPoint(x: 1, y: 0)),
            (.init(flipVertical: true), CGPoint(x: 0, y: 1)),
        ]
        for (orientation, corner) in cases {
            let view = try geometry(GeometrySettings(orientation: orientation))
            let expected = view.point(forNormalized: corner)
            #expect(close(view.point(forSourceNormalized: .zero), expected), "\(orientation)")
            #expect(close(view.point(for: MaskPoint(x: 0, y: 0)), expected), "\(orientation)")
        }
    }

    @Test func brushAndRemoveStrokeScaleFollowCropAndZoom() throws {
        let rotated = try geometry(GeometrySettings(orientation: quarterTurn))
        #expect(abs(rotated.sourceLongSideScale() / rotated.longSide - 1) < 0.02)

        let settings = try GeometrySettings(crop: halfCrop())
        let full = geometry(), cropped = geometry(settings), zoomed = geometry(settings, zoom: 2)
        #expect(full.picture.width == cropped.picture.width)
        let croppedScale = cropped.sourceLongSideScale(at: cropped.center)
        #expect(abs(croppedScale / cropped.longSide - 2) < 0.02)
        #expect(abs(zoomed.sourceLongSideScale(at: zoomed.center) / croppedScale - 2) < 0.02)

        let uncroppedWidth = RemoveOverlayGeometry.strokeWidth(size: 4, in: full)
        let croppedWidth = RemoveOverlayGeometry.strokeWidth(size: 4, in: cropped)
        #expect(abs(croppedWidth / uncroppedWidth - 2) < 0.02)
    }

    @Test func everyProjectedLinearAndRadialHandleCanBeHit() throws {
        let view = try geometry(keystone(orientation: quarterTurn, crop: halfCrop()))
        try #require(view.resolvedGeometry != nil)
        let full = MaskPoint(x: 0.39, y: 0.245), zero = MaskPoint(x: 0.61, y: 0.41)
        let center = MaskPoint(x: 0.5, y: 0.33)
        let linear = MaskShape.linear(.init(full: full, zero: zero))
        let radial = MaskShape.radial(.init(center: center, semiAxisA: 0.11, semiAxisB: 0.075, angle: 0, feather: 50))
        let cases: [(MaskShape, Set<MaskHandle>, MaskHandle, MaskPoint)] = [
            (linear, [.full, .zero, .middle], .full, full),
            (radial, [.center, .axisA, .axisB, .rotation, .feather], .center, center),
        ]

        for (shape, expectedHandles, anchor, source) in cases {
            let handles = MaskHandleModel.handles(of: shape, in: view)
            #expect(Set(handles.map { $0.handle }) == expectedHandles)
            let projectedAnchor = try #require(handles.first { $0.handle == anchor }?.point)
            #expect(close(projectedAnchor, view.point(for: source)))
            for (handle, point) in handles {
                #expect(MaskHandleModel.hit(at: point, of: shape, in: view) == handle, "\(handle) at \(point)")
            }
        }
    }

    @Test func aQuarterTurnPutsTheRadialRotationHandleToTheRightOfItsApex() throws {
        let view = try geometry(GeometrySettings(orientation: quarterTurn))
        let center = MaskPoint(x: 0.5, y: 0.33)
        let semiAxisB: Float = 0.1
        let shape = MaskShape.radial(.init(center: center, semiAxisA: 0.16, semiAxisB: semiAxisB, angle: 0, feather: 50))
        let apex = view.point(for: MaskPoint(x: center.x, y: center.y - semiAxisB))
        let handle = try #require(MaskHandleModel.handles(of: shape, in: view).first { $0.handle == .rotation }?.point)
        #expect(apex.x > view.point(for: center).x)
        #expect(close(handle, CGPoint(x: apex.x + MaskHandleModel.rotationReach, y: apex.y)))
    }

    @Test func draggingTheLinearZeroHandleTracksThePointerAfterATurnAndFlip() throws {
        let view = try geometry(GeometrySettings(orientation: .init(quarterTurns: 1, flipHorizontal: true)))
        let shape = MaskShape.linear(.init(full: MaskPoint(x: 0.2, y: 0.2), zero: MaskPoint(x: 0.5, y: 0.4)))
        let start = try #require(MaskHandleModel.handles(of: shape, in: view).first { $0.handle == .zero }?.point)
        let target = CGPoint(x: start.x + 47, y: start.y - 31)
        let moved = MaskHandleModel.dragged(.zero, start: shape, from: view.maskPoint(start),
                                           to: view.maskPoint(target), constrain: false)
        let projected = try #require(MaskHandleModel.handles(of: moved, in: view).first { $0.handle == .zero }?.point)
        #expect(close(projected, target))
    }

    @Test func keyboardPlacedGradientsHaveTheirHandlesOnABottomRightCrop() throws {
        let view = try geometry(GeometrySettings(crop: halfCrop(x: 0.5, y: 0.5)))
        let resolved = try #require(view.resolvedGeometry)
        for tool in [MaskEditor.Tool.linear, .radial] {
            let shape = try #require(MaskHandleModel.placed(tool, extent: view.maskExtent, resolved: resolved))
            let handles = MaskHandleModel.handles(of: shape, in: view)
            try #require(!handles.isEmpty)
            // A linear's full handle may sit on the top edge, within projection rounding.
            let picture = view.picture.insetBy(dx: -1e-3, dy: -1e-3)
            for (handle, point) in handles {
                #expect(picture.contains(point), "\(tool) \(handle) at \(point)")
            }
        }
    }

    @Test func bothPinCoordinateSpacesStayOnTheSameSourceFeature() throws {
        let anchors = [MaskPinAnchor.space(MaskPoint(x: 0.375, y: 0.375)),
                       .fractions(CGPoint(x: 0.375, y: 0.5625))]
        let cases: [(name: String, settings: GeometrySettings, output: CGPoint)] = try [
            ("90° CW", GeometrySettings(orientation: quarterTurn), CGPoint(x: 0.4375, y: 0.375)),
            ("horizontal flip", GeometrySettings(orientation: .init(flipHorizontal: true)), CGPoint(x: 0.625, y: 0.5625)),
            ("50% crop", GeometrySettings(crop: halfCrop()), CGPoint(x: 0.25, y: 0.625)),
        ]
        for (name, settings, output) in cases {
            let view = geometry(settings)
            let expected = view.point(forNormalized: output)
            for anchor in anchors {
                #expect(close(anchor.point(in: view), expected), "\(name), \(anchor)")
            }
        }
    }

    private func topLeftQuadrant(width: Int, height: Int) -> [UInt8] {
        (0..<(width * height)).map { index in
            index % width < width / 2 && index / width < height / 2 ? 255 : 0
        }
    }

    @Test func coverageOfTheTopLeftQuadrantTurnsFlipsAndCropsWithThePicture() throws {
        let width = 96, height = 64
        let source = topLeftQuadrant(width: width, height: height)
        let cases: [(name: String, settings: GeometrySettings, fillsOutput: Bool)] = try [
            ("90° CW", GeometrySettings(orientation: quarterTurn), false),
            ("horizontal flip", GeometrySettings(orientation: .init(flipHorizontal: true)), false),
            ("top-left crop", GeometrySettings(crop: halfCrop(x: 0, y: 0)), true),
        ]
        for (name, settings, fillsOutput) in cases {
            let resolved = try ResolvedGeometry(settings, sourceWidth: width, sourceHeight: height)
            let outWidth = resolved.outputWidth, outHeight = resolved.outputHeight
            let raster = GeometryCoverageWarp.warp(source, sourceWidth: width, sourceHeight: height, resolved: resolved,
                                                   outputWidth: outWidth, outputHeight: outHeight)
            try #require(raster.count == outWidth * outHeight)
            if fillsOutput {
                #expect(raster.allSatisfy { $0 >= 250 }, "\(name)")
            } else {
                let top = outHeight / 4 * outWidth, bottom = 3 * outHeight / 4 * outWidth
                let left = outWidth / 4, right = 3 * outWidth / 4
                #expect(raster[top + right] >= 250, "\(name)")
                #expect(raster[top + left] == 0, "\(name)")
                #expect(raster[bottom + left] == 0, "\(name)")
                #expect(raster[bottom + right] == 0, "\(name)")
            }
        }
    }

    @Test func aGradientDrawnFromTopToMiddleCoversTheTopOfTheWarpedOverlay() throws {
        let settings = try keystone(orientation: quarterTurn, crop: halfCrop())
        let view = geometry(settings)
        let top = CGPoint(x: view.picture.midX, y: view.picture.minY)
        let shape = try #require(MaskHandleModel.drawn(.linear, from: view.maskPoint(top), to: view.maskPoint(view.center),
                                                       constrain: false))
        let request = MaskOverlayRequest(components: [MaskComponent(shape: shape)], picture: view.picture.size,
                                         longSide: 192, geometry: settings, sourcePortrait: false)
        let raster = MaskCoverageReference().raster(of: request)
        try #require(request.width > 0 && request.height > 1 && raster.count == request.width * request.height)
        let centerColumn = request.width / 2
        #expect(raster[centerColumn] >= 220)
        #expect(raster[(request.height - 1) * request.width + centerColumn] <= 25)
    }

    @Test func sourceFractionsEncloseTheVisibleCornersAtZoom() throws {
        let view = try geometry(GeometrySettings(crop: halfCrop(), orientation: quarterTurn), zoom: 2)
        let output = try #require(view.visibleFractions)
        try #require(output.width < 1 && output.height < 1)
        let resolved = try #require(view.resolvedGeometry)
        let source = try #require(GeometryCoverageWarp.sourceFractions(for: output, resolved: resolved))
        let tolerance: CGFloat = 1e-4
        #expect(!source.isEmpty && unitFrame.insetBy(dx: -tolerance, dy: -tolerance).contains(source))
        #expect(source.width < 1 && source.height < 1)
        for corner in [output.origin, CGPoint(x: output.maxX, y: output.minY),
                       CGPoint(x: output.minX, y: output.maxY), CGPoint(x: output.maxX, y: output.maxY)] {
            let expected = CGPoint(x: 0.25 + corner.y * 0.5, y: 0.75 - corner.x * 0.5)
            let mapped = GeometryCoverageWarp.sourceNormalized(forOutputNormalized: corner, resolved: resolved)
            #expect(close(mapped, expected, tolerance: tolerance))
            #expect(source.insetBy(dx: -tolerance, dy: -tolerance).contains(mapped), "\(corner) maps to \(mapped)")
        }
    }

    @Test func thumbnailsTakeTheAspectOfTheTurnedOrCroppedOutput() throws {
        let store = MaskOverlayStore(field: MaskCoverageReference())
        let components = [MaskComponent(shape: .linear(.init(full: MaskPoint(x: 0.5, y: 0.15),
                                                             zero: MaskPoint(x: 0.5, y: 0.5))))]
        let cases: [(GeometrySettings, CGFloat)] = try [(GeometrySettings(orientation: quarterTurn), 2.0 / 3.0),
                                                        (squareCrop(), 1)]
        for (settings, expectedAspect) in cases {
            let thumbnail = try #require(store.thumbnail(of: components, portrait: false, geometry: settings))
            try #require(thumbnail.width > 0 && thumbnail.height > 0)
            #expect(abs(CGFloat(thumbnail.width) / CGFloat(thumbnail.height) - expectedAspect) < 0.02)
        }
    }

    @Test func aRemoveStrokeReturnsToTheScreenPointsWhereItWasPainted() throws {
        let view = try geometry(GeometrySettings(crop: halfCrop(), orientation: quarterTurn), zoom: 2)
        let output = [CGPoint(x: 0.21, y: 0.31), CGPoint(x: 0.42, y: 0.49), CGPoint(x: 0.64, y: 0.66)]
        let points = output.map(view.point(forNormalized:))
        let stroke = points.map { view.sourceNormalized($0) }
        for (stored, fractions) in zip(stroke, output) {
            let expected = CGPoint(x: 0.25 + fractions.y * 0.5, y: 0.75 - fractions.x * 0.5)
            #expect(close(stored, expected, tolerance: 1e-4))
        }
        let replayed = RemoveOverlayGeometry.points(of: stroke, in: view)
        #expect(replayed.count == points.count)
        for (actual, original) in zip(replayed, points) {
            #expect(close(actual, original))
        }
    }

    @Test func removeTintsAndOutlinesFollowTheCropForSelectionsAndPatchFrames() throws {
        let width = 120, height = 80
        let settings = try GeometrySettings(crop: halfCrop(), orientation: quarterTurn)
        let resolved = try ResolvedGeometry(settings, sourceWidth: width, sourceHeight: height)
        let selection = RemoveCoverage(width: width, height: height, values: topLeftQuadrant(width: width, height: height), frame: unitFrame)
        let patch = RemoveCoverage(width: 36, height: 24, values: [UInt8](repeating: 255, count: 36 * 24),
                                   frame: CGRect(x: 0.1, y: 0.1, width: 0.3, height: 0.3))
        // The crop keeps source fractions 0.25...0.75 on both axes. After the turn, the selection occupies
        // the top-right quadrant and the smaller patch runs from x = 0.7...1 and y = 0...0.3.
        let cases = [(coverage: selection, minX: CGFloat(0.5), maxY: CGFloat(0.5)),
                     (coverage: patch, minX: CGFloat(0.7), maxY: CGFloat(0.3))]
        for (coverage, minX, maxY) in cases {
            let picture = RemovePicture.make(coverage, resolved: resolved)
            #expect(picture.frame == unitFrame)
            #expect(!picture.edge.isEmpty)
            let bounds = picture.edge.boundingRect
            #expect(abs(bounds.minX - minX) < 0.03 && abs(bounds.maxY - maxY) < 0.03, "\(coverage.frame)")

            let tint = try #require(picture.tint)
            try #require(tint.bitsPerPixel == 8 && tint.width > 0 && tint.height > 0)
            let bytes = try #require(tint.dataProvider?.data as Data?)
            try #require(bytes.count >= (tint.height - 1) * tint.bytesPerRow + tint.width)
            func alpha(_ x: CGFloat, _ y: CGFloat) -> UInt8 {
                bytes[Int(y * CGFloat(tint.height)) * tint.bytesPerRow + Int(x * CGFloat(tint.width))]
            }
            #expect(alpha(0.85, 0.15) >= 250, "\(coverage.frame)")
            #expect(alpha(0.25, 0.25) == 0 && alpha(0.25, 0.75) == 0 && alpha(0.85, 0.75) == 0, "\(coverage.frame)")
            // These samples share the selection's quadrant. Only the larger selection covers them.
            let expected: UInt8 = coverage.frame == unitFrame ? 255 : 0
            #expect(alpha(0.60, 0.15) == expected && alpha(0.85, 0.40) == expected, "\(coverage.frame)")
        }
    }

    @Test func splitCompareStaysAlignedAtFitAndAtTwoTimesZoom() throws {
        let cases: [(name: String, portrait: Bool, settings: GeometrySettings, aspect: CGFloat)] = try [
            ("3:2 landscape", false, .identity, 3.0 / 2.0),
            ("2:3 portrait", true, .identity, 2.0 / 3.0),
            ("90° CW from portrait", true, GeometrySettings(orientation: quarterTurn), 3.0 / 2.0),
            ("1:1 crop", false, squareCrop(), 1),
            ("65:24 crop", false, panoramicCrop(), 65.0 / 24.0),
        ]
        for (name, portrait, settings, aspect) in cases {
            for scale: CGFloat in [1, 2] {
                let view = geometry(settings, portrait: portrait, zoom: scale)
                let split = SplitGeometry(view)
                let label = "\(name) at \(scale)×"
                #expect(abs(view.picture.width / view.picture.height - aspect) < 0.005, "\(label)")

                let visible = view.picture.intersection(CGRect(origin: .zero, size: view.area))
                #expect(split.span.lowerBound >= 0 && split.span.upperBound <= view.area.width, "\(label)")
                #expect(split.span.lowerBound == visible.minX && split.span.upperBound == visible.maxX, "\(label)")
                for position: CGFloat in [0.1, 0.5, 0.9] {
                    let divider = split.dividerX(at: position)
                    let neutralWidth = split.neutralWidth(at: position)
                    #expect(split.span.contains(divider), "\(label), divider at \(position)")
                    #expect(abs(view.picture.minX + neutralWidth - divider) < 1e-3, "\(label), divider at \(position)")
                }
                if scale == 1 {
                    #expect(abs(split.neutralWidth(at: 0.5) - view.picture.width / 2) <= 1 / view.displayScale, "\(label)")
                }

                let divider = split.dividerX(at: 0.5)
                let centers = split.tagCenters(at: 0.5)
                let neutral = try #require(centers.neutral, "\(label)")
                let film = try #require(centers.film, "\(label)")
                #expect(abs(neutral - (visible.minX + divider) / 2) < 1e-3, "\(label)")
                #expect(abs(film - (divider + visible.maxX) / 2) < 1e-3, "\(label)")

                let tagHeight: CGFloat = 26
                let tagY = split.tagY(height: tagHeight, belowBar: 12)
                let hintY = split.hintY(height: tagHeight)
                #expect(visible.minY <= tagY - tagHeight / 2 && tagY < hintY && hintY + tagHeight / 2 <= visible.maxY,
                        "\(label)")
            }
        }
    }

    private final class StubRefinedSource: MaskRefinedSelectionSource, @unchecked Sendable {
        private let lock = NSLock()
        private var capturedPixels: Int?
        private var capturedFractions: CGRect?
        let width: Int
        let height: Int
        let source: [UInt8]

        init(width: Int, height: Int, source: [UInt8]) {
            self.width = width
            self.height = height
            self.source = source
        }

        var lastRequest: (pixels: Int?, fractions: CGRect?) {
            lock.withLock { (capturedPixels, capturedFractions) }
        }

        func refinedSelection(_ selection: SmartSelection, on frame: Frame, lens: LensSettings, width: Int, height: Int) -> [UInt8]? {
            nil
        }

        func regionCoverage(of mask: Mask, version: String, on frame: Frame, lens: LensSettings,
                            pixels: Int, fractions: CGRect) async -> RegionCoverage? {
            lock.withLock {
                capturedPixels = pixels
                capturedFractions = fractions
            }
            let rw = max(1, Int((CGFloat(width) * fractions.width).rounded()))
            let rh = max(1, Int((CGFloat(height) * fractions.height).rounded()))
            var values = [UInt8](repeating: 0, count: rw * rh)
            for y in 0..<rh {
                let sv = fractions.minY + (CGFloat(y) + 0.5) / CGFloat(rh) * fractions.height
                let sy = min(height - 1, max(0, Int(sv * CGFloat(height))))
                for x in 0..<rw {
                    let su = fractions.minX + (CGFloat(x) + 0.5) / CGFloat(rw) * fractions.width
                    let sx = min(width - 1, max(0, Int(su * CGFloat(width))))
                    values[y * rw + x] = source[sy * width + sx]
                }
            }
            return RegionCoverage(values: values, width: rw, height: rh, fractions: fractions)
        }
    }

    @MainActor private final class StubRemoveCommands: RemoveCommands {
        var events: [MaskCanvasEvent] = []
        func removeBrush(_ event: MaskCanvasEvent, on frame: Frame) { events.append(event) }
        func setRemoveSnapsToObject(_ snaps: Bool) {}
        func commitRemoval(on frame: Frame) {}
        func cancelRemoval(_ id: UUID, on frame: Frame) {}
        func setRemoval(_ id: UUID, isOn: Bool, on frame: Frame) {}
        func setRemoval(_ id: UUID, includesEffects: Bool, on frame: Frame) {}
        func remakeRemoval(_ id: UUID, better: Bool, on frame: Frame) {}
        func deleteRemoval(_ id: UUID, on frame: Frame) {}
        func resetRemovals(for frame: Frame) {}
        func showRemovalFace(_ id: UUID, on frame: Frame) {}
    }

    @Test func sharpZoomOverlayQueriesTightCropDecodeAndWarpsTheVisibleRegion() async throws {
        let settings = try GeometrySettings(crop: halfCrop(), orientation: quarterTurn)
        let view = geometry(settings, zoom: 2)
        let outputFractions = try #require(view.visibleFractions)
        let frame = Frame(id: 0, url: URL(fileURLWithPath: "/tmp/geometry-mask-bridge/SHARP.ARW"), info: ARWFrameInfo())
        let sourceWidth = 240, sourceHeight = 160
        let stub = StubRefinedSource(width: sourceWidth, height: sourceHeight, source: topLeftQuadrant(width: sourceWidth, height: sourceHeight))
        let coverage = MaskSeedCoverage()
        coverage.refined = stub
        let components = [MaskComponent(shape: .linear(.init(full: MaskPoint(x: 0.5, y: 0), zero: MaskPoint(x: 0.5, y: 0.5))))]
        let renderPixels = 1200
        let request = MaskOverlaySharpRequest(components: components, perPixel: false, version: MaskSet.currentVersion,
                                              frame: frame, fractions: outputFractions,
                                              decode: MaskOverlayDecode(pixels: renderPixels, refined: true),
                                              geometry: settings)
        let region = try #require(await coverage.sharpRaster(of: request))
        #expect(region.fractions == outputFractions)
        #expect(region.width > 0 && region.height > 0 && region.values.count == region.width * region.height)
        let captured = stub.lastRequest
        #expect(captured.pixels == FilmPreviews.frameDecodeSide(forPixels: renderPixels, frame: frame, geometry: settings, cropped: true))
        let zoomedRequest = MaskOverlaySharpRequest(components: components, perPixel: false, version: MaskSet.currentVersion,
                                                    frame: frame, fractions: outputFractions,
                                                    decode: MaskOverlayDecode(pixels: renderPixels, decodePixels: 7008, refined: false),
                                                    geometry: settings)
        _ = try #require(await coverage.sharpRaster(of: zoomedRequest))
        #expect(stub.lastRequest.pixels == 7008)
        let requestedSource = try #require(captured.fractions)
        #expect(requestedSource.width < 1 && requestedSource.height < 1)
        // Top-left source quadrant after 90° CW + 50% crop occupies the top-right of the output; inside the centered 2× zoom,
        // the upper-right pixel of the visible region is inside the quadrant and the lower-left is outside.
        let topRight = region.values[min(region.height - 1, region.height / 8) * region.width + (region.width - 1 - region.width / 8)]
        let bottomLeft = region.values[(region.height - 1 - region.height / 8) * region.width + (region.width / 8)]
        #expect(topRight >= 240 && bottomLeft == 0)
    }

    private func writeMinimalARW(to url: URL) throws {
        func u16(_ n: Int) -> [UInt8] { [UInt8(n & 255), UInt8(n >> 8 & 255)] }
        func u32(_ n: Int) -> [UInt8] { (0..<4).map { UInt8(n >> (8 * $0) & 255) } }
        var bytes: [UInt8] = [0x49, 0x49] + u16(42) + u32(8)
        bytes += u16(1) + u16(0x8769) + u16(4) + u32(1) + u32(26) + u32(0)
        bytes += u16(1) + u16(0x8827) + u16(3) + u32(1) + u16(100) + u16(0) + u32(0)
        try Data(bytes).write(to: url, options: .atomic)
    }

    private func withReadyRoll(_ body: @MainActor (RollModel, Frame) async throws -> Void) async throws {
        let defaults = UserDefaults.standard
        let storedTab = defaults.object(forKey: AdjustInspectorTab.storageKey)
        let storedShown = defaults.object(forKey: "manualInspectorShown")
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("argent-mask-bridge-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: folder)
            defaults.set(storedTab, forKey: AdjustInspectorTab.storageKey)
            defaults.set(storedShown, forKey: "manualInspectorShown")
        }
        try writeMinimalARW(to: folder.appendingPathComponent("DSC1.ARW"))
        let model = RollModel(bookmarks: BookmarkStore(file: folder.appendingPathComponent("bookmarks.json"), securityScoped: false),
                              stocksDirectory: folder, decisions: AutoDecisionStore(library: folder), flagStore: FlagStore(library: folder),
                              recipeLibrary: folder, previewCache: folder.appendingPathComponent("Linear Previews"), digestsFile: nil,
                              presetStore: PresetStore(folder: folder.appendingPathComponent("Presets", isDirectory: true)))
        await model.open(folder)
        if let restore = model.manualRestoreTask { await restore.value }
        let frame = try #require(model.roll?.frames.first)
        let verified = try SourceDigests.shared.digest(of: frame.url)
        model.manualReadySources[frame.url] = verified
        model.record(FrameMeasurement(analysis: ExposureAnalysis(meanStops: 0.3, validWeight: 1), source: verified.source), for: frame)
        let pin = AutomaticBaseline(sourceSHA256: verified.sha256, stockID: "test", stockDigest: "digest",
                                    controls: .init(), aim: PrintAim(level: -0.5, cast: .zero),
                                    analysisVersion: ExposureAnalysis.currentVersion,
                                    baseRender: Recipe.Render(settings: DevelopSettings(), grain: .off))
        model.manualEdits[frame.url] = ManualEdit(adjustments: try ManualAdjustments(exposureEV: 0.3), baseline: pin)
        model.select(frame)
        model.openFrame()
        try #require(model.canAdjust(frame))
        try await body(model, frame)
    }

    @Test func maskCanvasRoutesRemoveEventsToSourceFractionsAndScalesBrushRings() async throws {
        _ = NSApplication.shared
        try await withReadyRoll { model, frame in
            model.showInspector(tab: .remove)
            model.remove.brushSize = 4
            let settings = try GeometrySettings(crop: halfCrop(), orientation: quarterTurn)
            let view = geometry(settings)

            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 800), styleMask: [.titled], backing: .buffered, defer: true)
            window.isReleasedWhenClosed = false
            let content = NSView(frame: NSRect(x: 0, y: 0, width: 1000, height: 800))
            window.contentView = content
            let canvas = MaskCanvasView(editor: model.maskEditor)
            canvas.frame = NSRect(origin: .zero, size: view.area)
            content.addSubview(canvas)
            model.maskEditor.canvas = canvas
            canvas.geometry = { view }
            let commands = StubRemoveCommands()
            canvas.removeCommands = commands
            defer {
                canvas.teardown()
                window.close()
            }

            let start = view.point(forNormalized: CGPoint(x: 0.25, y: 0.25))
            let end = view.point(forNormalized: CGPoint(x: 0.75, y: 0.75))
            @MainActor func mouse(_ type: NSEvent.EventType, at point: CGPoint) throws -> NSEvent {
                let location = canvas.convert(point, to: nil)
                let windowNumber = window.windowNumber
                let event = NSEvent.mouseEvent(with: type, location: location, modifierFlags: [], timestamp: 0,
                                               windowNumber: windowNumber, context: nil, eventNumber: 0, clickCount: 1,
                                               pressure: type == .leftMouseUp ? 0 : 1)
                return try #require(event)
            }
            canvas.mouseDown(with: try mouse(.leftMouseDown, at: start))
            canvas.mouseDragged(with: try mouse(.leftMouseDragged, at: end))
            canvas.mouseUp(with: try mouse(.leftMouseUp, at: end))

            try #require(commands.events.count == 3)
            #expect(close(commands.events[0].fractions, view.sourceNormalized(start), tolerance: 1e-4))
            #expect(close(commands.events[1].fractions, view.sourceNormalized(end), tolerance: 1e-4))
            #expect(close(commands.events[2].fractions, view.sourceNormalized(end), tolerance: 1e-4))

            // Verify ring radius scales by sourceLongSideScale (2× larger than uncropped longSide on a 50% crop).
            canvas.pointerMoved(to: view.center)
            let ringRadii = try #require(canvas.ring.radii)
            let expectedRemoveRadius = RemovePhotograph.brushRadius(size: 4) * view.sourceLongSideScale(at: view.center)
            #expect(abs(ringRadii.outer - expectedRemoveRadius) < 1e-3)
            #expect(abs(ringRadii.outer / (RemovePhotograph.brushRadius(size: 4) * view.longSide) - 2) < 0.02)

            // Mask brush ring scales identically under crop + rotation.
            model.showInspector(tab: .masks)
            model.maskEditor.arm(.brush)
            model.maskEditor.brush.settings = MaskBrushSettings(size: 6, feather: 50, flow: 100)
            canvas.pointerMoved(to: view.center)
            let brushRadii = try #require(canvas.ring.radii)
            let expectedBrushOuter = CGFloat(model.maskEditor.brush.settings.profile.outer) * view.sourceLongSideScale(at: view.center)
            #expect(abs(brushRadii.outer - expectedBrushOuter) < 1e-3)
        }
    }

    @Test func maskEditorPlacesAndHitsPinsAcrossGeometryTransforms() async throws {
        try await withReadyRoll { model, frame in
            let settings = try GeometrySettings(crop: halfCrop(), orientation: quarterTurn)
            let maskFrame = try MaskFrame(orientation: 1, width: 6000, height: 4000, decoder: .apple, lensCorrection: false)
            let linear = Mask(components: [MaskComponent(shape: .linear(.init(full: MaskPoint(x: 0.35, y: 0.25),
                                                                              zero: MaskPoint(x: 0.55, y: 0.45))))])
            let radial = Mask(components: [MaskComponent(shape: .radial(.init(center: MaskPoint(x: 0.60, y: 0.30),
                                                                              semiAxisA: 0.08, semiAxisB: 0.06)))])
            let brushStroke = BrushStroke(erase: false, radius: 0.03,
                                          points: try PackedPoints.pack([MaskPoint(x: 0.42, y: 0.38)]))
            let brush = Mask(components: [MaskComponent(shape: .brush(BrushPaint(frame: maskFrame, strokes: [brushStroke])))])
            let adjustments = try ManualAdjustments.identity
                .settingMasks(MaskSet(masks: [linear, radial, brush]))
                .settingGeometry(settings)
            let baseline = try #require(model.manualEdits[frame.url]?.baseline)
            model.manualEdits[frame.url] = ManualEdit(adjustments: adjustments, baseline: baseline)

            let view = geometry(settings)
            let pins = model.maskEditor.pins(on: frame, geometry: view)
            try #require(pins.count == 3)
            let expectedPoints = [
                view.point(for: MaskPoint(x: 0.45, y: 0.35)),
                view.point(for: MaskPoint(x: 0.60, y: 0.30)),
                view.point(for: MaskPoint(x: 0.42, y: 0.38)),
            ]
            for (pin, expected) in zip(pins, expectedPoints) {
                #expect(close(pin.point, expected, tolerance: 0.15))
                #expect(MaskPinModel.hovered(at: pin.point, in: pins, area: view.area) == pin.id)
                #expect(MaskPinModel.pressed(at: pin.point, in: pins, area: view.area) == pin.id)
            }
        }
    }
}

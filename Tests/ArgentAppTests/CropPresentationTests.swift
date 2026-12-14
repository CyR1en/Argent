import ArgentCore
import ArgentRoll
import Foundation
import Testing
@testable import ArgentApp

@Suite struct CropPresentationTests {
    @MainActor @Test func aspectTilesStandTheWayTheCropDoesAndOnlyAnUnlistedRatioIsCustom() {
        typealias Ratio = GeometrySettings.AspectRatio
        let upright = CropAspectTiles.choices(portrait: true), side = CropAspectTiles.choices(portrait: false)
        #expect(upright == [.original, .free, .square, .fourByFive, .fiveBySeven, .threeByFour, .twoByThree,
                            .custom(width: 9, height: 16), .custom(width: 24, height: 65)])
        // Nine shapes and Custom fill the two rows, and every shape keeps its tile when the crop is turned.
        #expect(upright.count == 2 * CropAspectTiles.columns - 1 && Set(upright).count == upright.count)
        #expect(side == upright.map { CropAspectTiles.oriented($0, portrait: false) })
        #expect(side.map(\.swapped) == upright)
        #expect(side.contains(.sixteenByNine) && side.contains(.xpan) && side.contains(.custom(width: 3, height: 2)))
        for ratio in upright + side {
            #expect(!CropAspectTiles.isCustom(ratio))
        }
        for ratio in [Ratio.custom(width: 21, height: 9), .custom(width: 9, height: 21), .custom(width: 12345, height: 23456)] {
            #expect(CropAspectTiles.isCustom(ratio))
            #expect(!upright.contains(ratio) && !side.contains(ratio))
        }
    }

    @Test func resizeReadoutMatchesTheDevelopedLongEdgeInBothOrientations() throws {
        let resize = OutputSettings.Size.custom(try #require(.init(1920)))
        #expect(resize.applied(to: .init(width: 6066, height: 4044)) == .init(width: 1920, height: 1280))
        #expect(resize.applied(to: .init(width: 4044, height: 6066)) == .init(width: 1280, height: 1920))
        #expect(resize.applied(to: .init(width: 3024, height: 3780)) == .init(width: 1536, height: 1920))
        let small = ARWLayout.Size(width: 1024, height: 640)
        #expect(resize.applied(to: small) == small)
        #expect(OutputSettings.Size.full.applied(to: small) == small)
        var output = OutputSettings()
        output.size = resize
        let summary = DevelopStatusText.outputSummary(output, stock: nil)
        #expect(summary.hasSuffix(" · 1920 px long edge"))
        #expect(DevelopStatusText.outputSummary(output, stock: nil, includeSize: true) == summary)
    }

    @Test func theStraightenDialTurnsATenthOfADegreeAPointAndRestsOnLevel() {
        let dial = AdjustmentSliderSpec.geometry(.straighten)
        #expect(dial.isStraighten && dial.spoken(-15.45).hasSuffix("°"))
        #expect(dial.arrowStep == 0.1 && dial.step == 0.01)
        // The tape follows the pointer: a drag to the left brings the larger angles under the needle.
        #expect(dial.dialRest(dial.dialed(from: 0, by: -10, fine: false), fine: false) == 1)
        #expect(dial.dialRest(dial.dialed(from: 2.65, by: 25, fine: false), fine: false) == 0.15)
        #expect(dial.dialRest(dial.dialed(from: 2.65, by: -1, fine: false), fine: false) == 2.75)
        // Shift makes a point a fiftieth of a degree, and passes through the detent that holds level.
        #expect(dial.dialRest(dial.dialed(from: 2, by: -5, fine: true), fine: true) == 2.1)
        #expect(dial.dialRest(0.1, fine: false) == 0 && dial.dialRest(-0.11, fine: false) == 0)
        #expect(dial.dialRest(0.13, fine: false) == 0.13 && dial.dialRest(0.04, fine: true) == 0.04)
        // A drag past either end stops there, and is taken up again as soon as it turns back.
        let past = dial.dialed(from: 44, by: -400, fine: false)
        #expect(past == 45 && dial.dialed(from: past, by: 10, fine: false) == 44)
        #expect(dial.dialed(from: -44.5, by: 90, fine: false) == -45)
        // Every hundredth of the range is a place the dial can rest, at whatever fineness it is turned to.
        let rests = (-4500...4500).allSatisfy { n in
            let value = Float(n) / 100
            return dial.dialRest(Double(value), fine: true) == value && dial.snapped(value) == value
        }
        #expect(rests)
        for control in GeometrySettings.Control.allCases {
            let spec = AdjustmentSliderSpec.geometry(control)
            #expect(spec.isStraighten == (control == .straighten))
            #expect(spec.fraction(of: spec.range.lowerBound) == 0 && spec.fraction(of: spec.range.upperBound) == 1)
            #expect(spec.value(at: 0.25) == spec.range.lowerBound + 0.25 * (spec.range.upperBound - spec.range.lowerBound))
        }
    }

    @Test func horizonCorrectionUsesThePreviewAngleAndNeverGuessesOutsideTheSupportedRange() {
        #expect(HorizonSample.correction(tilt: 6.237, renderedAngle: 0) == -6.24)
        #expect(HorizonSample.correction(tilt: -9.1, renderedAngle: 0) == 9.1)
        #expect(HorizonSample.correction(tilt: 2, renderedAngle: -6) == -8)
        #expect(HorizonSample.correction(tilt: 0.023, renderedAngle: 0) == 0)
        #expect(HorizonSample.correction(tilt: 38, renderedAngle: -10) == nil)
        #expect(HorizonSample.correction(tilt: .nan, renderedAngle: 1) == nil)
    }

    @Test func cameraTiltIsIndependentOfZoomAndFollowsTheOrientationOfThePicture() throws {
        for turn in 0..<4 {
            for mirror in [false, true] {
                let orientation = GeometrySettings.Orientation(quarterTurns: turn, flipHorizontal: mirror)
                let geometry = try GeometrySettings(orientation: orientation, straighten: 12)
                #expect(HorizonSample.canUseCameraPreview(geometry: geometry, lens: .default))
                let angle = HorizonSample.correction(tilt: 1.62, renderedAngle: 0, mirrored: orientation.isMirrored)
                #expect(angle == (mirror ? 1.62 : -1.62))
            }
        }
        let warp = try GeometrySettings(perspective: .init(vertical: 8))
        #expect(!HorizonSample.canUseCameraPreview(geometry: warp, lens: .default))
        let lens = LensSettings(distortion: try .init(amount: 75))
        #expect(!HorizonSample.canUseCameraPreview(geometry: .identity, lens: lens))
    }

    @Test func fitKeepsHandlesStationaryAndAllFourCornersOverThePhoto() throws {
        for (width, height) in [(7008, 4672), (4672, 7008)] {
            let area = CGSize(width: 1036, height: 766)
            let source = CGRect(x: 0, y: 0, width: width, height: height)
            let geometry = FrameGeometry(area: area, picture: source, displayScale: 2)
            let initial = geometry.fittingCrop(.identity, face: .crop).picture
            #expect(initial.minX >= 31.99 && initial.minY >= 31.99)
            for degree in [-45, -25, -4, 1, 12, 39, 45] {
                let edit = try GeometrySettings.identity.straightened(to: Float(degree), sourceWidth: width, sourceHeight: height)
                let turned = geometry.fittingCrop(edit, face: .crop)
                let crop = CropInteraction.cropRectInArea(edit.crop, picture: turned.picture)
                #expect(abs(crop.width - initial.width) < 0.01 && abs(crop.height - initial.height) < 0.01)
                #expect(abs(crop.midX - initial.midX) < 0.01 && abs(crop.midY - initial.midY) < 0.01)
                #expect(turned.picture.width > initial.width)
                #expect(geometry.fittingCrop(edit, face: .perspective).picture == initial)
                for x in [crop.minX, crop.maxX] {
                    for y in [crop.minY, crop.maxY] {
                        let point = CGPoint(x: x, y: y)
                        let actual = turned.point(forNormalized: turned.normalized(point))
                        #expect(abs(actual.x - x) < 0.001 && abs(actual.y - y) < 0.001)
                        let r = -CGFloat(degree) * .pi / 180
                        let dx = x - turned.picture.midX, dy = y - turned.picture.midY
                        #expect(abs(dx * cos(r) - dy * sin(r)) <= turned.picture.width / 2)
                        #expect(abs(dx * sin(r) + dy * cos(r)) <= turned.picture.height / 2)
                    }
                }
            }
        }
    }

    @Test func aTurnOnlyMagnifiesByTheRoomItNeedsAndHoldsAnOffCenterFrameStill() throws {
        let base = FrameGeometry(area: CGSize(width: 1000, height: 700),
                                 picture: CGRect(x: 20, y: 30, width: 960, height: 640), displayScale: 2)
        let trim = try GeometrySettings(crop: .init(x: 0.05, y: 0.04, width: 0.74, height: 0.61), aspectLock: .free)
        let start = base.fittingCrop(trim, face: .crop)
        let target = CropInteraction.cropRectInArea(trim.crop, picture: start.picture)
        for angle: Float in [0.1, 4, 15, 36, -45, -8, 0] {
            let turn = try trim.straightened(to: angle, sourceWidth: 6000, sourceHeight: 4000)
            let fit = base.fittingCrop(turn, face: .crop)
            let actual = CropInteraction.cropRectInArea(turn.crop, picture: fit.picture)
            #expect(abs(actual.minX - target.minX) < 0.001 && abs(actual.maxX - target.maxX) < 0.001)
            #expect(abs(actual.minY - target.minY) < 0.001 && abs(actual.maxY - target.maxY) < 0.001)
            if angle == 0.1 { #expect(fit == start) }
            if angle == -45 { #expect(fit.picture.width > start.picture.width) }
        }
    }

    @Test func aSmallFreeCropCanStillBeMovedAndResized() throws {
        let edit = try GeometrySettings(crop: .init(x: 0.4, y: 0.4, width: 0.05, height: 0.05), aspectLock: .free)
        let picture = CGRect(x: 20, y: 30, width: 360, height: 240)
        let crop = CropInteraction.cropRectInArea(edit.crop, picture: picture)
        func hit(_ x: CGFloat, _ y: CGFloat) -> CropHandle? {
            CropInteraction.hitTest(point: CGPoint(x: x, y: y), picture: picture, settings: edit, tool: .crop)
        }
        #expect(hit(crop.midX, crop.midY) == .interior)
        #expect(hit(crop.minX, crop.midY) == .left)
        #expect(hit(crop.maxX, crop.minY) == .topRight)
    }

    @Test func crossingTheDiagonalDoesNotReverseALockedDrag() throws {
        let crop = try GeometrySettings.CropRect(x: 0.25, y: 0.25, width: 0.5, height: 0.5)
        func drag(_ dx: CGFloat) -> GeometrySettings.CropRect {
            CropInteraction.resizedCrop(from: crop, handle: .bottomRight,
                deltaNormalized: CGSize(width: dx, height: -0.1), aspectRatio: 1, symmetric: false,
                canvasWidth: 1000, canvasHeight: 1000)
        }
        let a = drag(0.099), b = drag(0.101)
        #expect(abs(a.width - b.width) < 0.002)
        #expect(a.width < b.width && a.x == crop.x && b.y == crop.y)
    }
}

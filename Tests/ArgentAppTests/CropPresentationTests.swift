import ArgentCore
import ArgentRoll
import Foundation
import Testing
@testable import ArgentApp

@Suite struct CropPresentationTests {
    @MainActor @Test func swappedAspectShortcutsKeepTheirPlaceAndCustomRatiosNeverSelectTheWrongPreset() {
        typealias Ratio = GeometrySettings.AspectRatio
        let original = CropPresetStrip.choices(for: .original)
        #expect(original == [.free, .original, .square, .fourByFive, .sixteenByNine])
        for ratio in original {
            let turned = CropPresetStrip.choices(for: ratio.swapped)
            #expect(turned.firstIndex(of: ratio.swapped) == original.firstIndex(of: ratio))
            #expect(Set(turned).count == original.count)
        }
        for ratio in [Ratio.threeByFour, .fiveBySeven, .custom(width: 12345, height: 23456)] {
            #expect(!CropPresetStrip.choices(for: ratio).contains(ratio))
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

    @Test func theStraightenRulerGivesSmallCorrectionsRoomAndRoundTripsEveryValue() {
        let ruler = AdjustmentSliderSpec.geometry(.straighten)
        #expect(ruler.fraction(of: 0) == 0.5)
        #expect(ruler.fraction(of: -45) == 0 && ruler.fraction(of: 45) == 1)
        #expect(ruler.fraction(of: 1) - 0.5 > 0.07)
        #expect(ruler.spoken(-15.45).hasSuffix("°"))
        #expect(ruler.arrowStep == 0.1 && ruler.step == 0.01)
        let roundTrips = (-4500...4500).allSatisfy { n in
            let value = Float(n) / 100
            return ruler.snapped(ruler.value(at: ruler.fraction(of: value))) == value
        }
        #expect(roundTrips)
        for control in GeometrySettings.Control.allCases where control != .straighten {
            let spec = AdjustmentSliderSpec.geometry(control)
            #expect(!spec.isStraighten)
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

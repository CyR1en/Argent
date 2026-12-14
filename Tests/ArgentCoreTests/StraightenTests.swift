import Foundation
import Testing
@testable import ArgentCore

@Suite struct StraightenTests {
    typealias Settings = GeometrySettings

    @Test func noPathDependenceOrExposedSamples() throws {
        for (width, height) in [(7008, 4672), (4000, 6000), (3480, 2320), (9504, 6336)] {
            for orientation in [Settings.Orientation.identity, .init(quarterTurns: 1, flipHorizontal: true)] {
                let original = try Settings(orientation: orientation)
                var edited = original
                for angle: Float in [0.01, 0.5, 5, 22.5, 45, 24, 1.25, -3, -45, -10, -0.01, 0] {
                    edited = try edited.straightened(to: angle, sourceWidth: width, sourceHeight: height)
                    #expect(edited == (try original.straightened(to: angle, sourceWidth: width, sourceHeight: height)))
                    let resolved = try ResolvedGeometry(edited, sourceWidth: width, sourceHeight: height)
                    #expect(resolved.resolvedSamplingOverflow == 0)
                    #expect(resolved.containsCrop(edited.crop))
                    #expect(abs(edited.crop.width - edited.crop.height) < 1e-6)
                    #expect(abs(edited.crop.midX - 0.5) < 1e-6 && abs(edited.crop.midY - 0.5) < 1e-6)
                    // Analytic upper bound for a centered same-aspect rectangle in a rotated source.
                    let radians = abs(Double(angle)) * .pi / 180
                    let fit = 1 / (cos(radians) + sin(radians) * Double(max(width, height)) / Double(min(width, height)))
                    #expect(abs(Double(edited.crop.width) - fit) * Double(min(width, height)) < 4)
                }
                #expect(edited == original)
            }
        }
    }

    @Test func restoreIntentAfterRoundTripAndDropItForANewTrim() throws {
        let request = try Settings(crop: .init(x: 0.04, y: 0.13, width: 0.88, height: 0.78), aspectLock: .free)
        func turn(_ settings: Settings, _ degrees: Float) throws -> Settings {
            try settings.straightened(to: degrees, sourceWidth: 6000, sourceHeight: 4000)
        }
        let turned = try turn(request, 32)
        #expect(turned.crop != request.crop && turned.straightenReference == request.crop)
        let saved = try JSONEncoder().encode(turned)
        let reopened = try JSONDecoder().decode(Settings.self, from: saved)
        #expect(reopened == turned)
        #expect(try turn(reopened, 0) == request)
        #expect(try turn(reopened.settingOrientation(.init(quarterTurns: 1)), 0) == request.settingOrientation(.init(quarterTurns: 1)))
        #expect(try turn(reopened.settingOrientation(.init(flipVertical: true)), 0) == request.settingOrientation(.init(flipVertical: true)))
        let trim = try Settings.CropRect(x: 0.34, y: 0.44, width: 0.25, height: 0.25)
        let revised = turned.settingCrop(trim)
        #expect(revised.straightenReference == nil)
        #expect(try turn(revised, 0).crop == trim)
        let off = turned.settingConstrainToImage(false)
        #expect(off.straightenReference == nil)
        #expect(try turn(off, 0).crop == turned.crop)
        #expect(try turn(.identity.settingConstrainToImage(false), 45).crop.isFull)
        #expect(turned.settingPerspective(try .init(vertical: 10)).straightenReference == nil)
        #expect(turned.ignoringInactiveState.straightenReference == nil)
    }

    @Test func aSavedReferenceCannotDistortThePreviewOrShrinkTheFrameOnReset() {
        for shape in ["{\"width\":0.9}", "{\"width\":0.3,\"height\":0.3}"] {
            let json = #"{"straighten":12,"crop":{"width":0.6,"height":0.6},"straightenReference":\#(shape)}"#
            #expect(throws: ManualDevelopmentError.self) {
                try JSONDecoder().decode(Settings.self, from: Data(json.utf8))
            }
        }
    }

    @Test func legacyManualCropIsNeverGuessedToBeAnAutomaticTrim() throws {
        let fit = try Settings(straighten: 12).constrained(sourceWidth: 7008, sourceHeight: 4672)
        let bytes = try JSONEncoder().encode(fit)
        #expect(!String(decoding: bytes, as: UTF8.self).contains("straightenReference"))
        let edit = try JSONDecoder().decode(Settings.self, from: bytes)
        #expect(try edit.straightened(to: 0, sourceWidth: 7008, sourceHeight: 4672).crop == edit.crop)
        let explicit = Settings.identity.settingCrop(edit.crop)
        #expect(try explicit.straightened(to: 12, sourceWidth: 7008, sourceHeight: 4672).straightenReference == nil)
    }

    @Test func fittedTurnOnAPerspectiveCorrectionRemainsCovered() throws {
        let photo = try Settings(perspective: .init(vertical: 28, horizontal: -8, scale: 104, offsetX: 4))
            .constrained(sourceWidth: 6000, sourceHeight: 4000)
        var edit = photo
        for angle: Float in [1, 9, 37, -30, -5, 0] {
            edit = try edit.straightened(to: angle, sourceWidth: 6000, sourceHeight: 4000)
            let resolved = try ResolvedGeometry(edit, sourceWidth: 6000, sourceHeight: 4000)
            #expect(resolved.containsCrop(edit.crop))
            #expect(resolved.resolvedSamplingOverflow == 0)
        }
        #expect(edit == photo)
    }

    /// A framing made at one angle under a warp can be uncovered at level. Level is then a fit like any other angle's: the
    /// framing is kept beside it, through a save, and comes back with the angle, however the turn got there.
    @Test func aFramingAWarpLeavesUncoveredAtLevelComesBackWithItsAngle() throws {
        func turn(_ settings: Settings, _ degrees: Float) throws -> Settings {
            try settings.straightened(to: degrees, sourceWidth: 6000, sourceHeight: 4000)
        }
        let framed = try Settings(straighten: 5, perspective: .init(vertical: 35, horizontal: 15, scale: 90, offsetX: -20))
            .constrained(sourceWidth: 6000, sourceHeight: 4000)
        #expect(framed.straightenReference == nil)
        let level = try turn(framed, 0)
        try #require(level.crop != framed.crop, "the warp leaves the framing uncovered at level")
        #expect(level.straightenReference == framed.crop)
        #expect(try ResolvedGeometry(level, sourceWidth: 6000, sourceHeight: 4000).containsCrop(level.crop))
        let reopened = try JSONDecoder().decode(Settings.self, from: JSONEncoder().encode(level))
        #expect(reopened == level)
        #expect(try turn(reopened, 5) == framed)
        for angle: Float in [-5, 2, 12] { #expect(try turn(level, angle) == turn(framed, angle)) }
    }

    /// A crop asked for by its rectangle is the framing, even where it is the one a turn had fitted: the turn taken back
    /// keeps it, where the same rectangle set in passing leaves the frame the turn began from to come back.
    @Test func aCropAskedForOnTheTurnsOwnFitIsKeptWhenTheTurnIsTakenBack() throws {
        let turned = try Settings.identity.straightened(to: 12, sourceWidth: 6000, sourceHeight: 4000)
        #expect(turned.straightenReference == .full)
        #expect(turned.settingCrop(turned.crop) == turned)
        #expect(try turned.settingCrop(turned.crop).straightened(to: 0, sourceWidth: 6000, sourceHeight: 4000).crop.isFull)
        let asked = turned.settingRequestedCrop(turned.crop)
        #expect(asked.straightenReference == nil && asked.crop == turned.crop)
        #expect(try asked.straightened(to: 0, sourceWidth: 6000, sourceHeight: 4000).crop == turned.crop)
    }

    @Test func turningAWideStripNeverSilentlyChangesItsProportions() throws {
        let strip = try Settings(crop: .init(x: 0, y: 0.4, width: 1, height: 0.05),
                                 aspectLock: .custom(width: 30, height: 1))
        #expect(throws: ManualDevelopmentError.self) {
            try strip.straightened(to: 45, sourceWidth: 6000, sourceHeight: 4000)
        }
    }

    @Test func aFreeOffCenterTrimRegainsItsExactBoundsAcrossTurns() throws {
        for origin: Float in [0, 0.125, 0.25] {
            let requested = try Settings(crop: .init(x: origin, y: 1 - origin - 0.625, width: 0.75, height: 0.625),
                                         aspectLock: .free)
            var edit = requested
            for angle: Float in [0.1, 30, -11, 45, 15, -35, 0] {
                edit = try edit.straightened(to: angle, sourceWidth: 4608, sourceHeight: 3072)
                let canvas = try ResolvedGeometry(edit, sourceWidth: 4608, sourceHeight: 3072)
                #expect(canvas.resolvedSamplingOverflow == 0)
                #expect(abs(edit.crop.width / edit.crop.height - 1.2) < 0.00001)
                #expect(edit == (try requested.straightened(to: angle, sourceWidth: 4608, sourceHeight: 3072)))
            }
            #expect(edit == requested)
        }
    }
}

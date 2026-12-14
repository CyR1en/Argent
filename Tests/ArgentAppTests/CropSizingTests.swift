import ArgentCore
import Foundation
import Testing
@testable import ArgentApp

@Suite struct CropSizingTests {
    private func sizing(_ settings: GeometrySettings) -> CropSizing {
        CropSizing(source: .init(width: 7008, height: 4672), settings: settings)
    }

    @Test func customRatiosAcceptPixelPairsAndRecognizeTheMatchingPreset() {
        #expect(CropSizing.customRatio(width: " 1920 ", height: "1080") == .sixteenByNine)
        #expect(CropSizing.customRatio(width: "1080", height: "1350") == .fourByFive)
        #expect(CropSizing.customRatio(width: "3419", height: "4274") == .custom(width: 3419, height: 4274))
        for invalid in ["", "0", "-5", "1.2", "100000", "width"] {
            #expect(CropSizing.customRatio(width: invalid, height: "1") == nil)
            #expect(CropSizing.customRatio(width: "1", height: invalid) == nil)
        }
    }

    @Test func switchingPresetsAndSwappingNeverConsumesAPreviousCrop() throws {
        for base in [GeometrySettings.identity, try .init(crop: .init(x: 0.2, y: 0.2, width: 0.6, height: 0.6))] {
            var edit = base
            for lock in GeometrySettings.AspectRatio.presets {
                edit = try sizing(edit).selecting(lock)
                let same = try sizing(sizing(edit).swapping()).swapping()
                #expect(CropInteraction.isFit(same.crop, edit.crop))
                #expect(same.aspectLock == edit.aspectLock)
                #expect(abs(max(edit.crop.width, edit.crop.height) - base.crop.width) < 1e-6)
                let ratio = try #require(lock.ratio(canvasWidth: 7008, canvasHeight: 4672))
                #expect(abs(Double(edit.crop.width) * 1.5 / Double(edit.crop.height) - ratio) < 1e-5)
            }
            #expect(CropInteraction.isFit(try sizing(edit).selecting(.original).crop, base.crop))
        }
        let fit = try GeometrySettings.identity.straightened(to: 15, sourceWidth: 7008, sourceHeight: 4672)
        let square = try sizing(fit).selecting(.square)
        #expect(sizing(square).pixels.width == sizing(square).pixels.height)
        let zero = try square.straightened(to: 0, sourceWidth: 7008, sourceHeight: 4672)
        #expect(sizing(zero).pixels == .init(width: 4672, height: 4672))
        #expect(throws: ManualDevelopmentError.self) { try sizing(fit).selecting(.custom(width: 1, height: 999)) }
    }

    @Test func exactSizingUsesNativePixelsAndHonorsLockAndOrientation() throws {
        let original = sizing(.identity)
        let smaller = try original.resized(.width, to: 4500)
        #expect(sizing(smaller).pixels == .init(width: 4500, height: 3000))
        #expect(smaller.crop.midX == 0.5 && smaller.crop.midY == 0.5)
        let free = try sizing(smaller).selecting(.free)
        let custom = try sizing(free).resized(.height, to: 1241)
        #expect(sizing(custom).pixels == .init(width: 4500, height: 1241))
        let portrait = try sizing(.identity.settingOrientation(.init(quarterTurns: 1))).resized(.height, to: 3900)
        #expect(sizing(portrait).pixels == .init(width: 2600, height: 3900))
        let wide = try original.selecting(.sixteenByNine)
        let resized = try sizing(wide).resized(.width, to: 1920)
        #expect(sizing(resized).pixels == .init(width: 1920, height: 1080))
        #expect(try sizing(resized).resized(.width, to: 1920) == resized)
        let atEdge = try GeometrySettings(crop: .init(x: 0, y: 0, width: 0.2, height: 0.2))
        let grown = try sizing(atEdge).resized(.width, to: 6000)
        #expect(grown.crop.x == 0 && grown.crop.y == 0 && sizing(grown).pixels == .init(width: 6000, height: 4000))
        // The narrowest free crop is 350.4 pixels wide and reads 350: its height can still be typed, its width left as it is.
        let narrow = try GeometrySettings(crop: .init(x: 0.4, y: 0.2, width: 0.05, height: 0.5), aspectLock: .free)
        #expect(sizing(narrow).pixels.width == 350)
        let taller = try sizing(narrow).resized(.height, to: 3000)
        #expect(taller.crop.width == narrow.crop.width && sizing(taller).pixels == .init(width: 350, height: 3000))
        let wider = try sizing(try .init(crop: .init(x: 0.2, y: 0.4, width: 0.5, height: 0.05), aspectLock: .free)).resized(.width, to: 5000)
        #expect(wider.crop.height == 0.05 && sizing(wider).pixels == .init(width: 5000, height: 234))
    }

    @Test func smallFramesReportTheSameMinimumAsTheRenderer() throws {
        let source = ARWLayout.Size(width: 192, height: 128)
        let edit = try GeometrySettings(crop: .init(width: 0.05, height: 0.1), aspectLock: .free)
        let sizing = CropSizing(source: source, settings: edit)
        let rendered = try ResolvedGeometry(edit, sourceWidth: source.width, sourceHeight: source.height)
        #expect(sizing.pixels == .init(width: rendered.outputWidth, height: rendered.outputHeight))
        #expect(sizing.pixels == .init(width: 16, height: 16))
        #expect(throws: ManualDevelopmentError.self) { try sizing.resized(.width, to: 14) }
    }

    @Test func invalidOrUnreachableDimensionsFailInsteadOfSilentlyCropping() throws {
        for width in [-1, 0, 100, 7009, Int.max] {
            #expect(throws: ManualDevelopmentError.self) { try sizing(.identity).resized(.width, to: width) }
        }
        let turned = try GeometrySettings.identity.straightened(to: 30, sourceWidth: 7008, sourceHeight: 4672)
        #expect(throws: ManualDevelopmentError.self) { try sizing(turned).resized(.width, to: 7008) }
        let cut = try sizing(turned).resized(.width, to: 3000)
        #expect(cut.straightenReference == nil && sizing(cut).pixels.width == 3000)
        #expect(try cut.straightened(to: 0, sourceWidth: 7008, sourceHeight: 4672).crop == cut.crop)
    }
}

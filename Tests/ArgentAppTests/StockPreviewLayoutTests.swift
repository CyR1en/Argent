import ArgentCore
@testable import ArgentRoll
import CoreGraphics
import Foundation
import Testing
@testable import ArgentApp

/// Where a sheet that is making a stock draws its preview, and at how many pixels (`StockPreviewLayout`): the pane's own, so the
/// picture is shown one to one on a whole device pixel and never a smaller render stretched.
@MainActor @Suite struct StockPreviewLayoutTests {
    private static func frame(portrait: Bool = false) -> Frame {
        var info = ARWFrameInfo()
        if portrait { info.orientation = .right }
        return Frame(id: 0, url: URL(fileURLWithPath: "/tmp/stock-preview/DSC1.ARW"), info: info)
    }

    private static func image(_ width: Int, _ height: Int) throws -> CGImage {
        let context = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                             space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        return try #require(context.makeImage())
    }

    /// The Stock Builder's pane, 473 by 437 points.
    private static let pane = CGSize(width: 473, height: 437)

    @Test func rendersAtThePanesOwnPixels() {
        let landscape = Self.frame(), portrait = Self.frame(portrait: true)
        let retina = StockPreviewLayout(pane: Self.pane, displayScale: 2)
        // As wide as the pane on a 2x display, where 800 pixels were stretched to it.
        #expect(retina.pixels(landscape) == 946 && retina.pixels(portrait) == 874)
        #expect(StockPreviewLayout(pane: Self.pane, displayScale: 1).pixels(landscape) == 473)
        // Zoomed, as many pixels as the zoomed picture covers.
        #expect(StockPreviewLayout(pane: Self.pane, zoom: 3, displayScale: 2).pixels(landscape) == 2838)
        #expect(StockPreviewLayout(pane: Self.pane, zoom: 1.5, displayScale: 2).pixels(portrait) == 1311)
        // Nothing to render for before the pane is laid out.
        #expect(StockPreviewLayout(pane: .zero, zoom: 2, displayScale: 2).pixels(landscape) == nil)
    }

    @Test func aDevelopKeepsTheUnzoomedRender() {
        let zoomed = StockPreviewLayout(pane: Self.pane, zoom: 3, displayScale: 2), frame = Self.frame()
        #expect(zoomed.renderPixels(frame, isDeveloping: false) == 2838)
        #expect(zoomed.renderPixels(frame, isDeveloping: true) == 946)
    }

    @Test func aPictureRenderedForThePaneIsDrawnOneToOneOnAWholePixel() throws {
        let frame = Self.frame()
        for scale: CGFloat in [1, 2] {
            for zoom: CGFloat in [1, 1.37, 2, 3] {
                let layout = StockPreviewLayout(pane: Self.pane, zoom: zoom, displayScale: scale)
                let pixels = try #require(layout.pixels(frame))
                // Apple's decoder gives a 3:2 raw's shorter side rounded up.
                let made = try Self.image(pixels, (2 * pixels + 2) / 3)
                let box = layout.box(frame, showing: made), corner = layout.corner(of: box), content = layout.content(for: box)
                #expect(box.width * scale == CGFloat(made.width) && box.height * scale == CGFloat(made.height))
                #expect((corner.x * scale).rounded() == corner.x * scale && (corner.y * scale).rounded() == corner.y * scale)
                // In the middle of what the pane leaves, to within a device pixel, and all of it within what scrolls.
                #expect(abs(corner.x - max(0, Self.pane.width - box.width) / 2) < 1 / scale)
                #expect(abs(corner.y - max(0, Self.pane.height - box.height) / 2) < 1 / scale)
                #expect(content.width >= Self.pane.width && content.height >= Self.pane.height)
                #expect(corner.x + box.width <= content.width && corner.y + box.height <= content.height)
            }
        }
    }

    /// The preview follows a moving control through a small draft of the stock, and shows the stock Save compiles once the
    /// controls rest (`StockBuilderSheet.compilePreview`).
    @Test func theDraftIsSmallAndTheFaithfulStockIsTheOneSaveCompiles() throws {
        let recipe = CustomStockSpec()
        let draft = try StockBuilderSheet.compilePreview(recipe, draftID: UUID(), base: nil)
        let faithful = try StockBuilderSheet.compilePreview(recipe, draftID: UUID(), base: nil, faithful: true)
        #expect(!StockBuilderSheet.isFaithfulDraft(recipe))
        #expect(draft.print.size == CustomStockCompiler.previewSize && faithful.print.size == CustomStockCompiler.saveSize)
        let saved = try CustomStockCompiler.compile(recipe, id: "user-saved", name: "Saved")
        #expect(faithful.print.values == saved.print.values && faithful.negative.values == saved.negative.values)
        #expect(faithful.exposurePerUnit == saved.exposurePerUnit)
    }

    @Test func aPictureRenderedForAnotherSizeIsScaledToTheBox() throws {
        let frame = Self.frame()
        let layout = StockPreviewLayout(pane: Self.pane, zoom: 2, displayScale: 2)
        // The last render while the zoom moves: scaled to the box a render for this zoom comes out at.
        let stale = try Self.image(946, 631)
        #expect(layout.box(frame, showing: stale) == CGSize(width: 946, height: 631))
        #expect(layout.box(frame, showing: nil) == CGSize(width: 946, height: 631))
        // A zoomed picture runs past the pane and scrolls from its corner.
        #expect(layout.corner(of: CGSize(width: 946, height: 631)) == .zero)
        #expect(layout.content(for: CGSize(width: 946, height: 631)) == CGSize(width: 946, height: 631))
    }
}

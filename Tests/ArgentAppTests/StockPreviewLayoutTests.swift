import ArgentCore
@testable import ArgentRoll
import CoreGraphics
import Foundation
import Testing
@testable import ArgentApp

/// Where the LUT import sheet draws its preview, and at how many pixels (`StockPreviewLayout`): the pane's own, so the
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

    /// The import sheet's pane.
    private static let pane = CGSize(width: 330, height: 300)

    @Test func aCroppedFilmRevealsNoUncroppedPreviewAfterTheFade() async throws {
        try await AutoDecisionStateTests.withRoll { fixture in
            let frame = Frame(id: 0, url: fixture.raw(0), info: .init())
            let snapshot = try #require(FrameHeaders.shared.current(frame))
            let jpeg = try Self.image(120, 80)
            let square = try #require(FilmPreviews.FilmPicture(image: Self.image(80, 80), snapshot: snapshot, correction: .identity))
            var layers = FilmLayers()
            #expect(layers.underlay(preview: jpeg) === jpeg)
            layers.outgoing = .preview(jpeg)
            layers.show(square, stock: nil)
            #expect(layers.underlay(preview: jpeg) === jpeg)
            layers.outgoing = nil
            #expect(layers.underlay(preview: jpeg) == nil)
            #expect(try layers.underlay(preview: Self.image(240, 160)) == nil)
            layers.discardIfStockChanged(to: nil)
            #expect(layers.underlay(preview: jpeg) === jpeg)
        }
    }

    @Test func aFailedRestoreRevealsTheCameraPreviewEvenMidFade() async throws {
        try await AutoDecisionStateTests.withRoll { fixture in
            let frame = Frame(id: 0, url: fixture.raw(0), info: .init())
            let snapshot = try #require(FrameHeaders.shared.current(frame))
            let preview = FilmRequest.StockKey(id: "custom", digest: "preview")
            let saved = FilmRequest.StockKey(id: "custom", digest: "saved")
            var layers = FilmLayers()
            let first = try #require(FilmPreviews.FilmPicture(image: Self.image(60, 40), snapshot: snapshot, correction: .identity))
            let second = try #require(FilmPreviews.FilmPicture(image: Self.image(120, 80), snapshot: snapshot, correction: .identity))
            layers.outgoing = .film(first)
            layers.show(second, stock: preview)

            // A failed resize of this stock keeps its picture. A different revision is another stock.
            layers.discardIfStockChanged(to: preview)
            #expect(layers.image === second.image && layers.outgoing?.image === first.image)
            #expect(layers.picture?.frame == snapshot.frame && layers.picture?.correction == second.correction)
            layers.discardIfStockChanged(to: saved)
            #expect(layers.picture == nil && layers.outgoing == nil)
        }
    }

    @Test func rendersAtThePanesOwnPixels() {
        let landscape = Self.frame(), portrait = Self.frame(portrait: true)
        let retina = StockPreviewLayout(pane: Self.pane, displayScale: 2)
        // As wide as the pane on a 2x display, where 800 pixels were scaled to it.
        #expect(retina.pixels(landscape) == 660 && retina.pixels(portrait) == 600)
        #expect(StockPreviewLayout(pane: Self.pane, displayScale: 1).pixels(landscape) == 330)
        // Nothing to render for before the pane is laid out.
        #expect(StockPreviewLayout(pane: .zero, displayScale: 2).pixels(landscape) == nil)
    }

    @Test func aPictureRenderedForThePaneIsDrawnOneToOneOnAWholePixel() throws {
        for scale: CGFloat in [1, 2] {
            for frame in [Self.frame(), Self.frame(portrait: true)] {
                let layout = StockPreviewLayout(pane: Self.pane, displayScale: scale)
                let pixels = try #require(layout.pixels(frame))
                // Apple's decoder gives a 3:2 raw's shorter side rounded up.
                let short = (2 * pixels + 2) / 3
                let made = try frame.info.isPortrait ? Self.image(short, pixels) : Self.image(pixels, short)
                let box = layout.box(frame, showing: made), corner = layout.corner(of: box)
                #expect(box.width * scale == CGFloat(made.width) && box.height * scale == CGFloat(made.height))
                #expect((corner.x * scale).rounded() == corner.x * scale && (corner.y * scale).rounded() == corner.y * scale)
                // In the middle of what the pane leaves, to within a device pixel, and all of it inside the pane.
                #expect(abs(corner.x - (Self.pane.width - box.width) / 2) < 1 / scale)
                #expect(abs(corner.y - (Self.pane.height - box.height) / 2) < 1 / scale)
                #expect(corner.x + box.width <= Self.pane.width && corner.y + box.height <= Self.pane.height)
            }
        }
    }

    @Test func aPictureRenderedForAnotherSizeIsScaledToTheBox() throws {
        let frame = Self.frame()
        let layout = StockPreviewLayout(pane: Self.pane, displayScale: 2)
        // A raw smaller than the pane's pixels: scaled to the box a render for them comes out at.
        let small = try Self.image(300, 200)
        #expect(layout.box(frame, showing: small) == CGSize(width: 330, height: 220))
        #expect(layout.box(frame, showing: nil) == CGSize(width: 330, height: 220))
    }
}

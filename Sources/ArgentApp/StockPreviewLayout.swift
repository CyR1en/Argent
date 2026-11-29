import ArgentRoll
import SwiftUI

/// Where the LUT import sheet draws its preview of a frame, and at how many pixels: fitted in the sheet's `pane`, as the frame
/// view fits its own (`FrameLayout`). A picture rendered for those pixels is drawn at its own size with its corner on a device
/// pixel, so its pixels are the display's, one to one. A picture rendered at one fixed size and scaled to the pane is
/// resampled, and soft. The Stock Builder shows its frame in the workspace instead, by the frame view's own layout
/// (`StockBuilderStage`).
struct StockPreviewLayout: Equatable {
    var pane: CGSize
    var displayScale: CGFloat

    private var fitted: FrameLayout { FrameLayout(area: pane, displayScale: displayScale) }

    /// The picture's longer side in pixels as it is drawn; `nil` until the pane is laid out.
    func pixels(_ frame: Frame) -> Int? {
        pane.width >= 1 && pane.height >= 1 ? fitted.pixels(frame) : nil
    }

    /// The picture's size in points. `image`, when it was rendered for these pixels, is drawn at its own size; any other, a raw
    /// smaller than the pane's pixels, is scaled to the box a render for them comes out at.
    func box(_ frame: Frame, showing image: CGImage?) -> CGSize {
        let pixels = fitted.pixels(frame)
        if let image, max(image.width, image.height) == pixels {
            return CGSize(width: CGFloat(image.width) / displayScale, height: CGFloat(image.height) / displayScale)
        }
        return fitted.box(frame, pixels: pixels)
    }

    /// The picture's top-left corner in a pane it does not fill: the middle, moved to a whole device pixel. A corner a fraction of
    /// a pixel off would have the picture resampled (`FrameLayout.center`).
    func corner(of box: CGSize) -> CGPoint {
        func whole(_ free: CGFloat) -> CGFloat { (max(0, free) / 2 * displayScale).rounded(.down) / displayScale }
        return CGPoint(x: whole(pane.width - box.width), y: whole(pane.height - box.height))
    }
}

/// A sheet's preview picture, as the frame view draws its own: at the display's scale, and resampled well where it is scaled.
struct StockPreviewPicture: View {
    let image: CGImage
    let displayScale: CGFloat

    var body: some View {
        Image(decorative: image, scale: displayScale)
            .resizable()
            .interpolation(.high)
            .aspectRatio(contentMode: .fit)
    }
}

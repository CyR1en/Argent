import ArgentRoll
import SwiftUI

struct StockPreviewLayout: Equatable {
    var pane: CGSize
    var displayScale: CGFloat

    private var fitted: FrameLayout { FrameLayout(area: pane, displayScale: displayScale) }

    func pixels(_ frame: Frame) -> Int? {
        pane.width >= 1 && pane.height >= 1 ? fitted.pixels(frame) : nil
    }

    func box(_ frame: Frame, showing image: CGImage?) -> CGSize {
        let pixels = fitted.pixels(frame)
        if let image, max(image.width, image.height) == pixels {
            return CGSize(width: CGFloat(image.width) / displayScale, height: CGFloat(image.height) / displayScale)
        }
        return fitted.box(frame, pixels: pixels)
    }

    func corner(of box: CGSize) -> CGPoint {
        func whole(_ free: CGFloat) -> CGFloat { (max(0, free) / 2 * displayScale).rounded(.down) / displayScale }
        return CGPoint(x: whole(pane.width - box.width), y: whole(pane.height - box.height))
    }
}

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

import ArgentAgent
import ArgentCore
import CoreGraphics
import CoreText
import Foundation

actor AgentSheetComposer {
    struct Sample: Sendable {
        let size: AgentValue
        let measurements: AgentValue
    }

    struct Tile: Sendable {
        let image: CGImage
        let sample: Sample
    }

    struct Picture: Sendable {
        let size: AgentValue
        let jpeg: Data
    }

    private static let gutter = 8
    private static let labelHeight = 26
    private let side: Int
    private let columns: Int
    private let width: Int
    private let height: Int
    private let canvas: CGContext

    init(count: Int, columns: Int, side: Int) throws {
        self.columns = columns
        self.side = side
        let rows = (count + columns - 1) / columns
        width = columns * side + (columns + 1) * Self.gutter
        height = rows * (side + Self.labelHeight) + (rows + 1) * Self.gutter
        guard let canvas = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                     bytesPerRow: 0, space: OutputSpace.sRGB.colorSpace,
                                     bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)
        else { throw AgentCode.previewUnavailable }
        canvas.interpolationQuality = .none
        canvas.setFillColor(red: 0.08, green: 0.08, blue: 0.08, alpha: 1)
        canvas.fill(CGRect(x: 0, y: 0, width: width, height: height))
        self.canvas = canvas
    }

    func prepare(_ rendered: AgentFrameLook.Rendered) throws -> Tile {
        // Keep P05's lease until we have copied the pixels into our own bitmap.
        defer { withExtendedLifetime(rendered.retained) {} }
        try Task.checkCancellation()
        let image = rendered.image
        let longSide = min(side, max(image.width, image.height))
        guard let measurement = FrameMeasurements.measure(image, printLimits: rendered.limits),
              let copy = AgentFrameLook.resized(image, longSide: longSide)
        else { throw AgentCode.previewUnavailable }
        return Tile(image: copy, sample: Sample(size: AgentFrameLook.size(image.width, image.height),
                    measurements: AgentFrameLook.measurements(measurement, region: AgentFrameLook.Crop.full)))
    }

    func add(_ tile: Tile, at index: Int, label: String) {
        let cell = cell(at: index)
        let w = tile.image.width, h = tile.image.height
        canvas.saveGState()
        canvas.setBlendMode(.copy)
        canvas.draw(tile.image, in: CGRect(x: Int(cell.minX) + (side - w) / 2, y: Int(cell.minY) + (side - h) / 2,
                                           width: w, height: h))
        canvas.restoreGState()
        drawLabel(label, below: cell)
    }

    func addPlaceholder(at index: Int, label: String) {
        let cell = cell(at: index)
        canvas.setFillColor(red: 0.14, green: 0.14, blue: 0.14, alpha: 1)
        canvas.fill(cell)
        drawLabel(label, below: cell)
    }

    func picture(limit: Int) throws -> Picture? {
        guard let full = canvas.makeImage() else { throw AgentCode.previewUnavailable }
        let fullSide = max(width, height)
        for side in [fullSide, fullSide * 3 / 4, fullSide / 2] {
            try Task.checkCancellation()
            let output = side == fullSide ? full : AgentFrameLook.resized(full, longSide: side)
            guard let output, let jpeg = AgentPreviewEncoder.encode(output) else { throw AgentCode.previewUnavailable }
            if jpeg.count <= limit {
                return Picture(size: AgentFrameLook.size(output.width, output.height), jpeg: jpeg)
            }
        }
        return nil
    }

    private func cell(at index: Int) -> CGRect {
        let x = Self.gutter + index % columns * (side + Self.gutter)
        let top = Self.gutter + index / columns * (side + Self.labelHeight + Self.gutter)
        return CGRect(x: x, y: height - top - side, width: side, height: side)
    }

    private func drawLabel(_ label: String, below cell: CGRect) {
        let attributes: [NSAttributedString.Key: Any] = [
            .init(kCTFontAttributeName as String): CTFontCreateWithName("Menlo-Bold" as CFString, 16, nil),
            .init(kCTForegroundColorAttributeName as String): CGColor(gray: 0.96, alpha: 1),
        ]
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: label, attributes: attributes))
        canvas.textPosition = CGPoint(x: cell.minX + 2, y: cell.minY - 19)
        CTLineDraw(line, canvas)
    }
}

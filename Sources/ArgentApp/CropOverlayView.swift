import ArgentCore
import ArgentRoll
import SwiftUI
import simd

struct CropOverlayView: View {
    let frame: Frame
    let geometry: FrameGeometry
    let nativeLongSide: Int?
    var image: CGImage? = nil
    @Environment(RollModel.self) private var model

    var body: some View {
        let settings = model.geometrySettings(for: frame)
        let editor = model.cropEditor
        let crop = CropInteraction.cropRectInArea(settings.crop, picture: geometry.picture)
        let visibleCrop = crop.intersection(CGRect(origin: .zero, size: geometry.area))
        let grid: CropGridMode = editor.gridMode == .off && editor.isDragging ? .thirds : editor.gridMode
        let tool = editor.activeTool, levelLine = editor.levelLine, selectedGuide = editor.selectedGuide
        let pendingGuide = editor.pendingFirstGuide, draftGuide = editor.draftGuide
        let (sourceWidth, sourceHeight) = FrameAspect.sourceDimensions(for: frame, nativeLongSide: nativeLongSide)
        let resolved = try? ResolvedGeometry(settings, sourceWidth: sourceWidth, sourceHeight: sourceHeight, applyCrop: false)
        let quadActive = CropInteraction.isQuadToolActive(tool: tool, settings: settings)
        ZStack {
            Canvas { context, size in
                if tool == .quad, case .quad(let quad) = settings.warpMode {
                    drawQuad(quad, context: context)
                    return
                }
                var scrim = Path(CGRect(origin: .zero, size: size))
                scrim.addRect(crop)
                context.fill(scrim, with: .color(.black.opacity(0.55)), style: FillStyle(eoFill: true))
                drawGrid(grid, in: crop, context: context)
                drawCropFrame(crop, context: context)

                if let line = levelLine {
                    drawLine(from: geometry.point(forNormalized: line.start), to: geometry.point(forNormalized: line.end),
                             color: .white, handleSize: 6, context: context)
                }
                if case .guided(let guides) = settings.warpMode {
                    for (index, guide) in guides.enumerated() {
                        drawGuide(guide, selected: selectedGuide == index, resolved: resolved, context: context)
                    }
                } else if tool == .guided, let guide = pendingGuide {
                    drawGuide(guide, selected: selectedGuide == 0, resolved: resolved, context: context)
                }
                if tool == .guided, let draft = draftGuide {
                    drawLine(from: areaPoint(draft.start), to: areaPoint(draft.end), color: .accentColor,
                             handleSize: 9, context: context)
                }
            }
            if !quadActive, let angle = editor.straightenAnglePill, !visibleCrop.isNull {
                Text(String(format: "%+.2f°", Double(angle)))
                    .font(Graphite.Typeface.number)
                    .foregroundStyle(.white)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(.black.opacity(0.76), in: Capsule())
                    .position(x: visibleCrop.midX, y: max(14, min(crop.minY + 18, geometry.area.height - 14)))
            }
            if tool == .guided, let point = editor.loupePoint, let image {
                loupe(image, at: point)
            }
        }
        .frame(width: geometry.area.width, height: geometry.area.height)
        .clipped()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func drawCropFrame(_ crop: CGRect, context: GraphicsContext) {
        let outline = Path(crop)
        context.stroke(outline, with: .color(.black.opacity(0.8)), lineWidth: 2.5)
        context.stroke(outline, with: .color(.white), lineWidth: 1)

        var handles = Path()
        let bracket = min(18, min(crop.width, crop.height) / 2)
        for (corner, dx, dy) in [
            (CGPoint(x: crop.minX, y: crop.minY), bracket, bracket),
            (CGPoint(x: crop.maxX, y: crop.minY), -bracket, bracket),
            (CGPoint(x: crop.maxX, y: crop.maxY), -bracket, -bracket),
            (CGPoint(x: crop.minX, y: crop.maxY), bracket, -bracket),
        ] {
            handles.move(to: CGPoint(x: corner.x, y: corner.y + dy))
            handles.addLine(to: corner)
            handles.addLine(to: CGPoint(x: corner.x + dx, y: corner.y))
        }
        let barX = min(10, crop.width / 2), barY = min(10, crop.height / 2)
        for y in [crop.minY, crop.maxY] {
            handles.move(to: CGPoint(x: crop.midX - barX, y: y))
            handles.addLine(to: CGPoint(x: crop.midX + barX, y: y))
        }
        for x in [crop.minX, crop.maxX] {
            handles.move(to: CGPoint(x: x, y: crop.midY - barY))
            handles.addLine(to: CGPoint(x: x, y: crop.midY + barY))
        }
        context.stroke(handles, with: .color(.black.opacity(0.8)), lineWidth: 4.5)
        context.stroke(handles, with: .color(.white), lineWidth: 3)
    }

    private func drawGrid(_ mode: CropGridMode, in crop: CGRect, context: GraphicsContext) {
        let divisions: [CGFloat]
        switch mode {
        case .thirds: divisions = [1.0 / 3, 2.0 / 3]
        case .golden: divisions = [0.381966, 0.618034]
        case .alignment: divisions = (1..<6).map { CGFloat($0) / 6 }
        case .diagonal: divisions = []
        case .off: return
        }
        var lines = Path()
        for fraction in divisions {
            let x = crop.minX + fraction * crop.width, y = crop.minY + fraction * crop.height
            lines.move(to: CGPoint(x: x, y: crop.minY))
            lines.addLine(to: CGPoint(x: x, y: crop.maxY))
            lines.move(to: CGPoint(x: crop.minX, y: y))
            lines.addLine(to: CGPoint(x: crop.maxX, y: y))
        }
        if mode == .diagonal {
            let length = min(crop.width, crop.height)
            lines.move(to: CGPoint(x: crop.minX, y: crop.minY))
            lines.addLine(to: CGPoint(x: crop.maxX, y: crop.maxY))
            lines.move(to: CGPoint(x: crop.maxX, y: crop.minY))
            lines.addLine(to: CGPoint(x: crop.minX, y: crop.maxY))
            if crop.width != crop.height {
                lines.move(to: CGPoint(x: crop.minX, y: crop.minY))
                lines.addLine(to: CGPoint(x: crop.minX + length, y: crop.minY + length))
                lines.move(to: CGPoint(x: crop.maxX, y: crop.minY))
                lines.addLine(to: CGPoint(x: crop.maxX - length, y: crop.minY + length))
                lines.move(to: CGPoint(x: crop.maxX, y: crop.maxY))
                lines.addLine(to: CGPoint(x: crop.maxX - length, y: crop.maxY - length))
                lines.move(to: CGPoint(x: crop.minX, y: crop.maxY))
                lines.addLine(to: CGPoint(x: crop.minX + length, y: crop.maxY - length))
            }
        }
        var clipped = context
        clipped.clip(to: Path(crop))
        clipped.stroke(lines, with: .color(.black.opacity(0.45)), lineWidth: 1.6)
        clipped.stroke(lines, with: .color(.white.opacity(0.6)), lineWidth: 0.65)
    }

    private func areaPoint(_ point: MaskPoint) -> CGPoint {
        geometry.point(forNormalized: CGPoint(x: CGFloat(point.x), y: CGFloat(point.y)))
    }

    private func drawGuide(_ guide: GeometrySettings.GuideLine, selected: Bool, resolved: ResolvedGeometry?, context: GraphicsContext) {
        guard let start = CropInteraction.displayGuidePoint(guide.start, resolved: resolved),
              let end = CropInteraction.displayGuidePoint(guide.end, resolved: resolved) else { return }
        drawLine(from: areaPoint(start), to: areaPoint(end), color: selected ? .accentColor : .white,
                 handleSize: 9, context: context)
    }

    private func drawLine(from start: CGPoint, to end: CGPoint, color: Color, handleSize: CGFloat, context: GraphicsContext) {
        var line = Path()
        line.move(to: start)
        line.addLine(to: end)
        context.stroke(line, with: .color(.black.opacity(0.85)), lineWidth: 3)
        context.stroke(line, with: .color(color), lineWidth: 1.3)
        drawHandle(at: start, diameter: handleSize, color: color, context: context)
        drawHandle(at: end, diameter: handleSize, color: color, context: context)
    }

    private func drawHandle(at center: CGPoint, diameter: CGFloat, color: Color, context: GraphicsContext) {
        let rect = CGRect(x: center.x - diameter / 2, y: center.y - diameter / 2, width: diameter, height: diameter)
        let dot = Path(ellipseIn: rect)
        context.stroke(dot, with: .color(.black.opacity(0.85)), lineWidth: 2)
        context.fill(dot, with: .color(color))
    }

    private func drawQuad(_ quad: GeometrySettings.CornerQuad, context: GraphicsContext) {
        let topLeft = areaPoint(quad.topLeft), topRight = areaPoint(quad.topRight)
        let bottomLeft = areaPoint(quad.bottomLeft), bottomRight = areaPoint(quad.bottomRight)
        var perimeter = Path()
        perimeter.addLines([topLeft, topRight, bottomRight, bottomLeft])
        perimeter.closeSubpath()
        context.stroke(perimeter, with: .color(.black.opacity(0.8)), lineWidth: 3)
        context.stroke(perimeter, with: .color(.white), lineWidth: 1.2)

        context.stroke(quadGrid(quad), with: .color(.white.opacity(0.5)), lineWidth: 0.8)

        for corner in [topLeft, topRight, bottomRight, bottomLeft] {
            drawHandle(at: corner, diameter: 10, color: .white, context: context)
        }
    }

    private func quadGrid(_ quad: GeometrySettings.CornerQuad) -> Path {
        let points = quad.corners.map { SIMD3(Double($0.x), Double($0.y), 1) }
        let top = cross(points[0], points[1]), bottom = cross(points[3], points[2])
        let left = cross(points[0], points[3]), right = cross(points[1], points[2])
        let horizontal = cross(top, bottom), vertical = cross(left, right)
        let horizon = normalize(cross(horizontal, vertical))
        // Interpolate thirds in rectified space using the endpoints' projective depths.
        func division(_ fraction: Double, from start: SIMD3<Double>, to end: SIMD3<Double>) -> SIMD3<Double> {
            start * ((1 - fraction) * dot(horizon, end)) + end * (fraction * dot(horizon, start))
        }
        func location(_ point: SIMD3<Double>) -> CGPoint {
            guard abs(point.z) > 1e-9 else { return .zero }
            return geometry.point(forNormalized: CGPoint(x: point.x / point.z, y: point.y / point.z))
        }
        var grid = Path()
        for fraction in [1.0 / 3, 2.0 / 3] {
            let row = cross(division(fraction, from: points[0], to: points[3]), horizontal)
            let column = cross(division(fraction, from: points[0], to: points[1]), vertical)
            grid.move(to: location(cross(row, left)))
            grid.addLine(to: location(cross(row, right)))
            grid.move(to: location(cross(column, top)))
            grid.addLine(to: location(cross(column, bottom)))
        }
        return grid
    }

    private func loupe(_ image: CGImage, at normalized: CGPoint) -> some View {
        let diameter: CGFloat = 88, radius = diameter / 2, offset: CGFloat = 64
        let point = geometry.point(forNormalized: normalized)
        let centerX = min(max(point.x, radius), max(radius, geometry.area.width - radius))
        let y = point.y - offset >= radius ? point.y - offset : point.y + offset
        let centerY = min(max(y, radius), max(radius, geometry.area.height - radius))
        return Canvas { context, size in
            let border = Path(ellipseIn: CGRect(origin: .zero, size: size).insetBy(dx: 1, dy: 1))
            var lens = context
            lens.clip(to: border)
            lens.fill(border, with: .color(.black))
            let width = 2.5 * geometry.picture.width, height = 2.5 * geometry.picture.height
            lens.draw(Image(decorative: image, scale: 1).interpolation(.none),
                      in: CGRect(x: radius - normalized.x * width, y: radius - normalized.y * height, width: width, height: height))
            var crosshair = Path()
            crosshair.move(to: CGPoint(x: radius - 8, y: radius))
            crosshair.addLine(to: CGPoint(x: radius + 8, y: radius))
            crosshair.move(to: CGPoint(x: radius, y: radius - 8))
            crosshair.addLine(to: CGPoint(x: radius, y: radius + 8))
            context.stroke(crosshair, with: .color(.black.opacity(0.8)), lineWidth: 2)
            context.stroke(crosshair, with: .color(.white), lineWidth: 0.75)
            context.stroke(border, with: .color(.black), lineWidth: 2)
            context.stroke(border, with: .color(.white), lineWidth: 1)
        }
        .frame(width: diameter, height: diameter)
        .position(x: centerX, y: centerY)
    }
}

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
        let handle = editor.activeHandle
        let aligning = editor.isAdjustingAngle || handle == .rotate || editor.levelLine != nil
        let grid = editor.gridMode
        let tool = editor.activeTool, levelLine = editor.levelLine, selectedGuide = editor.selectedGuide
        let pendingGuide = editor.pendingFirstGuide, draftGuide = editor.draftGuide
        let source = model.cropSourceSize(for: frame, nativeLongSide: nativeLongSide)
        let resolved = try? ResolvedGeometry(settings, sourceWidth: source.width, sourceHeight: source.height, applyCrop: false)
        let pixels = model.nativeCropSize(for: frame).map { CropSizing(source: $0, settings: settings).pixels }
        let readout = measurement(editor: editor, settings: settings, pixels: pixels, aligning: aligning)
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
                if aligning && grid != .off {
                    drawAlignmentGrid(in: crop, context: context)
                } else {
                    drawGrid(grid, in: crop, context: context)
                }
                drawCropFrame(crop, active: handle, context: context)

                if let line = levelLine {
                    let start = geometry.point(forNormalized: line.start), end = geometry.point(forNormalized: line.end)
                    drawLevel(from: start, to: end, context: context)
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
            if !quadActive, let readout, !visibleCrop.isNull {
                Text(verbatim: readout)
                    .font(.system(size: 13, weight: .medium).monospacedDigit())
                    .foregroundStyle(.white)
                    .padding(.horizontal, 11)
                    .padding(.vertical, 6)
                    .background(.black.opacity(0.78), in: Capsule())
                    .overlay { Capsule().strokeBorder(.white.opacity(0.22)) }
                    .position(x: max(84, min(visibleCrop.midX, geometry.area.width - 84)),
                              y: visibleCrop.minY > 38 ? visibleCrop.minY - 21 : min(visibleCrop.minY + 24, geometry.area.height - 16))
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

    private func measurement(editor: CropEditor, settings: GeometrySettings, pixels: CropSizing.Size?, aligning: Bool) -> String? {
        if aligning {
            let angle = editor.straightenAnglePill ?? settings.straighten
            return AdjustmentSliderSpec.geometry(.straighten).spoken(angle)
        }
        guard let pixels, editor.isDragging else { return nil }
        switch editor.activeHandle {
        case .topLeft, .topRight, .bottomLeft, .bottomRight, .top, .bottom, .left, .right:
            return "\(pixels.width) × \(pixels.height) px"
        default: return nil
        }
    }

    private func drawLevel(from start: CGPoint, to end: CGPoint, context: GraphicsContext) {
        let horizontal = abs(end.x - start.x) >= abs(end.y - start.y)
        let target = horizontal ? CGPoint(x: end.x, y: start.y) : CGPoint(x: start.x, y: end.y)
        var guide = Path()
        guide.move(to: start)
        guide.addLine(to: target)
        guide.addLine(to: end)
        context.stroke(guide, with: .color(.black.opacity(0.6)), style: StrokeStyle(lineWidth: 2, dash: [4, 3]))
        context.stroke(guide, with: .color(.white), style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
        drawLine(from: start, to: end, color: Graphite.selection, handleSize: 8, context: context)
    }

    private func drawAlignmentGrid(in crop: CGRect, context: GraphicsContext) {
        let step = max(36, min(crop.width, crop.height) / 12)
        var guides = Path(), axes = Path()
        for i in 0...Int(crop.width / (2 * step)) {
            for x in i == 0 ? [crop.midX] : [crop.midX - CGFloat(i) * step, crop.midX + CGFloat(i) * step] {
                let ends = [CGPoint(x: x, y: crop.minY), CGPoint(x: x, y: crop.maxY)]
                if i == 0 { axes.addLines(ends) } else { guides.addLines(ends) }
            }
        }
        for i in 0...Int(crop.height / (2 * step)) {
            for y in i == 0 ? [crop.midY] : [crop.midY - CGFloat(i) * step, crop.midY + CGFloat(i) * step] {
                let ends = [CGPoint(x: crop.minX, y: y), CGPoint(x: crop.maxX, y: y)]
                if i == 0 { axes.addLines(ends) } else { guides.addLines(ends) }
            }
        }
        context.stroke(guides, with: .color(.black.opacity(0.38)), lineWidth: 1.5)
        context.stroke(guides, with: .color(.white.opacity(0.66)), lineWidth: 0.65)
        context.stroke(axes, with: .color(.black.opacity(0.48)), lineWidth: 2)
        context.stroke(axes, with: .color(.white.opacity(0.88)), lineWidth: 1)
    }

    private func drawCropFrame(_ crop: CGRect, active: CropHandle?, context: GraphicsContext) {
        let outline = Path(crop)
        context.stroke(outline, with: .color(.black.opacity(0.8)), lineWidth: 2.5)
        context.stroke(outline, with: .color(.white), lineWidth: 1)

        var handles = Path(), selected = Path()
        let bracket = min(18, min(crop.width, crop.height) / 5)
        for (handle, corner, dx, dy) in [
            (CropHandle.topLeft, CGPoint(x: crop.minX, y: crop.minY), bracket, bracket),
            (.topRight, CGPoint(x: crop.maxX, y: crop.minY), -bracket, bracket),
            (.bottomRight, CGPoint(x: crop.maxX, y: crop.maxY), -bracket, -bracket),
            (.bottomLeft, CGPoint(x: crop.minX, y: crop.maxY), bracket, -bracket),
        ] {
            let points = [CGPoint(x: corner.x, y: corner.y + dy), corner, CGPoint(x: corner.x + dx, y: corner.y)]
            handles.addLines(points)
            if active == handle { selected.addLines(points) }
        }
        let barX = min(10, crop.width / 8), barY = min(10, crop.height / 8)
        for (handle, y) in [(CropHandle.top, crop.minY), (.bottom, crop.maxY)] {
            let points = [CGPoint(x: crop.midX - barX, y: y), CGPoint(x: crop.midX + barX, y: y)]
            handles.addLines(points)
            if active == handle { selected.addLines(points) }
        }
        for (handle, x) in [(CropHandle.left, crop.minX), (.right, crop.maxX)] {
            let points = [CGPoint(x: x, y: crop.midY - barY), CGPoint(x: x, y: crop.midY + barY)]
            handles.addLines(points)
            if active == handle { selected.addLines(points) }
        }
        context.stroke(handles, with: .color(.black.opacity(0.8)), lineWidth: 4.5)
        context.stroke(handles, with: .color(.white), lineWidth: 3)
        context.stroke(selected, with: .color(Graphite.selection), lineWidth: 4)
    }

    private func drawGrid(_ mode: CropGridMode, in crop: CGRect, context: GraphicsContext) {
        guard mode != .off else { return }
        let lines = mode.lines(in: crop)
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

extension CropGridMode {
    /// The inspector miniature and the on-canvas guide use the same proportions.
    func lines(in crop: CGRect) -> Path {
        let divisions: [CGFloat]
        switch self {
        case .thirds: divisions = [1.0 / 3, 2.0 / 3]
        case .golden: divisions = [0.381966, 0.618034]
        case .alignment: divisions = (1..<6).map { CGFloat($0) / 6 }
        case .diagonal: divisions = []
        case .off: return Path()
        }
        var lines = Path()
        for fraction in divisions {
            let x = crop.minX + fraction * crop.width, y = crop.minY + fraction * crop.height
            lines.move(to: CGPoint(x: x, y: crop.minY))
            lines.addLine(to: CGPoint(x: x, y: crop.maxY))
            lines.move(to: CGPoint(x: crop.minX, y: y))
            lines.addLine(to: CGPoint(x: crop.maxX, y: y))
        }
        if self == .diagonal {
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
        return lines
    }
}

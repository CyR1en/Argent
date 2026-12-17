import ArgentCore
import ArgentRoll
import SwiftUI

@MainActor protocol RemoveCommands: AnyObject {
    func removeBrush(_ event: MaskCanvasEvent, on frame: Frame)
    func setRemoveSnapsToObject(_ snaps: Bool)
    func commitRemoval(on frame: Frame)
    func cancelRemoval(_ id: UUID, on frame: Frame)
    func setRemoval(_ id: UUID, isOn: Bool, on frame: Frame)
    func setRemoval(_ id: UUID, includesEffects: Bool, on frame: Frame)
    func remakeRemoval(_ id: UUID, better: Bool, on frame: Frame)
    func deleteRemoval(_ id: UUID, on frame: Frame)
    func resetRemovals(for frame: Frame)
    func showRemovalFace(_ id: UUID, on frame: Frame)
}

extension RollModel: RemoveCommands {}

@MainActor enum RemovePhotograph {
    static func frame(_ model: RollModel) -> Frame? {
        model.workspacePage == .roll && model.isAdjustmentsShown && model.openAdjustSection == .remove ? model.shownFrame : nil
    }

    static func canRemove(on frame: Frame, model: RollModel) -> Bool {
        model.remove.selection.canRemove && model.canAdjust(frame)
    }

    static func escape(_ model: RollModel) -> Bool {
        guard let frame = frame(model) else { return false }
        let selection = model.remove.selection
        if selection.coverage != nil || !selection.stroke.isEmpty || selection.isSnapping {
            model.clearRemoveSelection()
            return true
        }
        return model.cancelNewestRemoval(on: frame)
    }

    nonisolated static func brushRadius(size: Double) -> CGFloat {
        let range = MaskSpace.brushRadiusRange
        return CGFloat(min(Double(range.upperBound), max(Double(range.lowerBound), size / 200)))
    }

    /// A size the slider or a key came to, in the slider's own tenths: a `Float`'s 4.1 is a little off as a `Double`.
    nonisolated static func size(_ value: Float) -> Double {
        (Double(value) * 10).rounded() / 10
    }
}

extension AdjustmentSliderSpec {
    static let removeBrushSize: AdjustmentSliderSpec = {
        var spec = AdjustmentSliderSpec.brushSize
        spec.defaultValue = 4
        return spec
    }()
}

enum RemovalArrival {
    static let seconds = 0.15

    static var animation: Animation { Graphite.Motion.ease(seconds) }

    static func isOne(from old: DevelopSettings?, to new: DevelopSettings) -> Bool {
        guard let old else { return false }
        return old.lens.removals.renderDigest != new.lens.removals.renderDigest
    }
}

enum RemoveOverlayGeometry {
    static func rect(of fractions: CGRect, in geometry: FrameGeometry) -> CGRect {
        let picture = geometry.picture
        return CGRect(x: picture.minX + fractions.minX * picture.width, y: picture.minY + fractions.minY * picture.height,
                      width: fractions.width * picture.width, height: fractions.height * picture.height)
    }

    static func points(of stroke: [CGPoint], in geometry: FrameGeometry) -> [CGPoint] {
        stroke.map(geometry.point(forSourceNormalized:))
    }

    static func strokeWidth(size: Double, in geometry: FrameGeometry) -> CGFloat {
        2 * RemovePhotograph.brushRadius(size: size) * geometry.sourceLongSideScale()
    }

    static func filmSide(of geometry: FrameGeometry, neutralWidth: CGFloat?) -> CGRect {
        let picture = geometry.picture, neutral = min(max(neutralWidth ?? 0, 0), picture.width)
        return CGRect(x: picture.minX + neutral, y: picture.minY, width: picture.width - neutral, height: picture.height)
    }
}

enum RemoveOutline {
    static let longSide = 512

    static func reduced(_ coverage: RemoveCoverage, block: Int) -> (width: Int, height: Int, values: [Float]) {
        let width = (coverage.width + block - 1) / block, height = (coverage.height + block - 1) / block
        var values = [Float](repeating: 0, count: width * height)
        coverage.values.withUnsafeBufferPointer { source in
            for y in 0..<height {
                let rows = (y * block)..<min(coverage.height, (y + 1) * block)
                for x in 0..<width {
                    let columns = (x * block)..<min(coverage.width, (x + 1) * block)
                    var sum = 0
                    for row in rows {
                        let base = row * coverage.width
                        for column in columns { sum += Int(source[base + column]) }
                    }
                    values[y * width + x] = Float(sum) / Float(rows.count * columns.count)
                }
            }
        }
        return (width, height, values)
    }

    static func loops(of coverage: RemoveCoverage) -> [[CGPoint]] {
        guard coverage.width > 0, coverage.height > 0, coverage.values.count == coverage.width * coverage.height else { return [] }
        let block = max(1, (max(coverage.width, coverage.height) + longSide - 1) / longSide)
        let grid = reduced(coverage, block: block)
        let across = grid.width + 2, down = grid.height + 2
        var nodes = [Float](repeating: 0, count: across * down)
        for y in 0..<grid.height {
            for x in 0..<grid.width { nodes[(y + 1) * across + x + 1] = grid.values[y * grid.width + x] }
        }
        func place(_ i: Int, _ j: Int) -> CGPoint {
            CGPoint(x: (CGFloat(i - 1) + 0.5) * CGFloat(block) / CGFloat(coverage.width),
                    y: (CGFloat(j - 1) + 0.5) * CGFloat(block) / CGFloat(coverage.height))
        }
        let half: Float = 127.5
        func right(_ i: Int, _ j: Int) -> Int { 2 * (j * across + i) }
        func below(_ i: Int, _ j: Int) -> Int { 2 * (j * across + i) + 1 }
        var crossings: [Int: CGPoint] = [:]
        func cross(_ edge: Int, _ a: (Int, Int), _ b: (Int, Int)) {
            guard crossings[edge] == nil else { return }
            let va = nodes[a.1 * across + a.0], vb = nodes[b.1 * across + b.0]
            let t = CGFloat(vb == va ? 0.5 : min(max((half - va) / (vb - va), 0), 1))
            let pa = place(a.0, a.1), pb = place(b.0, b.1)
            crossings[edge] = CGPoint(x: min(max(pa.x + (pb.x - pa.x) * t, 0), 1), y: min(max(pa.y + (pb.y - pa.y) * t, 0), 1))
        }
        var segments: [(Int, Int)] = []
        for j in 0..<(down - 1) {
            for i in 0..<(across - 1) {
                let a = nodes[j * across + i], b = nodes[j * across + i + 1]
                let c = nodes[(j + 1) * across + i + 1], d = nodes[(j + 1) * across + i]
                let inside = (a > half ? 1 : 0) | (b > half ? 2 : 0) | (c > half ? 4 : 0) | (d > half ? 8 : 0)
                guard inside != 0, inside != 15 else { continue }
                let top = right(i, j), bottom = right(i, j + 1), left = below(i, j), far = below(i + 1, j)
                let joined = (a + b + c + d) / 4 > half
                let lines: [(Int, Int)] = switch inside {
                case 1, 14: [(left, top)]
                case 2, 13: [(top, far)]
                case 3, 12: [(left, far)]
                case 4, 11: [(far, bottom)]
                case 6, 9: [(top, bottom)]
                case 7, 8: [(left, bottom)]
                case 5: joined ? [(top, far), (left, bottom)] : [(left, top), (far, bottom)]
                default: joined ? [(left, top), (far, bottom)] : [(top, far), (left, bottom)]
                }
                for line in lines {
                    for edge in [line.0, line.1] {
                        switch edge {
                        case top: cross(edge, (i, j), (i + 1, j))
                        case bottom: cross(edge, (i, j + 1), (i + 1, j + 1))
                        case left: cross(edge, (i, j), (i, j + 1))
                        default: cross(edge, (i + 1, j), (i + 1, j + 1))
                        }
                    }
                    segments.append(line)
                }
            }
        }
        var meeting: [Int: [Int]] = [:]
        for (index, segment) in segments.enumerated() {
            meeting[segment.0, default: []].append(index)
            meeting[segment.1, default: []].append(index)
        }
        var used = [Bool](repeating: false, count: segments.count)
        var loops: [[CGPoint]] = []
        for start in segments.indices where !used[start] {
            var loop: [CGPoint] = []
            var segment = start, edge = segments[start].1
            let first = segments[start].0
            used[start] = true
            if let point = crossings[first] { loop.append(point) }
            while edge != first {
                if let point = crossings[edge] { loop.append(point) }
                guard let next = meeting[edge]?.first(where: { $0 != segment && !used[$0] }) else { break }
                used[next] = true
                segment = next
                edge = segments[next].0 == edge ? segments[next].1 : segments[next].0
            }
            if loop.count >= 3 { loops.append(loop) }
        }
        return loops
    }

    static func path(of loops: [[CGPoint]]) -> Path {
        var path = Path()
        for loop in loops where loop.count >= 3 {
            let count = loop.count
            func middle(_ index: Int) -> CGPoint {
                let a = loop[index % count], b = loop[(index + 1) % count]
                return CGPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2)
            }
            path.move(to: middle(count - 1))
            for index in 0..<count { path.addQuadCurve(to: middle(index), control: loop[index]) }
            path.closeSubpath()
        }
        return path
    }
}

struct RemovePicture: @unchecked Sendable {
    static let tintLongSide = MaskOverlayRequest.settledLongSide

    let tint: CGImage?
    let edge: Path
    let frame: CGRect

    static func make(_ coverage: RemoveCoverage, resolved: ResolvedGeometry? = nil) -> RemovePicture {
        if let resolved, !resolved.isIdentity {
            let outputFrame = CGRect(x: 0, y: 0, width: 1, height: 1)
            guard coverage.width > 0, coverage.height > 0, coverage.values.count == coverage.width * coverage.height,
                  coverage.frame.width > 0, coverage.frame.height > 0 else {
                return RemovePicture(tint: nil, edge: Path(), frame: outputFrame)
            }
            let (outW, outH) = GeometryCoverageWarp.outputDimensions(for: resolved, maxLongSide: tintLongSide)
            let warped = GeometryCoverageWarp.warp(coverage.values, sourceWidth: coverage.width, sourceHeight: coverage.height,
                                                   sourceFrame: coverage.frame, resolved: resolved, outputWidth: outW, outputHeight: outH)
            let outputCoverage = RemoveCoverage(width: outW, height: outH, values: warped, frame: outputFrame)
            let tint = MaskOverlayStore.image(of: warped, width: outW, height: outH)
            let edge = RemoveOutline.path(of: RemoveOutline.loops(of: outputCoverage))
            return RemovePicture(tint: tint, edge: edge, frame: outputFrame)
        }
        guard coverage.width > 0, coverage.height > 0, coverage.values.count == coverage.width * coverage.height else {
            return RemovePicture(tint: nil, edge: Path(), frame: coverage.frame)
        }
        let block = max(1, (max(coverage.width, coverage.height) + tintLongSide - 1) / tintLongSide)
        let tint: CGImage?
        if block == 1 {
            tint = MaskOverlayStore.image(of: coverage.values, width: coverage.width, height: coverage.height)
        } else {
            let small = RemoveOutline.reduced(coverage, block: block)
            tint = MaskOverlayStore.image(of: small.values.map { UInt8(min(255, max(0, $0 + 0.5))) }, width: small.width, height: small.height)
        }
        return RemovePicture(tint: tint, edge: RemoveOutline.path(of: RemoveOutline.loops(of: coverage)), frame: coverage.frame)
    }
}

struct RemoveOverlayView: View {
    let frame: Frame
    let geometry: FrameGeometry
    let neutralWidth: CGFloat?
    @Environment(RollModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @State private var selected: RemovePicture?
    @State private var outlined: RemovePicture?

    static let subtractShare = 0.5
    static let pulseDepth = 0.4, pulseSeconds = 0.7

    private struct SelectionTask: Equatable {
        var coverage: RemoveCoverage?
        var geometry: GeometrySettings
    }

    private struct Outlined: Equatable {
        var id: UUID?
        var patch: PatchID?
        var geometry: GeometrySettings
    }

    var body: some View {
        let isShown = RemovePhotograph.frame(model)?.url == frame.url && !model.masksStandDown(frame)
        let selection = isShown ? model.remove.selection : nil
        let hovered = isShown ? model.remove.hovered : nil
        let patch = hovered.flatMap { id in model.manualAdjustments(for: frame).removals.first { $0.id == id }?.patch.id }
        let overlayGeometry = geometry.resolvedGeometry == nil ? GeometrySettings.identity : model.geometrySettings(for: frame)
        let resolved = geometry.resolvedGeometry
        let strength = contrast == .increased || reduceTransparency ? MaskOverlayColour.firmOpacity : MaskOverlayColour.opacity
        let outline = isShown ? outlined : nil
        Color.clear
            .overlay {
                if selection != nil || outline != nil {
                    ZStack {
                        if let selection {
                            RemoveSelectionLayer(selection: selection, picture: selection.coverage == nil ? nil : selected, geometry: geometry,
                                                 brushSize: model.remove.brushSize, colour: model.maskEditor.overlayColour.color,
                                                 strength: strength)
                        }
                        if let outline {
                            RemoveEdgeLines(edge: outline.edge, rect: RemoveOverlayGeometry.rect(of: outline.frame, in: geometry))
                                .transition(.opacity)
                        }
                    }
                    .mask { RemoveOverlayClip(geometry: geometry, neutralWidth: neutralWidth) }
                }
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .task(id: SelectionTask(coverage: selection?.coverage, geometry: overlayGeometry)) {
                guard let coverage = selection?.coverage else {
                    selected = nil
                    return
                }
                let made = await Task.detached(priority: .userInitiated) { RemovePicture.make(coverage, resolved: resolved) }.value
                guard !Task.isCancelled else { return }
                withAnimation(reduceMotion ? nil : Graphite.Motion.quick) { selected = made }
            }
            .task(id: Outlined(id: hovered, patch: patch, geometry: overlayGeometry)) {
                guard let hovered, let coverage = model.removalOutline(hovered, on: frame) else {
                    withAnimation(reduceMotion ? nil : Graphite.Motion.quick) { outlined = nil }
                    return
                }
                let made = await Task.detached(priority: .userInitiated) { RemovePicture.make(coverage, resolved: resolved) }.value
                guard !Task.isCancelled else { return }
                withAnimation(reduceMotion ? nil : Graphite.Motion.quick) { outlined = made }
            }
    }
}

private struct RemoveSelectionLayer: View {
    let selection: RemoveSelectionState
    let picture: RemovePicture?
    let geometry: FrameGeometry
    let brushSize: Double
    let colour: Color
    let strength: Double

    var body: some View {
        let points = RemoveOverlayGeometry.points(of: selection.stroke, in: geometry)
        let swath = points.isEmpty ? nil : RemoveStroke(points: points, width: RemoveOverlayGeometry.strokeWidth(size: brushSize, in: geometry))
        let rect = picture.map { RemoveOverlayGeometry.rect(of: $0.frame, in: geometry) }
        ZStack {
            ZStack {
                if let tint = picture?.tint, let rect {
                    Image(decorative: tint, scale: 1)
                        .resizable()
                        .interpolation(.medium)
                        .renderingMode(.template)
                        .frame(width: rect.width, height: rect.height)
                        .position(x: rect.midX, y: rect.midY)
                        .transition(.opacity)
                }
                if let swath {
                    if selection.strokeSubtracts {
                        swath.fill(Color.black).blendMode(.destinationOut)
                    } else {
                        swath.fill().modifier(RemovePulse(isOn: selection.isSnapping))
                    }
                }
            }
            .foregroundStyle(colour)
            .compositingGroup()
            .opacity(strength)
            if let swath, selection.strokeSubtracts {
                swath.fill(colour)
                    .opacity(strength * RemoveOverlayView.subtractShare)
                    .modifier(RemovePulse(isOn: selection.isSnapping))
            }
            if let edge = picture?.edge, let rect {
                RemoveEdgeLines(edge: edge, rect: rect)
                    .modifier(RemovePulse(isOn: selection.isSnapping))
                    .transition(.opacity)
            }
        }
    }
}

private struct RemoveStroke: Shape {
    let points: [CGPoint]
    let width: CGFloat

    func path(in rect: CGRect) -> Path {
        guard let first = points.first else { return Path() }
        guard points.count > 1 else {
            return Path(ellipseIn: CGRect(x: first.x - width / 2, y: first.y - width / 2, width: width, height: width))
        }
        var line = Path()
        line.addLines(points)
        return line.strokedPath(StrokeStyle(lineWidth: width, lineCap: .round, lineJoin: .round))
    }
}

private struct RemoveEdgeLines: View {
    let edge: Path
    let rect: CGRect
    @Environment(\.colorSchemeContrast) private var contrast

    private struct Lines: Shape {
        let edge: Path

        func path(in rect: CGRect) -> Path {
            edge.applying(CGAffineTransform(a: rect.width, b: 0, c: 0, d: rect.height, tx: rect.minX, ty: rect.minY))
        }
    }

    var body: some View {
        let dark = Color.black.opacity(MaskOnPicture.hairline(increased: contrast == .increased))
        Lines(edge: edge)
            .stroke(dark, style: StrokeStyle(lineWidth: 2.25, lineJoin: .round))
            .overlay { Lines(edge: edge).stroke(Color.white, style: StrokeStyle(lineWidth: 1, lineJoin: .round)) }
            .frame(width: rect.width, height: rect.height)
            .position(x: rect.midX, y: rect.midY)
    }
}

private struct RemovePulse: ViewModifier {
    let isOn: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isDim = false

    func body(content: Content) -> some View {
        content
            .opacity(isDim ? RemoveOverlayView.pulseDepth : 1)
            .onChange(of: isOn, initial: true) { _, on in
                guard !reduceMotion else {
                    isDim = false
                    return
                }
                if on {
                    withAnimation(.easeInOut(duration: RemoveOverlayView.pulseSeconds * Graphite.Motion.slow).repeatForever(autoreverses: true)) { isDim = true }
                } else {
                    withAnimation(Graphite.Motion.quick) { isDim = false }
                }
            }
    }
}

private struct RemoveOverlayClip: View {
    let geometry: FrameGeometry
    let neutralWidth: CGFloat?

    var body: some View {
        let picture = geometry.picture, film = RemoveOverlayGeometry.filmSide(of: geometry, neutralWidth: neutralWidth)
        RoundedRectangle(cornerRadius: Metrics.cornerRadius)
            .frame(width: picture.width, height: picture.height)
            .position(x: picture.midX, y: picture.midY)
            .mask {
                Rectangle()
                    .frame(width: film.width, height: film.height)
                    .position(x: film.midX, y: film.midY)
            }
    }
}

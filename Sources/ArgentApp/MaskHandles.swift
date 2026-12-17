import AppKit
import ArgentCore
import SwiftUI

enum MaskHandle: Hashable, Sendable {
    case full, zero, middle
    case center, axisA, axisB, rotation, feather

    var movesWhole: Bool { self == .middle || self == .center }
}

enum MaskHandleModel {
    static let hitRadius: CGFloat = 12
    static let dragThreshold: CGFloat = 3
    static let rotationReach: CGFloat = 24
    static let positionRange: ClosedRange<Float> = -1...2
    static let minimumExtent: Float = 0.002
    static let maximumSemiAxis: Float = 2
    static let featherReach: Float = 0.8

    static func handles(of shape: MaskShape, in geometry: FrameGeometry) -> [(handle: MaskHandle, point: CGPoint)] {
        switch shape {
        case .linear(let g):
            let middle = MaskPoint(x: (g.full.x + g.zero.x) / 2, y: (g.full.y + g.zero.y) / 2)
            return [(.middle, geometry.point(for: middle)), (.full, geometry.point(for: g.full)), (.zero, geometry.point(for: g.zero))]
        case .radial(let g):
            let center = geometry.point(for: g.center), a = axisA(g), b = axisB(g)
            let outline = geometry.point(for: MaskPoint(x: g.center.x - b.x * g.semiAxisB, y: g.center.y - b.y * g.semiAxisB))
            let rotation: CGPoint
            if geometry.resolvedGeometry != nil {
                var dx = outline.x - center.x, dy = outline.y - center.y
                var len = hypot(dx, dy)
                if len <= 1e-4 {
                    let probe = geometry.point(for: MaskPoint(x: g.center.x - b.x * 0.01, y: g.center.y - b.y * 0.01))
                    dx = probe.x - center.x
                    dy = probe.y - center.y
                    len = hypot(dx, dy)
                }
                let (ux, uy) = len > 1e-4 && len.isFinite ? (dx / len, dy / len) : (-CGFloat(b.x), -CGFloat(b.y))
                rotation = CGPoint(x: outline.x + ux * rotationReach, y: outline.y + uy * rotationReach)
            } else {
                rotation = CGPoint(x: outline.x - CGFloat(b.x) * rotationReach, y: outline.y - CGFloat(b.y) * rotationReach)
            }
            let n = featherPosition(g.feather)
            return [(.center, center),
                    (.axisA, geometry.point(for: MaskPoint(x: g.center.x + a.x * g.semiAxisA, y: g.center.y + a.y * g.semiAxisA))),
                    (.axisB, geometry.point(for: MaskPoint(x: g.center.x + b.x * g.semiAxisB, y: g.center.y + b.y * g.semiAxisB))),
                    (.feather, geometry.point(for: MaskPoint(x: g.center.x - a.x * g.semiAxisA * n, y: g.center.y - a.y * g.semiAxisA * n))),
                    (.rotation, rotation)]
        case .brush, .smart:
            return []
        }
    }

    static func hit(at point: CGPoint, of shape: MaskShape, in geometry: FrameGeometry) -> MaskHandle? {
        guard CGRect(origin: .zero, size: geometry.area).contains(point) else { return nil }
        var best: (handle: MaskHandle, distance: CGFloat)?
        for (handle, place) in handles(of: shape, in: geometry) {
            let distance = hypot(place.x - point.x, place.y - point.y)
            if distance <= hitRadius, distance < (best?.distance ?? .infinity) { best = (handle, distance) }
        }
        return best?.handle
    }

    static func dragged(_ handle: MaskHandle, start: MaskShape, from: MaskPoint, to: MaskPoint, constrain: Bool = false) -> MaskShape {
        let delta = MaskPoint(x: to.x - from.x, y: to.y - from.y)
        switch start {
        case .linear(var g):
            switch handle {
            case .middle:
                let moved = movedKeepingInRange([g.full, g.zero], by: delta)
                g.full = moved[0]; g.zero = moved[1]
            case .full: g.full = placed(MaskPoint(x: g.full.x + delta.x, y: g.full.y + delta.y), from: g.zero, constrain: constrain)
            case .zero: g.zero = placed(MaskPoint(x: g.zero.x + delta.x, y: g.zero.y + delta.y), from: g.full, constrain: constrain)
            default: break
            }
            return .linear(g)
        case .radial(var g):
            let a = axisA(g), b = axisB(g)
            switch handle {
            case .center:
                g.center = movedKeepingInRange([g.center], by: delta)[0]
            case .axisA:
                g.semiAxisA = clampedSemiAxis(g.semiAxisA + delta.x * a.x + delta.y * a.y)
            case .axisB:
                g.semiAxisB = clampedSemiAxis(g.semiAxisB + delta.x * b.x + delta.y * b.y)
            case .rotation:
                let was = atan2(from.y - g.center.y, from.x - g.center.x), now = atan2(to.y - g.center.y, to.x - g.center.x)
                g.angle = normalizedAngle(g.angle + now - was)
            case .feather:
                let along = -(delta.x * a.x + delta.y * a.y) / max(g.semiAxisA, MaskSpace.minimumExtent)
                g.feather = featherValue(atPosition: featherPosition(g.feather) + along)
            default: break
            }
            return .radial(g)
        case .brush, .smart:
            return start
        }
    }

    static func drawn(_ tool: MaskEditor.Tool, from: MaskPoint, to: MaskPoint, constrain: Bool = false) -> MaskShape? {
        let start = clampedPosition(from)
        switch tool {
        case .linear:
            guard hypot(to.x - start.x, to.y - start.y) >= minimumExtent else { return nil }
            return .linear(.init(full: start, zero: placed(to, from: start, constrain: constrain)))
        case .radial:
            let dx = abs(to.x - start.x), dy = abs(to.y - start.y)
            guard hypot(dx, dy) >= minimumExtent else { return nil }
            let radius = hypot(dx, dy)
            return .radial(.init(center: start, semiAxisA: clampedSemiAxis(constrain ? radius : dx),
                                 semiAxisB: clampedSemiAxis(constrain ? radius : dy)))
        case .brush:
            return nil
        }
    }

    static func placed(_ tool: MaskEditor.Tool, extent: MaskPoint) -> MaskShape? {
        switch tool {
        case .linear:
            return .linear(.init(full: MaskPoint(x: extent.x / 2, y: 0), zero: MaskPoint(x: extent.x / 2, y: extent.y / 2)))
        case .radial:
            return .radial(.init(center: MaskPoint(x: extent.x / 2, y: extent.y / 2), semiAxisA: extent.x / 4, semiAxisB: extent.y / 4))
        case .brush:
            return nil
        }
    }

    static func placed(_ tool: MaskEditor.Tool, extent: MaskPoint, resolved: ResolvedGeometry?) -> MaskShape? {
        guard let resolved, !resolved.isIdentity else { return placed(tool, extent: extent) }
        switch tool {
        case .linear:
            let full = clampedPosition(resolved.outputToSource(CGPoint(x: 0.5, y: 0)))
            let zero = placed(resolved.outputToSource(CGPoint(x: 0.5, y: 0.5)), from: full, constrain: false)
            guard full.x.isFinite, full.y.isFinite, zero.x.isFinite, zero.y.isFinite else {
                return placed(tool, extent: extent)
            }
            return .linear(.init(full: full, zero: zero))
        case .radial:
            let center = clampedPosition(resolved.outputToSource(CGPoint(x: 0.5, y: 0.5)))
            let right = resolved.outputToSource(CGPoint(x: 0.75, y: 0.5))
            let down = resolved.outputToSource(CGPoint(x: 0.5, y: 0.75))
            guard center.x.isFinite, center.y.isFinite, right.x.isFinite, right.y.isFinite, down.x.isFinite, down.y.isFinite else {
                return placed(tool, extent: extent)
            }
            let vx = right.x - center.x, vy = right.y - center.y
            let ux = down.x - center.x, uy = down.y - center.y
            let semiA = clampedSemiAxis(hypot(vx, vy)), semiB = clampedSemiAxis(hypot(ux, uy))
            let angle = hypot(vx, vy) > 1e-5 ? normalizedAngle(atan2(vy, vx)) : 0
            return .radial(.init(center: center, semiAxisA: semiA, semiAxisB: semiB, angle: angle))
        case .brush:
            return nil
        }
    }

    static func axisA(_ g: MaskShape.RadialGradient) -> MaskPoint { MaskPoint(x: cos(g.angle), y: sin(g.angle)) }
    static func axisB(_ g: MaskShape.RadialGradient) -> MaskPoint { MaskPoint(x: -sin(g.angle), y: cos(g.angle)) }

    static func featherPosition(_ feather: Float) -> Float { 1 - featherReach * feather / 100 }

    static func featherValue(atPosition position: Float) -> Float {
        let feather = (1 - position) / featherReach * 100
        return min(MaskShape.RadialGradient.featherRange.upperBound, max(MaskShape.RadialGradient.featherRange.lowerBound, feather.rounded()))
    }

    static func normalizedAngle(_ angle: Float) -> Float {
        var result = angle.truncatingRemainder(dividingBy: 2 * .pi)
        if result > .pi { result -= 2 * .pi }
        if result <= -.pi { result += 2 * .pi }
        return result
    }

    static func clampedSemiAxis(_ value: Float) -> Float { min(maximumSemiAxis, max(minimumExtent, value)) }

    static func clampedPosition(_ point: MaskPoint) -> MaskPoint {
        MaskPoint(x: min(positionRange.upperBound, max(positionRange.lowerBound, point.x)),
                  y: min(positionRange.upperBound, max(positionRange.lowerBound, point.y)))
    }

    private static func movedKeepingInRange(_ points: [MaskPoint], by delta: MaskPoint) -> [MaskPoint] {
        func limit(_ value: Float, _ coordinates: [Float]) -> Float {
            let low = positionRange.lowerBound - (coordinates.min() ?? 0), high = positionRange.upperBound - (coordinates.max() ?? 0)
            return min(max(high, low), max(min(high, low), value))
        }
        let dx = limit(delta.x, points.map(\.x)), dy = limit(delta.y, points.map(\.y))
        return points.map { MaskPoint(x: $0.x + dx, y: $0.y + dy) }
    }

    private static func placed(_ point: MaskPoint, from other: MaskPoint, constrain: Bool) -> MaskPoint {
        var result = clampedPosition(point)
        if constrain {
            if abs(result.x - other.x) >= abs(result.y - other.y) { result.y = other.y } else { result.x = other.x }
        }
        let distance = hypot(result.x - other.x, result.y - other.y)
        guard distance < minimumExtent else { return result }
        guard distance > 0 else { return clampedPosition(MaskPoint(x: other.x, y: other.y + minimumExtent)) }
        return MaskPoint(x: other.x + (result.x - other.x) / distance * minimumExtent, y: other.y + (result.y - other.y) / distance * minimumExtent)
    }
}

enum MaskShapeField: String, CaseIterable, Hashable, Sendable {
    case fullX, fullY, zeroX, zeroY
    case centerX, centerY, width, height, angle, feather
    case selectionFeather

    static let perUnit: Float = 100

    static func fields(of shape: MaskShape) -> [MaskShapeField] {
        switch shape {
        case .linear: [.fullX, .fullY, .zeroX, .zeroY]
        case .radial: [.feather, .centerX, .centerY, .width, .height, .angle]
        case .smart: [.selectionFeather]
        case .brush: []
        }
    }

    static func heading(of shape: MaskShape) -> String {
        switch shape {
        case .smart: MaskSummary.title(of: shape)
        case .linear, .radial, .brush: "\(MaskSummary.title(of: shape)) gradient"
        }
    }

    static func actionName(of shape: MaskShape) -> String {
        if case .smart = shape { return "Feather Mask" }
        return "Adjust Gradient"
    }

    var tool: MaskEditor.Tool? {
        switch self {
        case .fullX, .fullY, .zeroX, .zeroY: .linear
        case .centerX, .centerY, .width, .height, .angle, .feather: .radial
        case .selectionFeather: nil
        }
    }

    var title: String {
        switch self {
        case .fullX: "Full X"
        case .fullY: "Full Y"
        case .zeroX: "Zero X"
        case .zeroY: "Zero Y"
        case .centerX: "Centre X"
        case .centerY: "Centre Y"
        case .width: "Width"
        case .height: "Height"
        case .angle: "Angle"
        case .feather, .selectionFeather: "Feather"
        }
    }

    var help: String {
        switch self {
        case .fullX: "How far across the picture the gradient is at its full effect, in hundredths of the long side."
        case .fullY: "How far down the picture the gradient is at its full effect, in hundredths of the long side."
        case .zeroX: "How far across the picture the gradient has faded to nothing, in hundredths of the long side."
        case .zeroY: "How far down the picture the gradient has faded to nothing, in hundredths of the long side."
        case .centerX: "How far across the picture the gradient's centre is, in hundredths of the long side."
        case .centerY: "How far down the picture the gradient's centre is, in hundredths of the long side."
        case .width: "From the gradient's centre to its edge along its first axis, in hundredths of the long side."
        case .height: "From the gradient's centre to its edge along its second axis, in hundredths of the long side."
        case .angle: "How far the gradient is turned, clockwise, in degrees."
        case .feather: "How gradually the gradient's edge falls away."
        case .selectionFeather: "How softly the selection's edge falls away. At 0 it follows the picture's edges as found."
        }
    }

    func spec(default shape: MaskShape?, order: Int) -> AdjustmentSliderSpec {
        let start = shape.flatMap { value(in: $0) } ?? 0
        switch self {
        case .fullX, .fullY, .zeroX, .zeroY, .centerX, .centerY:
            let range = MaskHandleModel.positionRange
            return AdjustmentSliderSpec(title: title, range: (range.lowerBound * Self.perUnit)...(range.upperBound * Self.perUnit), step: 0.1,
                                        defaultValue: start, polarity: .unipolar, arrowStep: 0.1, smallKeyStep: 1, largeKeyStep: 5,
                                        fractionDigits: 1, group: .mask, order: order)
        case .width, .height:
            return AdjustmentSliderSpec(title: title, range: (MaskHandleModel.minimumExtent * Self.perUnit)...(MaskHandleModel.maximumSemiAxis * Self.perUnit),
                                        step: 0.1, defaultValue: start, polarity: .unipolar, arrowStep: 0.1, smallKeyStep: 1, largeKeyStep: 5,
                                        fractionDigits: 1, group: .mask, order: order)
        case .angle:
            return AdjustmentSliderSpec(title: title, range: -180...180, step: 1, defaultValue: 0, arrowStep: 1, smallKeyStep: 5, largeKeyStep: 15,
                                        unit: "°", group: .mask, order: order)
        case .feather:
            return AdjustmentSliderSpec(title: title, range: MaskShape.RadialGradient.featherRange, step: 1, defaultValue: 50, polarity: .unipolar,
                                        arrowStep: 1, smallKeyStep: 5, largeKeyStep: 20, group: .mask, order: order)
        case .selectionFeather:
            return AdjustmentSliderSpec(title: title, range: SmartSelection.featherRange, step: 1, defaultValue: 0, polarity: .unipolar,
                                        arrowStep: 1, smallKeyStep: 5, largeKeyStep: 20, group: .mask, order: order)
        }
    }

    func value(in shape: MaskShape) -> Float? {
        switch (self, shape) {
        case (.fullX, .linear(let g)): g.full.x * Self.perUnit
        case (.fullY, .linear(let g)): g.full.y * Self.perUnit
        case (.zeroX, .linear(let g)): g.zero.x * Self.perUnit
        case (.zeroY, .linear(let g)): g.zero.y * Self.perUnit
        case (.centerX, .radial(let g)): g.center.x * Self.perUnit
        case (.centerY, .radial(let g)): g.center.y * Self.perUnit
        case (.width, .radial(let g)): g.semiAxisA * Self.perUnit
        case (.height, .radial(let g)): g.semiAxisB * Self.perUnit
        case (.angle, .radial(let g)): MaskHandleModel.normalizedAngle(g.angle) * 180 / .pi
        case (.feather, .radial(let g)): g.feather
        case (.selectionFeather, .smart(let selection)): selection.feather
        default: nil
        }
    }

    func setting(_ number: Float, in shape: MaskShape) -> MaskShape? {
        guard number.isFinite else { return nil }
        let unit = number / Self.perUnit
        switch (self, shape) {
        case (.fullX, .linear(var g)): g.full.x = unit; return Self.checked(g)
        case (.fullY, .linear(var g)): g.full.y = unit; return Self.checked(g)
        case (.zeroX, .linear(var g)): g.zero.x = unit; return Self.checked(g)
        case (.zeroY, .linear(var g)): g.zero.y = unit; return Self.checked(g)
        case (.centerX, .radial(var g)): g.center.x = unit; return .radial(g)
        case (.centerY, .radial(var g)): g.center.y = unit; return .radial(g)
        case (.width, .radial(var g)): g.semiAxisA = MaskHandleModel.clampedSemiAxis(unit); return .radial(g)
        case (.height, .radial(var g)): g.semiAxisB = MaskHandleModel.clampedSemiAxis(unit); return .radial(g)
        case (.angle, .radial(var g)): g.angle = MaskHandleModel.normalizedAngle(number * .pi / 180); return .radial(g)
        case (.feather, .radial(var g)): g.feather = min(100, max(0, number)); return .radial(g)
        case (.selectionFeather, .smart(var selection)):
            selection.feather = min(SmartSelection.featherRange.upperBound, max(SmartSelection.featherRange.lowerBound, number))
            return .smart(selection)
        default: return nil
        }
    }

    private static func checked(_ g: MaskShape.LinearGradient) -> MaskShape? {
        hypot(g.zero.x - g.full.x, g.zero.y - g.full.y) >= MaskSpace.minimumExtent ? .linear(g) : nil
    }
}

enum MaskOnPicture {
    static func hairline(increased: Bool) -> Double { increased ? 0.9 : 0.55 }
}

struct MaskHandlesView: View, Equatable {
    let shape: MaskShape
    let geometry: FrameGeometry
    @Environment(\.colorSchemeContrast) private var contrast

    nonisolated static func == (a: Self, b: Self) -> Bool { a.shape == b.shape && a.geometry == b.geometry }

    var body: some View {
        let dark = Color.black.opacity(MaskOnPicture.hairline(increased: contrast == .increased))
        let resolvedGeometry = geometry.resolvedGeometry
        let lines = HandleLines(shape: shape, resolvedGeometry: resolvedGeometry)
        let stems = HandleStems(shape: shape, resolvedGeometry: resolvedGeometry)
        ZStack {
            lines
                .stroke(dark, style: StrokeStyle(lineWidth: 2.25, lineCap: .round))
                .overlay { lines.stroke(Color.white, style: StrokeStyle(lineWidth: 1, lineCap: .round)) }
                .clipped()
            stems
                .stroke(dark, lineWidth: 2.25)
                .overlay { stems.stroke(Color.white, lineWidth: 1) }
            HandleDots(shape: shape, filled: false, resolvedGeometry: resolvedGeometry).fill(dark)
            HandleDots(shape: shape, filled: true, resolvedGeometry: resolvedGeometry).fill(Color.white, style: FillStyle(eoFill: true))
        }
        .frame(width: geometry.picture.width, height: geometry.picture.height)
        .position(geometry.center)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    nonisolated fileprivate static func geometry(in rect: CGRect, resolvedGeometry: ResolvedGeometry? = nil) -> FrameGeometry {
        FrameGeometry(area: rect.size, picture: CGRect(origin: .zero, size: rect.size), displayScale: 1, resolvedGeometry: resolvedGeometry)
    }

    private struct HandleLines: Shape {
        let shape: MaskShape
        let resolvedGeometry: ResolvedGeometry?

        func path(in rect: CGRect) -> Path {
            let geometry = MaskHandlesView.geometry(in: rect, resolvedGeometry: resolvedGeometry)
            if resolvedGeometry != nil { return projectedPath(in: rect, geometry: geometry) }
            var path = Path()
            switch shape {
            case .linear(let g):
                let full = geometry.point(for: g.full), zero = geometry.point(for: g.zero)
                let dx = zero.x - full.x, dy = zero.y - full.y, length = max(hypot(dx, dy), 0.001)
                let reach = (rect.width + rect.height) * 2, ux = -dy / length * reach, uy = dx / length * reach
                for center in [full, CGPoint(x: (full.x + zero.x) / 2, y: (full.y + zero.y) / 2), zero] {
                    path.move(to: CGPoint(x: center.x - ux, y: center.y - uy))
                    path.addLine(to: CGPoint(x: center.x + ux, y: center.y + uy))
                }
            case .radial(let g):
                let center = geometry.point(for: g.center), long = max(rect.width, rect.height)
                let a = CGFloat(g.semiAxisA) * long, b = CGFloat(g.semiAxisB) * long, n = CGFloat(MaskHandleModel.featherPosition(g.feather))
                let turned = CGAffineTransform(translationX: center.x, y: center.y).rotated(by: CGFloat(g.angle))
                path.addEllipse(in: CGRect(x: -a, y: -b, width: 2 * a, height: 2 * b), transform: turned)
                if g.feather > 0 {
                    path.addEllipse(in: CGRect(x: -a * n, y: -b * n, width: 2 * a * n, height: 2 * b * n), transform: turned)
                }
            case .brush, .smart:
                break
            }
            return path
        }

        private func projectedPath(in rect: CGRect, geometry: FrameGeometry) -> Path {
            var path = Path()
            switch shape {
            case .linear(let g):
                let sdx = g.zero.x - g.full.x, sdy = g.zero.y - g.full.y, slen = max(hypot(sdx, sdy), 1e-5)
                let perp = MaskPoint(x: -sdy / slen, y: sdx / slen)
                let middle = MaskPoint(x: (g.full.x + g.zero.x) / 2, y: (g.full.y + g.zero.y) / 2)
                let reach = (rect.width + rect.height) * 2
                for anchor in [g.full, middle, g.zero] {
                    let center = geometry.point(for: anchor)
                    let p0 = geometry.point(for: MaskPoint(x: anchor.x - perp.x * 0.05, y: anchor.y - perp.y * 0.05))
                    let p1 = geometry.point(for: MaskPoint(x: anchor.x + perp.x * 0.05, y: anchor.y + perp.y * 0.05))
                    guard center.x.isFinite, center.y.isFinite, p0.x.isFinite, p0.y.isFinite, p1.x.isFinite, p1.y.isFinite else { continue }
                    let dx = p1.x - p0.x, dy = p1.y - p0.y, length = hypot(dx, dy)
                    guard length > 1e-5, length.isFinite else { continue }
                    let ux = dx / length * reach, uy = dy / length * reach
                    path.move(to: CGPoint(x: center.x - ux, y: center.y - uy))
                    path.addLine(to: CGPoint(x: center.x + ux, y: center.y + uy))
                }
            case .radial(let g):
                func addWarpedEllipse(radiusA: Float, radiusB: Float) {
                    let a = MaskHandleModel.axisA(g), b = MaskHandleModel.axisB(g)
                    let steps = 96
                    let points = (0..<steps).compactMap { i -> CGPoint? in
                        let theta = Float(i) * (2 * .pi / Float(steps))
                        let ca = cos(theta) * radiusA, sb = sin(theta) * radiusB
                        let source = MaskPoint(x: g.center.x + a.x * ca + b.x * sb, y: g.center.y + a.y * ca + b.y * sb)
                        let point = geometry.point(for: source)
                        return point.x.isFinite && point.y.isFinite ? point : nil
                    }
                    guard points.count >= 3, let first = points.first else { return }
                    path.move(to: first)
                    for point in points.dropFirst() { path.addLine(to: point) }
                    path.closeSubpath()
                }
                addWarpedEllipse(radiusA: g.semiAxisA, radiusB: g.semiAxisB)
                if g.feather > 0 {
                    let n = MaskHandleModel.featherPosition(g.feather)
                    addWarpedEllipse(radiusA: g.semiAxisA * n, radiusB: g.semiAxisB * n)
                }
            case .brush, .smart:
                break
            }
            return path
        }
    }

    private struct HandleStems: Shape {
        let shape: MaskShape
        let resolvedGeometry: ResolvedGeometry?

        func path(in rect: CGRect) -> Path {
            let geometry = MaskHandlesView.geometry(in: rect, resolvedGeometry: resolvedGeometry)
            var path = Path()
            switch shape {
            case .linear(let g):
                let full = geometry.point(for: g.full), zero = geometry.point(for: g.zero)
                if full.x.isFinite, full.y.isFinite, zero.x.isFinite, zero.y.isFinite {
                    path.move(to: full)
                    path.addLine(to: zero)
                }
            case .radial(let g):
                let b = MaskHandleModel.axisB(g)
                let outline = geometry.point(for: MaskPoint(x: g.center.x - b.x * g.semiAxisB, y: g.center.y - b.y * g.semiAxisB))
                let handles = MaskHandleModel.handles(of: .radial(g), in: geometry)
                if let rotation = handles.first(where: { $0.handle == .rotation })?.point,
                   outline.x.isFinite, outline.y.isFinite, rotation.x.isFinite, rotation.y.isFinite {
                    path.move(to: outline)
                    path.addLine(to: rotation)
                }
            case .brush, .smart:
                break
            }
            return path
        }
    }

    private struct HandleDots: Shape {
        let shape: MaskShape
        let filled: Bool
        let resolvedGeometry: ResolvedGeometry?

        func path(in rect: CGRect) -> Path {
            let geometry = MaskHandlesView.geometry(in: rect, resolvedGeometry: resolvedGeometry)
            var path = Path()
            for (handle, point) in MaskHandleModel.handles(of: shape, in: geometry) {
                guard point.x.isFinite, point.y.isFinite else { continue }
                let radius: CGFloat = handle.movesWhole ? 5 : 4
                let outer = radius + (filled ? 0 : 1)
                path.addEllipse(in: CGRect(x: point.x - outer, y: point.y - outer, width: 2 * outer, height: 2 * outer))
                if filled, handle == .zero || handle == .feather || handle == .rotation {
                    let inner = radius - 1.5
                    path.addEllipse(in: CGRect(x: point.x - inner, y: point.y - inner, width: 2 * inner, height: 2 * inner))
                }
            }
            return path
        }
    }
}

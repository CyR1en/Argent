import Foundation

public enum BrushModel {
    public static let spacingShare: Double = 0.1
    public static let minimumSpacing: Double = 0.5 / Double(MaskFieldSize.longSide)
    public static let chordBound: Double = 0.25
    public static let maximumDabsPerSegment = 64
    public static let minimumEdge: Float = 1 / Float(MaskFieldSize.longSide)
    public static let thinningShare: Double = 0.5
    public static let reachShare: Double = 0.5
    public static let axisDecisionDistance: Float = 0.005
}

public struct BrushDab: Sendable, Hashable {
    public var x: Float
    public var y: Float
    public init(x: Float, y: Float) { self.x = x; self.y = y }
}

public struct BrushDabProfile: Sendable, Hashable {
    public let outer: Float
    public let inner: Float

    public init(radius: Float, feather: Float) {
        let edge = min(radius, max(feather * radius, BrushModel.minimumEdge))
        outer = radius
        inner = radius - edge
    }

    public func value(distance: Float) -> Float {
        if distance >= outer { return 0 }
        if distance <= inner { return 1 }
        let x = (distance - inner) / (outer - inner)
        return 1 - x * x * (3 - 2 * x)
    }
}

public enum BrushCompositing {
    public static func compose(_ c: Float, stroke s: Float, flow: Float, erase: Bool) -> Float {
        half(composeUnrounded(c, stroke: s, flow: flow, erase: erase))
    }

    public static func composeUnrounded(_ c: Float, stroke s: Float, flow: Float, erase: Bool) -> Float {
        let a = flow * s
        return erase ? c * (1 - a) : c + a * (1 - c)
    }

    public static func half(_ v: Float) -> Float { Float(Float16(v)) }
}

public struct BrushDabPath: Sendable {
    public let radius: Float
    public let spacing: Double
    public private(set) var points: [SIMD2<Double>] = []
    private var laid = 0
    private var travelled: Double = 0
    public private(set) var dabCount = 0
    public private(set) var hasEnded = false

    public init(radius: Float) {
        self.radius = radius
        spacing = max(BrushModel.spacingShare * 2 * Double(radius), BrushModel.minimumSpacing)
    }

    public mutating func add(_ point: MaskPoint) -> [BrushDab] {
        precondition(!hasEnded, "a path that ended takes no point")
        let p = SIMD2<Double>(Double(point.x), Double(point.y))
        if let last = points.last, last == p { return [] }
        points.append(p)
        if points.count == 1 {
            dabCount += 1
            return [Self.dab(p)]
        }
        guard points.count >= 3 else { return [] }
        return lay(segment: points.count - 3)
    }

    public mutating func end() -> [BrushDab] {
        guard !hasEnded else { return [] }
        hasEnded = true
        var out: [BrushDab] = []
        if points.count >= 2 { out = lay(segment: points.count - 2) }
        if travelled > 0, let last = points.last {
            out.append(Self.dab(last))
            dabCount += 1
            travelled = 0
        }
        return out
    }

    public static func dabs(of stroke: BrushStroke) -> [BrushDab] {
        var path = BrushDabPath(radius: stroke.radius)
        var out: [BrushDab] = []
        for point in stroke.points.points { out += path.add(point) }
        return out + path.end()
    }

    private static func dab(_ p: SIMD2<Double>) -> BrushDab { BrushDab(x: Float(p.x), y: Float(p.y)) }

    private func tangent(at i: Int, chord: SIMD2<Double>) -> SIMD2<Double> {
        let length = (chord * chord).sum().squareRoot()
        let along = chord / length
        var direction = along
        if i > 0, i + 1 < points.count {
            let span = points[i + 1] - points[i - 1]
            let spanLength = (span * span).sum().squareRoot()
            if spanLength > 0 { direction = span / spanLength }
        }
        let cosine = (direction * along).sum()
        if cosine < 0.5 {
            let side: Double = along.x * direction.y - along.y * direction.x >= 0 ? 1 : -1
            let sine = 0.8660254037844386 * side
            direction = SIMD2(along.x * 0.5 - along.y * sine, along.x * sine + along.y * 0.5)
        }
        return direction * length
    }

    private mutating func lay(segment index: Int) -> [BrushDab] {
        precondition(index == laid, "segments are laid in order")
        laid += 1
        let a = points[index], b = points[index + 1], chord = b - a
        let chordLength = (chord * chord).sum().squareRoot()
        let ma = tangent(at: index, chord: chord), mb = tangent(at: index + 1, chord: chord)
        let pieces = min(256, max(4, Int((4 * chordLength / spacing).rounded(.up))))
        var vertices = [SIMD2<Double>](repeating: a, count: pieces + 1)
        var arc: Double = 0
        for j in 1...pieces {
            let t = Double(j) / Double(pieces), t2 = t * t, t3 = t2 * t
            let h00 = 2 * t3 - 3 * t2 + 1, h10 = t3 - 2 * t2 + t, h01 = -2 * t3 + 3 * t2, h11 = t3 - t2
            vertices[j] = j == pieces ? b : a * h00 + ma * h10 + b * h01 + mb * h11
            let step = vertices[j] - vertices[j - 1]
            arc += (step * step).sum().squareRoot()
        }
        let local = max(spacing, arc / Double(BrushModel.maximumDabsPerSegment))
        var out: [BrushDab] = []
        var need = max(local - travelled, 0)
        for j in 1...pieces {
            let from = vertices[j - 1], step = vertices[j] - from
            let length = (step * step).sum().squareRoot()
            var at: Double = 0
            while need <= length - at {
                at += need
                out.append(Self.dab(length > 0 ? from + step * (at / length) : from))
                need = local
            }
            need -= length - at
        }
        travelled = local - need
        dabCount += out.count
        return out
    }
}

public struct BrushSettings: Sendable, Hashable {
    public var radius: Float
    public var feather: Float
    public var flow: Float
    public var erase: Bool
    public var followEdges: Bool
    public init(radius: Float, feather: Float = 0.5, flow: Float = 1, erase: Bool = false, followEdges: Bool = false) {
        self.radius = radius; self.feather = feather; self.flow = flow; self.erase = erase; self.followEdges = followEdges
    }

    var isValid: Bool {
        radius.isFinite && feather.isFinite && flow.isFinite && MaskSpace.brushRadiusRange.contains(radius)
            && (0...1).contains(feather) && (0...1).contains(flow)
    }
}

public struct StrokeSampler: Sendable {
    public enum Constraint: Sendable, Hashable {
        case none
        case axis
        case line(from: MaskPoint)
    }

    public let settings: BrushSettings
    public let constraint: Constraint
    public let pointBudget: Int
    private var path: BrushDabPath
    public private(set) var kept: [MaskPoint] = []
    public private(set) var pending: [MaskPoint] = []
    private var axis: Axis?
    private let thinning: Double
    private let reach: Double
    public private(set) var isFull = false
    public private(set) var laidDabs = 0

    private enum Axis { case horizontal, vertical }

    public init(settings: BrushSettings, constraint: Constraint = .none, pointBudget: Int = MaskSet.maximumBrushPoints) throws {
        guard settings.isValid else { throw MaskError.invalid("a brush stroke has a radius, feather, flow and points") }
        let needed = { if case .line = constraint { return 2 } else { return 1 } }()
        guard pointBudget >= needed else {
            throw MaskError.invalid("a brush mask is \(MaskSet.maximumBrushPoints) points at most; flatten it to a raster")
        }
        self.settings = settings
        self.constraint = constraint
        self.pointBudget = min(pointBudget, MaskSet.maximumBrushPoints)
        path = BrushDabPath(radius: settings.radius)
        thinning = max(BrushModel.thinningShare * path.spacing, 1 / Double(MaskSpace.brushPointsPerLongSide))
        reach = BrushModel.reachShare * Double(BrushModel.maximumDabsPerSegment) * path.spacing
    }

    public static func quantized(_ point: MaskPoint) -> MaskPoint {
        let range = MaskSpace.brushCoordinateRange, scale = Float(MaskSpace.brushPointsPerLongSide)
        func q(_ v: Float) -> Float { (min(max(v.isFinite ? v : 0, range.lowerBound), range.upperBound) * scale).rounded() / scale }
        return MaskPoint(x: q(point.x), y: q(point.y))
    }

    public mutating func add(_ raw: MaskPoint) -> [BrushDab] {
        var point = Self.quantized(raw)
        if case .line(let from) = constraint {
            let dabs = kept.isEmpty ? keep([Self.quantized(from)]) : []
            pending = room(steps(to: point))
            return dabs
        }
        guard let start = kept.first else { return keep([point]) }
        if constraint == .axis {
            if axis == nil {
                let dx = point.x - start.x, dy = point.y - start.y
                guard (dx * dx + dy * dy).squareRoot() >= BrushModel.axisDecisionDistance else { return [] }
                axis = abs(dx) >= abs(dy) ? .horizontal : .vertical
            }
            point = axis == .horizontal ? MaskPoint(x: point.x, y: start.y) : MaskPoint(x: start.x, y: point.y)
        }
        guard let last = kept.last, point != last, !isFull else { pending = []; return [] }
        let dx = Double(point.x) - Double(last.x), dy = Double(point.y) - Double(last.y)
        if (dx * dx + dy * dy).squareRoot() >= thinning { return keep(steps(to: point)) }
        pending = room([point])
        return []
    }

    public var tail: [BrushDab] {
        var copy = path
        let out = pending.flatMap { copy.add($0) }
        return out + copy.end()
    }

    public var stroke: BrushStroke? {
        let points = kept + pending
        guard !points.isEmpty, let packed = try? PackedPoints.pack(points) else { return nil }
        return BrushStroke(erase: settings.erase, followEdges: settings.followEdges, radius: settings.radius, feather: settings.feather,
                           flow: settings.flow, points: packed)
    }

    public mutating func end() -> (dabs: [BrushDab], stroke: BrushStroke)? {
        guard let stroke else { return nil }
        let rest = pending
        var out = keep(rest)
        let last = path.end()
        laidDabs += last.count
        out += last
        return (out, stroke)
    }

    private func steps(to point: MaskPoint) -> [MaskPoint] {
        guard let last = kept.last else { return [point] }
        let dx = Double(point.x) - Double(last.x), dy = Double(point.y) - Double(last.y)
        let count = Int(((dx * dx + dy * dy).squareRoot() / reach).rounded(.up))
        guard count > 1 else { return point == last ? [] : [point] }
        var out: [MaskPoint] = []
        for j in 1..<count {
            let t = Double(j) / Double(count)
            let step = Self.quantized(MaskPoint(x: Float(Double(last.x) + dx * t), y: Float(Double(last.y) + dy * t)))
            if step != (out.last ?? last) { out.append(step) }
        }
        if point != out.last { out.append(point) }
        return out
    }

    private func room(_ points: [MaskPoint]) -> [MaskPoint] { Array(points.prefix(max(0, pointBudget - kept.count))) }

    private mutating func keep(_ points: [MaskPoint]) -> [BrushDab] {
        pending = []
        var dabs: [BrushDab] = []
        for point in points {
            guard kept.count < pointBudget else { isFull = true; break }
            kept.append(point)
            dabs += path.add(point)
        }
        if kept.count >= pointBudget { isFull = true }
        laidDabs += dabs.count
        return dabs
    }
}

public struct BrushField: Sendable {
    private struct Stroke: Sendable {
        let profile: BrushDabProfile
        let flow: Float
        let erase: Bool
    }
    private struct Shape: Sendable {
        let raster: MaskRaster
        let x: Int
        let y: Int
        let texelToPoint: SIMD2<Float>
    }
    private let strokes: [Stroke]
    private let dabs: [(x: Float, y: Float, stroke: Int, shape: Int)]
    private let shapes: [Shape]
    private let cells: [Int: [Int]]
    private let rounding: Bool
    private static let cell: Float = 1.0 / 64

    public init(_ paint: BrushPaint) { self.init(paint.strokes) }

    public init(_ list: [BrushStroke], rounding: Bool = true) {
        precondition(!list.contains(where: \.followEdges), "a Follow edges stroke reads its measured shape")
        try! self.init(list, rounding: rounding, shapes: nil)
    }

    public init(_ list: [BrushStroke], rounding: Bool = true, shapes: (any MaskSeedProvider)?) throws {
        self.rounding = rounding
        var strokes: [Stroke] = [], dabs: [(x: Float, y: Float, stroke: Int, shape: Int)] = [], cells: [Int: [Int]] = [:], held: [Shape] = []
        func register(_ id: Int, _ x0: Float, _ y0: Float, _ x1: Float, _ y1: Float) {
            for cy in Self.cellIndex(y0)...Self.cellIndex(y1) {
                for cx in Self.cellIndex(x0)...Self.cellIndex(x1) { cells[Self.key(cx, cy), default: []].append(id) }
            }
        }
        for (index, stroke) in list.enumerated() {
            let profile = BrushDabProfile(radius: stroke.radius, feather: stroke.feather)
            strokes.append(Stroke(profile: profile, flow: stroke.flow, erase: stroke.erase))
            if stroke.followEdges {
                guard let measured = stroke.measured else { throw MaskCoverageError.unmeasuredStroke }
                guard let shapes else { throw MaskRefinerError.noSeedStore }
                let raster: MaskRaster
                do { raster = try shapes.seed(for: measured.raster) } catch { throw MaskRefinerError.seedUnavailable(measured.raster.id) }
                guard raster.width == measured.raster.width, raster.height == measured.raster.height else {
                    throw MaskRefinerError.seedMismatch(measured.raster.id)
                }
                let step = measured.field.texelToPoint
                let id = dabs.count
                dabs.append((0, 0, index, held.count))
                held.append(Shape(raster: raster, x: measured.x, y: measured.y, texelToPoint: step))
                register(id, Float(measured.x) * step.x, Float(measured.y) * step.y,
                         Float(measured.x + raster.width) * step.x, Float(measured.y + raster.height) * step.y)
                continue
            }
            for dab in BrushDabPath.dabs(of: stroke) {
                let id = dabs.count
                dabs.append((dab.x, dab.y, index, -1))
                let r = profile.outer
                register(id, dab.x - r, dab.y - r, dab.x + r, dab.y + r)
            }
        }
        self.strokes = strokes; self.dabs = dabs; self.cells = cells; self.shapes = held
    }

    private func value(of shape: Shape, at q: SIMD2<Float>) -> Float {
        let at = (q / shape.texelToPoint).rounded(.down)
        let column = Int(at.x) - shape.x, row = Int(at.y) - shape.y
        guard column >= 0, row >= 0, column < shape.raster.width, row < shape.raster.height else { return 0 }
        return Float(shape.raster.plane[row * shape.raster.width + column]) * (1 / 255 as Float)
    }

    private static func cellIndex(_ v: Float) -> Int { Int((v / cell).rounded(.down)) }
    private static func key(_ x: Int, _ y: Int) -> Int { (y + 1 << 15) << 16 | (x + 1 << 15) }

    public var dabCount: Int { dabs.count }

    public func value(at q: SIMD2<Float>) -> Float {
        guard let list = cells[Self.key(Self.cellIndex(q.x), Self.cellIndex(q.y))] else { return 0 }
        var c: Float = 0, s: Float = 0, current = -1
        for id in list {
            let dab = dabs[id]
            if dab.stroke != current {
                if current >= 0 { c = finish(c, s, current) }
                s = 0; current = dab.stroke
            }
            if dab.shape >= 0 { s = max(s, value(of: shapes[dab.shape], at: q)); continue }
            let d = SIMD2<Float>(q.x - dab.x, q.y - dab.y)
            s = max(s, strokes[dab.stroke].profile.value(distance: (d * d).sum().squareRoot()))
        }
        if current >= 0 { c = finish(c, s, current) }
        return c
    }

    private func finish(_ c: Float, _ s: Float, _ stroke: Int) -> Float {
        let item = strokes[stroke]
        return rounding ? BrushCompositing.compose(c, stroke: BrushCompositing.half(s), flow: item.flow, erase: item.erase)
            : BrushCompositing.composeUnrounded(c, stroke: s, flow: item.flow, erase: item.erase)
    }
}

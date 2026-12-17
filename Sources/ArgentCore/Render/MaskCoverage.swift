import CryptoKit
import Foundation
import Metal

public enum MaskCoverageError: Error, Sendable, LocalizedError, Equatable, CustomStringConvertible {
    case unbakedShape(String)
    case unmeasuredStroke

    public var errorDescription: String? {
        switch self {
        case .unbakedShape(let shape): return "This frame has a \(shape) mask, and this build cannot bake its coverage yet."
        case .unmeasuredStroke: return "A brush mask on this frame has a Follow edges stroke with no measured shape, so it cannot be baked."
        }
    }
    public var description: String { errorDescription ?? "These masks cannot be baked." }
}

public enum MaskProfiles {
    public static let linear: (a: Float, b: Float) = (-0.046, 0.971)
    /// Radial: `c = 1 − smootherstep((n − a)/(b − a))`, n the elliptical radius, (a, b) by Feather, linear between knots. Feather 0
    /// is the hard edge, a smoothstep over 0.6 % of the radius, because Lightroom's edge scales with the picture.
    public static let radialKnots: [(feather: Float, a: Float, b: Float)] = [
        (0, 0.994, 1.003), (5, 0.942, 1.032), (10, 0.849, 1.082), (15, 0.725, 1.149), (20, 0.606, 1.212), (25, 0.492, 1.269),
        (35, 0.309, 1.351), (50, 0.192, 1.389), (60, 0.058, 1.443), (75, -0.142, 1.501), (85, -0.246, 1.503), (100, -0.354, 1.453),
    ]
    static let smootherFrom: Float = 5

    public static func radial(feather: Float) -> (a: Float, b: Float, smootherShare: Float) {
        let f = min(max(feather, radialKnots[0].feather), radialKnots[radialKnots.count - 1].feather)
        let above = radialKnots.firstIndex { $0.feather >= f } ?? radialKnots.count - 1
        let share = min(f / smootherFrom, 1)
        guard above > 0 else { return (radialKnots[0].a, radialKnots[0].b, share) }
        let low = radialKnots[above - 1], high = radialKnots[above]
        let s = (f - low.feather) / (high.feather - low.feather)
        return (low.a + (high.a - low.a) * s, low.b + (high.b - low.b) * s, share)
    }
}

struct MaskBakeComponent {
    var kind: UInt32
    var operation: UInt32
    var origin: SIMD2<Float>
    var axisU: SIMD2<Float>
    var axisV: SIMD2<Float>
    var start: Float
    var scale: Float
    var smootherShare: Float
    var complement: UInt32

    func value(at q: SIMD2<Float>) -> Float {
        let d = q - origin
        if kind == 0 {
            let x = Self.unit(((d * axisU).sum() - start) * scale)
            return 0.5 + 0.5 * cos(3.14159265 * x)
        }
        let e = SIMD2<Float>((d * axisU).sum(), (d * axisV).sum())
        let x = Self.unit(((e * e).sum().squareRoot() - start) * scale)
        let smooth = x * x * (3 - 2 * x)
        let smoother = x * x * x * (x * (x * 6 - 15) + 10)
        let v = 1 - (smooth + (smoother - smooth) * smootherShare)
        return complement != 0 ? 1 - v : v
    }

    private static func unit(_ x: Float) -> Float { min(max(x, 0), 1) }
}

enum MaskRasterSource: Sendable, Hashable {
    case brush([BrushStroke])
    case refined(SmartSelection)
}

/// - Intersect is Subtract of the inverse, `c·(1 − inv v)`, as Lightroom stores it.
struct MaskProgram {
    let components: [MaskBakeComponent]
    let rasters: [MaskRasterSource]
    let rasterOf: [UInt32]
    let remaps: [LensRemap]
    let remapOf: [UInt32]

    var hasRasters: Bool { components.contains { $0.kind >= 2 } }
    var selections: [SmartSelection] { rasters.compactMap { if case .refined(let selection) = $0 { return selection } else { return nil } } }
    var isRefined: Bool { !selections.isEmpty }
    var readsDecode: Bool { selections.contains { $0.edge != .matte } }

    init(_ coverage: Mask.Coverage, substitute: Float? = nil, lens: MaskLens? = nil) throws {
        var rasters: [MaskRasterSource] = [], rasterOf: [UInt32] = []
        var remaps: [LensRemap] = [], remapOf: [UInt32] = []
        components = try coverage.components.map { component in
            let inverted = component.invert != (component.operation == .intersect)
            let operation: UInt32 = component.operation == .add ? 0 : 1
            var raster: UInt32 = 0
            defer { rasterOf.append(raster) }
            let maps: Bool
            switch component.shape {
            case .linear, .radial: maps = true
            case .brush(let paint): maps = !paint.strokes.isEmpty
            case .smart: maps = false
            }
            if maps, let r = lens?.toMask(component.shape) {
                if let at = remaps.firstIndex(of: r) { remapOf.append(UInt32(at + 1)) }
                else { remapOf.append(UInt32(remaps.count + 1)); remaps.append(r) }
            } else { remapOf.append(0) }
            switch component.shape {
            case .linear(let g):
                let (from, to) = inverted ? (g.zero, g.full) : (g.full, g.zero)
                let dx = Double(to.x) - Double(from.x), dy = Double(to.y) - Double(from.y)
                let square = dx * dx + dy * dy
                let p = MaskProfiles.linear
                return MaskBakeComponent(kind: 0, operation: operation, origin: SIMD2(from.x, from.y),
                                         axisU: SIMD2(Float(dx / square), Float(dy / square)), axisV: .zero,
                                         start: p.a, scale: Float(1 / (Double(p.b) - Double(p.a))), smootherShare: 0, complement: 0)
            case .radial(let g):
                let p = MaskProfiles.radial(feather: g.feather)
                let cosine = cos(Double(g.angle)), sine = sin(Double(g.angle))
                let a = Double(g.semiAxisA), b = Double(g.semiAxisB)
                return MaskBakeComponent(kind: 1, operation: operation, origin: SIMD2(g.center.x, g.center.y),
                                         axisU: SIMD2(Float(cosine / a), Float(sine / a)), axisV: SIMD2(Float(-sine / b), Float(cosine / b)),
                                         start: p.a, scale: Float(1 / (Double(p.b) - Double(p.a))), smootherShare: p.smootherShare,
                                         complement: inverted ? 1 : 0)
            case .brush(let paint):
                guard !paint.strokes.isEmpty else {
                    return MaskBakeComponent(kind: 3, operation: operation, origin: .zero, axisU: .zero, axisV: .zero, start: 0, scale: 0,
                                             smootherShare: 0, complement: inverted ? 1 : 0)
                }
                let source = MaskRasterSource.brush(paint.strokes)
                if let at = rasters.firstIndex(of: source) {
                    raster = UInt32(at)
                } else {
                    raster = UInt32(rasters.count)
                    rasters.append(source)
                }
                return MaskBakeComponent(kind: 2, operation: operation, origin: .zero, axisU: .zero, axisV: .zero, start: 0, scale: 0,
                                         smootherShare: 0, complement: inverted ? 1 : 0)
            case .smart(let selection):
                guard selection.raster != nil else { throw MaskRefinerError.selectionPending(selection.kind) }
                let complement: UInt32 = inverted != selection.kind.invertsSeed ? 1 : 0
                if let substitute {
                    return MaskBakeComponent(kind: 3, operation: operation, origin: .zero, axisU: .zero, axisV: .zero, start: substitute,
                                             scale: 0, smootherShare: 0, complement: complement)
                }
                let source = MaskRasterSource.refined(selection)
                if let at = rasters.firstIndex(of: source) {
                    raster = UInt32(at)
                } else {
                    raster = UInt32(rasters.count)
                    rasters.append(source)
                }
                return MaskBakeComponent(kind: 2, operation: operation, origin: .zero, axisU: .zero, axisV: .zero, start: 0, scale: 0,
                                         smootherShare: 0, complement: complement)
            }
        }
        self.rasters = rasters
        self.rasterOf = rasterOf
        self.remaps = remaps
        self.remapOf = remapOf
    }

    func coverage(at q: SIMD2<Float>, raster: (Int, SIMD2<Float>) -> Float = { _, _ in preconditionFailure("a raster needs its values") }) -> Float {
        var c: Float = 0
        for (index, component) in components.enumerated() {
            let mapped = remapOf[index] == 0 ? MaskPoint(x: q.x, y: q.y) : remaps[Int(remapOf[index]) - 1].point(MaskPoint(x: q.x, y: q.y))
            let p = SIMD2(mapped.x, mapped.y)
            let v: Float
            switch component.kind {
            case 0, 1: v = component.value(at: p)
            default:
                let held = component.kind == 2 ? raster(Int(rasterOf[index]), p) : component.start
                v = component.complement != 0 ? 1 - held : held
            }
            c = component.operation == 0 ? c + v - c * v : c * (1 - v)
        }
        return min(max(c, 0), 1)
    }

    func referenceRasters(shapes: (any MaskSeedProvider)? = nil) throws -> [BrushField] {
        try rasters.map { source in
            switch source {
            case .brush(let strokes): try BrushField(strokes, shapes: shapes)
            case .refined: preconditionFailure("the analytic reference refuses smart selections")
            }
        }
    }
}

public struct MaskFieldSize: Sendable, Equatable, Hashable {
    public static let longSide = 2048

    public let width: Int
    public let height: Int
    public let extent: MaskPoint

    public init(picture: MaskSpace) {
        let long = Double(picture.longSide), side = Double(Self.longSide)
        width = max(1, Int((Double(picture.width) * side / long).rounded()))
        height = max(1, Int((Double(picture.height) * side / long).rounded()))
        extent = picture.extent
    }

    public var bytesPerSlice: Int { width * height * 8 }

    var texelToPoint: SIMD2<Float> { SIMD2(extent.x / Float(width), extent.y / Float(height)) }

    public func point(column: Int, yTop: Int) -> MaskPoint {
        let q = (SIMD2<Float>(Float(column), Float(yTop)) + 0.5) * texelToPoint
        return MaskPoint(x: q.x, y: q.y)
    }
}

public struct MaskFieldKey: Sendable, Equatable, Hashable {
    public let size: MaskFieldSize
    public let version: String
    public let coverage: Mask.Coverage
    public let guide: MaskGuideID?
    public let substitute: Float?
    public let lens: MaskLens?

    public init(size: MaskFieldSize, version: String, coverage: Mask.Coverage, guide: MaskGuideID? = nil, substitute: Float? = nil, lens: MaskLens? = nil) {
        self.size = size; self.version = version; self.coverage = coverage; self.guide = guide; self.substitute = substitute; self.lens = lens
    }

    var program: MaskProgram { get throws { try MaskProgram(coverage, substitute: substitute, lens: lens) } }
}

public struct MaskSlots: Sendable, Equatable {
    public struct Slot: Sendable, Equatable {
        public let index: Int
        public let maskID: UUID
        public let field: MaskFieldKey?
        public var slice: Int { index / MaskCoverage.masksPerSlice }
        public var channel: Int { index % MaskCoverage.masksPerSlice }
    }

    public struct Composed: Sendable, Equatable {
        public let mask: Int
        public let low: Int
    }

    public let size: MaskFieldSize
    public let version: String
    public let slots: [Slot]
    public let maskCount: Int
    public let composed: [Composed]

    public init(masks: MaskSet, picture: MaskSpace, lens: MaskLens? = nil, guide: MaskGuideID? = nil, perPixel: Bool = true) throws {
        if masks.isDigestOnly { throw MaskError.digestOnly }
        guard MaskSet.supports(version: masks.version) else { throw MaskError.unsupportedVersion(masks.version) }
        let size = MaskFieldSize(picture: picture), version = masks.version
        var slots = try masks.masks.enumerated().map { index, mask in
            guard mask.isEnabled else { return Slot(index: index, maskID: mask.id, field: nil) }
            let readsDecode = try MaskProgram(mask.coverage).readsDecode
            let mapped = lens.flatMap { l in mask.components.contains { l.toMask($0.shape) != nil } ? l : nil }
            return Slot(index: index, maskID: mask.id,
                        field: MaskFieldKey(size: size, version: version, coverage: mask.coverage, guide: readsDecode ? guide : nil, lens: mapped))
        }
        var composed: [Composed] = []
        if perPixel {
            for plan in MaskRefiner.perPixelPlan(masks.masks) where plan.composedLow != nil {
                let mask = masks.masks[plan.slot], low = slots.count
                composed.append(Composed(mask: plan.slot, low: low))
                let mapped = lens.flatMap { l in mask.components.contains { l.toMask($0.shape) != nil } ? l : nil }
                for value: Float in [0, 1] {
                    slots.append(Slot(index: slots.count, maskID: mask.id,
                                      field: MaskFieldKey(size: size, version: version, coverage: mask.coverage, substitute: value, lens: mapped)))
                }
            }
        }
        self.slots = slots
        self.maskCount = masks.masks.count
        self.composed = composed
        self.size = size
        self.version = version
    }

    public var sliceCount: Int { (slots.count + MaskCoverage.masksPerSlice - 1) / MaskCoverage.masksPerSlice }

    public var needsRefinement: Bool {
        slots.contains { slot in
            guard let field = slot.field, field.substitute == nil else { return false }
            return field.coverage.components.contains { if case .smart = $0.shape { return true } else { return false } }
        }
    }

    private var brushStrokeLists: Set<[BrushStroke]> {
        var lists = Set<[BrushStroke]>()
        for slot in slots {
            for component in slot.field?.coverage.components ?? [] {
                if case .brush(let paint) = component.shape, !paint.strokes.isEmpty { lists.insert(paint.strokes) }
            }
        }
        return lists
    }

    public var brushCanvasBytes: Int { brushStrokeLists.count * BrushCanvas.byteCount(size) }

    public var measuredShapeBytes: Int {
        brushStrokeLists.reduce(0) { total, strokes in
            guard strokes.contains(where: \.followEdges) else { return total }
            return total + BrushCanvas.byteCount(size) + strokes.reduce(0) { $0 + ($1.measured.map { $0.raster.width * $0.raster.height } ?? 0) }
        }
    }

    public var activeCount: Int { slots.prefix(maskCount).reduce(0) { $0 + ($1.field == nil ? 0 : 1) } }

    public var identity: String {
        var bytes = Data()
        func u32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { bytes.append(contentsOf: $0) } }
        func float(_ v: Float) { u32((v == 0 ? 0 : v).bitPattern) }
        func point(_ p: MaskPoint) { float(p.x); float(p.y) }
        func text(_ s: String) { let b = Data(s.utf8); u32(UInt32(b.count)); bytes.append(b) }
        text("ARGENT-COVERAGE"); text(version)
        u32(UInt32(size.width)); u32(UInt32(size.height)); point(size.extent); u32(UInt32(slots.count))
        for slot in slots {
            guard let field = slot.field else { text("off"); continue }
            u32(UInt32(field.coverage.components.count))
            for component in field.coverage.components {
                text(component.operation.rawValue); bytes.append(component.invert ? 1 : 0)
                switch component.shape {
                case .linear(let g): text("linear"); point(g.full); point(g.zero)
                case .radial(let g): text("radial"); point(g.center); float(g.semiAxisA); float(g.semiAxisB); float(g.angle); float(g.feather)
                case .brush(let paint):
                    text("brush"); u32(UInt32(paint.strokes.count))
                    for stroke in paint.strokes {
                        bytes.append(stroke.erase ? 1 : 0); bytes.append(stroke.followEdges ? 1 : 0)
                        float(stroke.radius); float(stroke.feather); float(stroke.flow)
                        u32(UInt32(stroke.points.count)); u32(UInt32(stroke.points.bytes.count)); bytes.append(stroke.points.bytes)
                        if let m = stroke.measured {
                            text("measured"); text(m.raster.id.hex); u32(UInt32(m.raster.width)); u32(UInt32(m.raster.height))
                            u32(UInt32(m.x)); u32(UInt32(m.y)); u32(UInt32(m.pictureWidth)); u32(UInt32(m.pictureHeight))
                        }
                    }
                case .smart(let selection):
                    guard let raster = selection.raster else { preconditionFailure("MaskSlots refuses a pending selection") }
                    let p = MaskRefineParameters.of(selection.kind)
                    text("smart"); text(selection.kind.rawValue); text(raster.id.hex); u32(UInt32(raster.width)); u32(UInt32(raster.height))
                    float(p.radiusShare); float(p.epsilon); u32(UInt32(p.grid))
                    if selection.feather != 0 { text("feather"); float(selection.feather) }
                    if selection.edge != .guided { text("edge"); text(selection.edge.rawValue) }
                }
                if field.lens != nil, let geometry = component.shape.geometry { text("geometry"); text(geometry.digest) }
            }
            if let lens = field.lens { text("lens"); text(lens.picture.digest); text(lens.legacy.digest) }
            if let substitute = field.substitute { text("substitute"); float(substitute) }
        }
        return MaskSet.hex(SHA256.hash(data: bytes))
    }
}

final class MaskCoverageSlices {
    let texture: MTLTexture
    let size: MaskFieldSize
    var fields: [MaskFieldKey?]
    var owners: [UUID?]

    init(texture: MTLTexture, size: MaskFieldSize) {
        self.texture = texture
        self.size = size
        let slots = texture.arrayLength * MaskCoverage.masksPerSlice
        fields = Array(repeating: nil, count: slots)
        owners = Array(repeating: nil, count: slots)
    }

    var byteCount: Int { texture.width * texture.height * texture.arrayLength * 8 }
    func hasShape(of size: MaskFieldSize) -> Bool { texture.width == size.width && texture.height == size.height }

    func serves(_ slots: MaskSlots) -> Bool {
        guard hasShape(of: slots.size), texture.arrayLength >= slots.sliceCount else { return false }
        return slots.slots.allSatisfy { $0.field == nil || fields[$0.index] == $0.field }
    }
}

public final class MaskCoverage: @unchecked Sendable {
    public static let masksPerSlice = 4
    public static let pixelFormat = MTLPixelFormat.rgba16Float

    private let slices: MaskCoverageSlices
    public let slots: MaskSlots

    init(slices: MaskCoverageSlices, slots: MaskSlots) {
        self.slices = slices
        self.slots = slots
    }

    public var texture: MTLTexture { slices.texture }
    public var sliceCount: Int { slots.sliceCount }
    public var identity: String { slots.identity }

    public func values(slot: Int) -> [Float] {
        let width = texture.width, height = texture.height, channel = slot % Self.masksPerSlice
        var halves = [Float16](repeating: 0, count: width * height * 4)
        halves.withUnsafeMutableBytes { buffer in
            texture.getBytes(buffer.baseAddress!, bytesPerRow: width * 8, bytesPerImage: 0,
                             from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0, slice: slot / Self.masksPerSlice)
        }
        var out = [Float](repeating: 0, count: width * height)
        for y in 0..<height {
            let row = (height - 1 - y) * width
            for x in 0..<width { out[y * width + x] = Float(halves[(row + x) * 4 + channel]) }
        }
        return out
    }

    public static func reference(_ mask: Mask, at point: MaskPoint, shapes: (any MaskSeedProvider)? = nil, lens: MaskLens? = nil) throws -> Float {
        try reference(mask, at: [point], shapes: shapes, lens: lens)[0]
    }

    public static func reference(_ mask: Mask, at points: [MaskPoint], shapes: (any MaskSeedProvider)? = nil, lens: MaskLens? = nil) throws -> [Float] {
        let program = try analytic(mask, lens: lens), rasters = try program.referenceRasters(shapes: shapes)
        return points.map { point in program.coverage(at: SIMD2(point.x, point.y)) { rasters[$0].value(at: $1) } }
    }

    private static func analytic(_ mask: Mask, lens: MaskLens? = nil) throws -> MaskProgram {
        let program = try MaskProgram(mask.coverage, lens: lens)
        guard !program.isRefined else { throw MaskCoverageError.unbakedShape("smart") }
        return program
    }

    public static func reference(_ mask: Mask, width: Int, height: Int, shapes: (any MaskSeedProvider)? = nil, lens: MaskLens? = nil) throws -> [Float] {
        guard width > 0, height > 0 else { return [] }
        let program = try analytic(mask, lens: lens), long = Float(max(width, height)), rasters = try program.referenceRasters(shapes: shapes)
        var out = [Float](repeating: 0, count: width * height)
        for row in 0..<height {
            let y = (Float(row) + 0.5) / long
            for column in 0..<width {
                out[row * width + column] = program.coverage(at: SIMD2((Float(column) + 0.5) / long, y)) { rasters[$0].value(at: $1) }
            }
        }
        return out
    }
}

public final class MaskFieldCache: @unchecked Sendable {
    public struct Statistics: Sendable, Equatable {
        public var hits = 0
        public var bakes = 0
        public var moves = 0
        public var allocations = 0
        public var lastGPUSeconds: Double = 0
        public var replays = 0
        public var strokesReplayed = 0
        public var canvasHits = 0
    }

    public static let defaultMaximumBytes = 2 * 4 * 2048 * 1365 * 8
    public static let defaultCanvasBytes = 12 * 2048 * 1365 * 2

    private struct Pipelines {
        let bake: MTLComputePipelineState
        let move: MTLComputePipelineState
        let moveWithin: MTLComputePipelineState
        let clear: MTLComputePipelineState
    }

    private struct Params {
        var texelToPoint: SIMD2<Float>
        var fieldHeight: UInt32
        var count: UInt32
        var slice: UInt32
        var channel: UInt32
    }

    private struct Move {
        var sourceSlice: UInt32
        var sourceChannel: UInt32
        var targetSlice: UInt32
        var targetChannel: UInt32
    }

    private enum Fill {
        case bake(MaskProgram, slot: Int)
        case move(from: MaskCoverageSlices, slot: Int, to: Int)
    }

    let device: MTLDevice
    let queue: MTLCommandQueue
    private let lock = NSLock()
    private var pipelines: Pipelines?
    private var brush: BrushPipelines?
    private var remap: (bake: MTLComputePipelineState, placeholder: MTLTexture)?
    private var follow: FollowEdgesPipelines?
    private var entries: [MaskCoverageSlices] = []
    private var canvases: [BrushCanvas] = []
    private var live: [BrushCanvas] = []
    private let liveLock = NSLock()
    private var limit: Int
    private var counts = Statistics()

    public init(device: MTLDevice, queue: MTLCommandQueue, maximumBytes: Int = MaskFieldCache.defaultMaximumBytes) {
        self.device = device
        self.queue = queue
        self.limit = maximumBytes
    }

    public var statistics: Statistics { lock.withLock { counts } }
    var hasPipelines: Bool { lock.withLock { pipelines != nil } }
    public var residentBytes: Int { lock.withLock { entries.reduce(0) { $0 + $1.byteCount } + canvases.reduce(0) { $0 + $1.byteCount } } }
    public var canvasBytes: Int { lock.withLock { canvases.reduce(0) { $0 + $1.byteCount } } }
    public var maximumBytes: Int {
        get { lock.withLock { limit } }
        set { lock.withLock { limit = newValue; evict(to: newValue) } }
    }

    public func coverage(for masks: MaskSet, picture: MaskSpace, lens: MaskLens? = nil, refinement: MaskRefinementSession? = nil) throws -> MaskCoverage? {
        guard !masks.isEmpty else { return nil }
        return try coverage(for: MaskSlots(masks: masks, picture: picture, lens: lens, guide: refinement?.guide, perPixel: refinement?.perPixel ?? true),
                            refinement: refinement)
    }

    public func coverage(for slots: MaskSlots, refinement: MaskRefinementSession? = nil) throws -> MaskCoverage {
        if refinement == nil, slots.needsRefinement { throw MaskCoverageError.unbakedShape("smart") }
        for slot in slots.slots {
            for component in slot.field?.coverage.components ?? [] {
                guard case .brush(let paint) = component.shape, paint.strokes.contains(where: { $0.followEdges && $0.measured == nil }) else { continue }
                let key = BrushCanvasKey(size: slots.size, version: slots.version, strokes: paint.strokes)
                guard liveLock.withLock({ live.contains { $0.key == key } }) else { throw MaskCoverageError.unmeasuredStroke }
            }
        }
        return try lock.withLock {
            if let index = entries.lastIndex(where: { $0.serves(slots) }) {
                let entry = entries.remove(at: index)
                entries.append(entry)
                for slot in slots.slots where slot.field != nil { entry.owners[slot.index] = slot.maskID }
                counts.hits += 1
                return MaskCoverage(slices: entry, slots: slots)
            }
            let made = try pipeline()
            let (entry, fresh) = try storage(for: slots)
            do {
                try write(slots, into: entry, clearing: fresh, pipelines: made, refinement: refinement)
            } catch {
                entries.removeAll { $0 === entry }
                throw error
            }
            entries.removeAll { $0 === entry }
            entries.append(entry)
            evict(to: limit)
            return MaskCoverage(slices: entry, slots: slots)
        }
    }

    public func evict(downTo bytes: Int = 0) { lock.withLock { evict(to: bytes) } }

    public func removeAll() { evict(downTo: 0) }

    private func evict(to bytes: Int) {
        var held = entries.reduce(0) { $0 + $1.byteCount }
        while held > bytes, !entries.isEmpty { held -= entries.removeFirst().byteCount }
        evictCanvases(to: Self.canvasLimit(bytes))
    }

    static func canvasLimit(_ bytes: Int) -> Int { min(defaultCanvasBytes, bytes / 2) }

    private func evictCanvases(to bytes: Int) {
        var held = canvases.reduce(0) { $0 + $1.byteCount }
        while held > bytes, !canvases.isEmpty { held -= canvases.removeFirst().byteCount }
    }

    private func pipeline() throws -> Pipelines {
        if let pipelines { return pipelines }
        let library = try device.makeLibrary(source: ShaderSource.maskCoverage, options: nil)
        func state(_ name: String) throws -> MTLComputePipelineState {
            guard let function = library.makeFunction(name: name) else { throw GPUError.shaderFunctionMissing(name) }
            return try device.makeComputePipelineState(function: function)
        }
        let made = Pipelines(bake: try state("mask_bake"), move: try state("mask_move"), moveWithin: try state("mask_move_within"),
                             clear: try state("mask_clear"))
        pipelines = made
        return made
    }

    private func storage(for slots: MaskSlots) throws -> (MaskCoverageSlices, fresh: Bool) {
        var oldestFree: MaskCoverageSlices?
        for index in entries.indices {
            guard entries[index].hasShape(of: slots.size), entries[index].texture.arrayLength == slots.sliceCount,
                  isKnownUniquelyReferenced(&entries[index]) else { continue }
            let entry = entries[index]
            if oldestFree == nil { oldestFree = entry }
            let wrong = slots.slots.filter { $0.field != nil && entry.fields[$0.index] != $0.field }
            if let first = wrong.first, wrong.allSatisfy({ $0.maskID == first.maskID }),
               wrong.allSatisfy({ entry.owners[$0.index] == nil || entry.owners[$0.index] == $0.maskID }) {
                return (entry, false)
            }
        }
        let bytes = slots.size.bytesPerSlice * slots.sliceCount
        if entries.reduce(0, { $0 + $1.byteCount }) + bytes > limit, let oldestFree { return (oldestFree, false) }
        let descriptor = MTLTextureDescriptor()
        descriptor.textureType = .type2DArray
        descriptor.pixelFormat = MaskCoverage.pixelFormat
        descriptor.width = slots.size.width
        descriptor.height = slots.size.height
        descriptor.arrayLength = slots.sliceCount
        descriptor.usage = [.shaderRead, .shaderWrite]
        descriptor.storageMode = .shared
        guard let texture = device.makeTexture(descriptor: descriptor) else { throw GPUError.textureAllocation }
        texture.label = "Mask coverage"
        counts.allocations += 1
        return (MaskCoverageSlices(texture: texture, size: slots.size), true)
    }

    private func write(_ slots: MaskSlots, into entry: MaskCoverageSlices, clearing: Bool, pipelines: Pipelines,
                       refinement: MaskRefinementSession?) throws {
        var fills: [Fill] = []
        var baked = 0, moved = 0
        var canvases = CanvasPlan()
        canvases.refinement = refinement
        canvases.shapes = refinement?.shapes
        for slot in slots.slots {
            guard let field = slot.field else { continue }
            defer { entry.owners[slot.index] = slot.maskID }
            guard entry.fields[slot.index] != field else { continue }
            if let (source, at) = locate(field, excluding: entry) ?? entry.fields.firstIndex(of: field).map({ (entry, $0) }) {
                fills.append(.move(from: source, slot: at, to: slot.index))
                moved += 1
            } else {
                let program = try field.program
                try canvases.add(program, size: slots.size, version: slots.version, cache: self)
                fills.append(.bake(program, slot: slot.index))
                baked += 1
            }
            entry.fields[slot.index] = field
        }
        guard let commandBuffer = queue.makeCommandBuffer() else { throw GPUError.noCommandQueue }
        guard let encoder = commandBuffer.makeComputeCommandEncoder() else { throw GPUError.noEncoder }
        if clearing { encodeClear(encoder, texture: entry.texture, pipelines: pipelines) }
        try encodeLaying(canvases, encoder: encoder)
        for fill in fills {
            switch fill {
            case .bake(let program, let slot):
                try encodeBake(encoder, program: program, size: slots.size, texture: entry.texture, slice: slot / MaskCoverage.masksPerSlice,
                           channel: slot % MaskCoverage.masksPerSlice, pipelines: pipelines,
                           rasters: canvases.textures(for: program, size: slots.size, version: slots.version))
            case .move(let source, let from, let to):
                var move = Move(sourceSlice: UInt32(from / MaskCoverage.masksPerSlice), sourceChannel: UInt32(from % MaskCoverage.masksPerSlice),
                                targetSlice: UInt32(to / MaskCoverage.masksPerSlice), targetChannel: UInt32(to % MaskCoverage.masksPerSlice))
                let within = source === entry
                encoder.setComputePipelineState(within ? pipelines.moveWithin : pipelines.move)
                if within {
                    encoder.setTexture(entry.texture, index: 0)
                } else {
                    encoder.setTexture(source.texture, index: 0)
                    encoder.setTexture(entry.texture, index: 1)
                }
                encoder.setBytes(&move, length: MemoryLayout<Move>.stride, index: 0)
                encoder.dispatchPixels(within ? pipelines.moveWithin : pipelines.move, width: entry.texture.width, height: entry.texture.height)
            }
        }
        encoder.endEncoding()
        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()
        if let error = commandBuffer.error { throw error }
        counts.bakes += baked
        counts.moves += moved
        counts.lastGPUSeconds = commandBuffer.gpuEndTime - commandBuffer.gpuStartTime
        keepLaid(canvases)
    }

    private func locate(_ field: MaskFieldKey, excluding entry: MaskCoverageSlices) -> (MaskCoverageSlices, Int)? {
        for candidate in entries.reversed() where candidate !== entry && candidate.hasShape(of: field.size) {
            if let at = candidate.fields.firstIndex(of: field) { return (candidate, at) }
        }
        return nil
    }

    private func encodeClear(_ encoder: MTLComputeCommandEncoder, texture: MTLTexture, pipelines: Pipelines) {
        encoder.setComputePipelineState(pipelines.clear)
        encoder.setTexture(texture, index: 0)
        for slice in 0..<texture.arrayLength {
            var index = UInt32(slice)
            encoder.setBytes(&index, length: MemoryLayout<UInt32>.stride, index: 0)
            encoder.dispatchPixels(pipelines.clear, width: texture.width, height: texture.height)
        }
    }

    private func encodeBake(_ encoder: MTLComputeCommandEncoder, program: MaskProgram, size: MaskFieldSize, texture: MTLTexture,
                            slice: Int, channel: Int, pipelines: Pipelines, rasters: [MTLTexture] = []) throws {
        var params = Params(texelToPoint: size.texelToPoint, fieldHeight: UInt32(size.height), count: UInt32(program.components.count),
                            slice: UInt32(slice), channel: UInt32(channel))
        let state: MTLComputePipelineState
        if !program.remaps.isEmpty, let remap {
            state = remap.bake
            for i in 0..<16 { encoder.setTexture(i < rasters.count ? rasters[i] : remap.placeholder, index: i + 1) }
            program.rasterOf.withUnsafeBytes { encoder.setBytes($0.baseAddress!, length: $0.count, index: 2) }
            program.remapOf.withUnsafeBytes { encoder.setBytes($0.baseAddress!, length: $0.count, index: 3) }
            try BrushReplay.bind(program.remaps.flatMap(\.ratio), index: 4, encoder: encoder, device: device)
        } else if program.hasRasters, let brush {
            state = brush.bakeRaster
            brush.bindRasters(rasters, to: encoder)
            program.rasterOf.withUnsafeBytes { encoder.setBytes($0.baseAddress!, length: $0.count, index: 2) }
        } else {
            state = pipelines.bake
        }
        encoder.setComputePipelineState(state)
        encoder.setTexture(texture, index: 0)
        encoder.setBytes(&params, length: MemoryLayout<Params>.stride, index: 0)
        program.components.withUnsafeBytes { encoder.setBytes($0.baseAddress!, length: $0.count, index: 1) }
        encoder.dispatchPixels(state, width: size.width, height: size.height)
    }

    @discardableResult
    func bake(_ program: MaskProgram, size: MaskFieldSize, into texture: MTLTexture, slice: Int = 0, channel: Int = 0,
              version: String = MaskSet.currentVersion, refinement: MaskRefinementSession? = nil) throws -> Double {
        try lock.withLock {
            let made = try pipeline()
            var canvases = CanvasPlan()
            canvases.refinement = refinement
            canvases.shapes = refinement?.shapes
            try canvases.add(program, size: size, version: version, cache: self)
            guard let commandBuffer = queue.makeCommandBuffer() else { throw GPUError.noCommandQueue }
            guard let encoder = commandBuffer.makeComputeCommandEncoder() else { throw GPUError.noEncoder }
            encodeClear(encoder, texture: texture, pipelines: made)
            try encodeLaying(canvases, encoder: encoder)
            try encodeBake(encoder, program: program, size: size, texture: texture, slice: slice, channel: channel, pipelines: made,
                       rasters: canvases.textures(for: program, size: size, version: version))
            encoder.endEncoding()
            commandBuffer.commit()
            commandBuffer.waitUntilCompleted()
            if let error = commandBuffer.error { throw error }
            keepLaid(canvases)
            return commandBuffer.gpuEndTime - commandBuffer.gpuStartTime
        }
    }

    private func remapPipelines() throws -> (bake: MTLComputePipelineState, placeholder: MTLTexture) {
        if let remap { return remap }
        let library = try device.makeLibrary(source: ShaderSource.maskCoverage + "\n" + ShaderSource.maskBakeMapped, options: nil)
        guard let function = library.makeFunction(name: "mask_bake_mapped") else { throw GPUError.shaderFunctionMissing("mask_bake_mapped") }
        let state = try device.makeComputePipelineState(function: function)
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r16Float, width: 1, height: 1, mipmapped: false)
        descriptor.usage = .shaderRead
        descriptor.storageMode = .shared
        guard let placeholder = device.makeTexture(descriptor: descriptor) else { throw GPUError.textureAllocation }
        var zero = Float16(0)
        placeholder.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0, withBytes: &zero, bytesPerRow: 2)
        let made = (bake: state, placeholder: placeholder)
        remap = made
        return made
    }

    private func brushPipelines() throws -> BrushPipelines {
        if let brush { return brush }
        let made = try BrushPipelines(device: device)
        brush = made
        return made
    }

    func brushLibrary() throws -> BrushPipelines {
        if let made = lock.withLock({ brush }) { return made }
        let made = try BrushPipelines(device: device)
        return lock.withLock {
            if let kept = brush { return kept }
            brush = made
            return made
        }
    }

    public func prepareBrushLibrary() throws { _ = try brushLibrary() }

    private func followPipelines() throws -> FollowEdgesPipelines {
        if let follow { return follow }
        let made = try FollowEdgesPipelines(device: device)
        follow = made
        return made
    }

    func followLibrary() throws -> FollowEdgesPipelines {
        if let made = lock.withLock({ follow }) { return made }
        let made = try FollowEdgesPipelines(device: device)
        return lock.withLock {
            if let kept = follow { return kept }
            follow = made
            return made
        }
    }

    public func prepareFollowEdges() throws { _ = try followLibrary() }

    struct CanvasPlan {
        struct Laying {
            let canvas: BrushCanvas
            let onto: BrushCanvas?
            let strokes: [BrushStroke]
            var measured: FollowEdgesReplay.Inputs?
        }
        var found: [BrushCanvasKey: BrushCanvas] = [:]
        var laying: [Laying] = []
        var refinement: MaskRefinementSession?
        var refined: [SmartSelection: MTLTexture] = [:]
        var shapes: (any MaskSeedProvider)?

        mutating func add(_ program: MaskProgram, size: MaskFieldSize, version: String, cache: MaskFieldCache) throws {
            if !program.remaps.isEmpty { _ = try cache.remapPipelines() }
            guard program.hasRasters else { return }
            _ = try cache.brushPipelines()
            for source in program.rasters {
                switch source {
                case .brush(let strokes):
                    let key = BrushCanvasKey(size: size, version: version, strokes: strokes)
                    guard found[key] == nil else { continue }
                    let (canvas, lay) = try cache.locate(key)
                    if var lay {
                        if lay.strokes.contains(where: \.followEdges) {
                            lay.measured = try FollowEdgesReplay.inputs(lay.strokes, size: size, shapes: shapes)
                            _ = try cache.followPipelines()
                        }
                        laying.append(lay)
                    }
                    found[key] = canvas
                case .refined(let selection):
                    guard refined[selection] == nil else { continue }
                    guard let refinement, refinement.fieldSize == size else { throw MaskCoverageError.unbakedShape("smart") }
                    refined[selection] = try refinement.field(for: selection)
                }
            }
        }

        func textures(for program: MaskProgram, size: MaskFieldSize, version: String) -> [MTLTexture] {
            program.rasters.map { source in
                switch source {
                case .brush(let strokes): found[BrushCanvasKey(size: size, version: version, strokes: strokes)]!.texture
                case .refined(let selection): refined[selection]!
                }
            }
        }
    }

    private func locate(_ key: BrushCanvasKey) throws -> (BrushCanvas, CanvasPlan.Laying?) {
        if let canvas = liveLock.withLock({ live.last { $0.key == key } }) {
            counts.canvasHits += 1
            return (canvas, nil)
        }
        if let index = canvases.lastIndex(where: { $0.key == key }) {
            let canvas = canvases.remove(at: index)
            canvases.append(canvas)
            counts.canvasHits += 1
            return (canvas, nil)
        }
        let prefix = (canvases + liveLock.withLock { live })
            .filter { key.extends($0.key) }.max { $0.key.strokes.count < $1.key.strokes.count }
        let canvas = BrushCanvas(key: key, texture: try BrushCanvas.makeTexture(device: device, size: key.size, label: "Brush canvas"))
        return (canvas, CanvasPlan.Laying(canvas: canvas, onto: prefix, strokes: Array(key.strokes.dropFirst(prefix?.key.strokes.count ?? 0))))
    }

    private func encodeLaying(_ plan: CanvasPlan, encoder: MTLComputeCommandEncoder) throws {
        guard !plan.laying.isEmpty else { return }
        let brush = try brushPipelines()
        for lay in plan.laying {
            if let measured = lay.measured {
                try FollowEdgesReplay.encode(measured, onto: lay.onto?.texture, into: lay.canvas.texture, size: lay.canvas.key.size,
                                             encoder: encoder, brush: brush, follow: try followPipelines(), device: device)
            } else {
                try BrushReplay.encode(lay.strokes, onto: lay.onto?.texture, into: lay.canvas.texture, size: lay.canvas.key.size,
                                       encoder: encoder, pipelines: brush, device: device)
            }
            counts.replays += 1
            counts.strokesReplayed += lay.strokes.count
        }
    }

    private func keepLaid(_ plan: CanvasPlan) {
        for lay in plan.laying { canvases.append(lay.canvas) }
        evictCanvases(to: Self.canvasLimit(limit))
    }

    public func canvas(for key: BrushCanvasKey, shapes: (any MaskSeedProvider)? = nil) throws -> BrushCanvas {
        try lock.withLock {
            let (canvas, found) = try locate(key)
            guard var lay = found else { return canvas }
            if lay.strokes.contains(where: \.followEdges) {
                lay.measured = try FollowEdgesReplay.inputs(lay.strokes, size: key.size, shapes: shapes)
                _ = try followPipelines()
            }
            var plan = CanvasPlan()
            plan.laying = [lay]
            guard let commandBuffer = queue.makeCommandBuffer() else { throw GPUError.noCommandQueue }
            guard let encoder = commandBuffer.makeComputeCommandEncoder() else { throw GPUError.noEncoder }
            try encodeLaying(plan, encoder: encoder)
            encoder.endEncoding()
            commandBuffer.commit()
            commandBuffer.waitUntilCompleted()
            if let error = commandBuffer.error { throw error }
            counts.lastGPUSeconds = commandBuffer.gpuEndTime - commandBuffer.gpuStartTime
            keepLaid(plan)
            return canvas
        }
    }

    func keep(_ canvas: BrushCanvas) {
        lock.withLock {
            canvases.removeAll { $0.key == canvas.key }
            canvases.append(canvas)
            evictCanvases(to: Self.canvasLimit(limit))
        }
    }

    func register(live canvas: BrushCanvas) { liveLock.withLock { live.append(canvas) } }
    func unregister(live canvas: BrushCanvas) { liveLock.withLock { live.removeAll { $0 === canvas } } }
    var liveCount: Int { liveLock.withLock { live.count } }
}

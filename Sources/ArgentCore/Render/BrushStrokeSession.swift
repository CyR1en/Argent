import Foundation
import Metal

public final class BrushStrokeSession {
    public let size: MaskFieldSize
    public let mask: Mask
    public let component: Int
    public let version: String

    private let cache: MaskFieldCache
    private let pipelines: BrushPipelines
    private var sampler: StrokeSampler
    private let profile: BrushDabProfile
    private let committed: [BrushStroke]
    private let base: BrushCanvas
    let shape: MTLTexture
    let live: MTLTexture
    private var tailRegion: BrushRegion?
    private var damage: BrushRegion?
    private var overlayTexture: MTLTexture?
    private let overlayProgram: MaskProgram
    private let marker: BrushStroke
    private let refinement: MaskRefinementSession?
    private var overlayTextures: [MTLTexture]?
    private var snapshots: [BrushCanvas] = []
    private var finished = false

    public private(set) var lastTickSeconds: Double = 0
    public private(set) var lastTickGPUSeconds: Double = 0

    public var followEdges: Bool { sampler.settings.followEdges }
    private let picture: MaskSpace
    private let follow: FollowEdgesPipelines?
    private let guide: MTLTexture?
    private let perDab: Bool
    private var firstSample: SIMD2<Int32>?
    private var touched: BrushRegion?
    public private(set) var measurement: FollowEdgesMeasurement?
    public private(set) var measureSeconds: Double = 0

    public init(cache: MaskFieldCache, picture: MaskSpace, mask: Mask, component: Int, settings: BrushSettings,
                constraint: StrokeSampler.Constraint = .none, version: String = MaskSet.currentVersion,
                refinement: MaskRefinementSession? = nil, perDab: Bool = FollowEdgesModel.perDab) throws {
        guard mask.components.indices.contains(component), case .brush(let paint) = mask.components[component].shape else {
            throw MaskError.invalid("a stroke is painted on a brush component")
        }
        guard MaskSet.supports(version: version) else { throw MaskError.unsupportedVersion(version) }
        sampler = try StrokeSampler(settings: settings, constraint: constraint, pointBudget: MaskSet.maximumBrushPoints - mask.brushPointCount)
        self.size = MaskFieldSize(picture: picture)
        self.mask = mask
        self.component = component
        self.version = version
        self.cache = cache
        committed = paint.strokes
        profile = BrushDabProfile(radius: settings.radius, feather: settings.feather)
        marker = BrushStroke(radius: MaskSpace.brushRadiusRange.lowerBound, points: try PackedPoints.pack([MaskPoint(x: -1, y: -1)]))
        var probe = mask
        probe.components[component].shape = .brush(BrushPaint(frame: paint.frame, strokes: paint.strokes + [marker]))
        overlayProgram = try MaskProgram(probe.coverage)
        if overlayProgram.isRefined {
            guard let refinement, refinement.fieldSize == MaskFieldSize(picture: picture) else { throw MaskCoverageError.unbakedShape("smart") }
        }
        self.refinement = refinement
        self.picture = picture
        self.perDab = perDab
        if settings.followEdges {
            guard let refinement, refinement.fieldSize == size else { throw MaskError.invalid("Follow edges reads the frame's decode, which is not ready") }
            follow = try cache.followLibrary()
            guide = try refinement.guideFrame()
        } else {
            follow = nil
            guide = nil
        }
        pipelines = try cache.brushLibrary()
        base = try cache.canvas(for: BrushCanvasKey(size: size, version: version, strokes: paint.strokes), shapes: refinement?.shapes)
        shape = try BrushCanvas.makeTexture(device: cache.device, size: size, label: "Brush stroke shape")
        live = try BrushCanvas.makeTexture(device: cache.device, size: size, label: "Brush stroke live")
        try run { commandBuffer in
            guard let blit = commandBuffer.makeBlitCommandEncoder() else { throw GPUError.noEncoder }
            blit.copy(from: base.texture, to: live)
            blit.endEncoding()
            guard let encoder = commandBuffer.makeComputeCommandEncoder() else { throw GPUError.noEncoder }
            try BrushReplay.encode([], onto: nil, into: shape, size: size, encoder: encoder, pipelines: pipelines, device: cache.device)
            encoder.endEncoding()
        }
    }

    public static func needsRefinement(mask: Mask, settings: BrushSettings) -> Bool {
        settings.followEdges || mask.components.contains { component in
            switch component.shape {
            case .smart: return true
            case .brush(let paint): return paint.strokes.contains(where: \.followEdges)
            case .linear, .radial: return false
            }
        }
    }

    public convenience init(gpu: GPU, picture: MaskSpace, mask: Mask, component: Int, settings: BrushSettings,
                            constraint: StrokeSampler.Constraint = .none, version: String = MaskSet.currentVersion,
                            refinement: MaskRefinementSession? = nil, perDab: Bool = FollowEdgesModel.perDab) throws {
        try self.init(cache: gpu.maskFields, picture: picture, mask: mask, component: component, settings: settings,
                      constraint: constraint, version: version, refinement: refinement, perDab: perDab)
    }

    deinit {
        for snapshot in snapshots { cache.unregister(live: snapshot) }
    }

    public var settings: BrushSettings { sampler.settings }
    public var isFull: Bool { sampler.isFull }
    public var stroke: BrushStroke? { sampler.stroke }

    public func mask(with stroke: BrushStroke) -> Mask {
        var mask = self.mask
        guard case .brush(var paint) = mask.components[component].shape else { return mask }
        paint.strokes.append(stroke)
        mask.components[component].shape = .brush(paint)
        return mask
    }

    @discardableResult
    public func add(_ point: MaskPoint) throws -> BrushRegion? {
        precondition(!finished, "a stroke that ended takes no point")
        let started = Date()
        let fresh = sampler.add(point)
        return try tick(fresh: fresh, tail: sampler.tail, started: started)
    }

    public func printSnapshot() throws -> Mask? {
        precondition(!finished, "a stroke that ended has no snapshot")
        guard let stroke = sampler.stroke else { return nil }
        let key = BrushCanvasKey(size: size, version: version, strokes: committed + [stroke])
        if let newest = snapshots.last, newest.key == key { return mask(with: stroke) }
        var texture: MTLTexture?
        if snapshots.count >= 2 {
            var oldest = snapshots.removeFirst()
            cache.unregister(live: oldest)
            if isKnownUniquelyReferenced(&oldest) { texture = oldest.texture }
        }
        let target = try texture ?? BrushCanvas.makeTexture(device: cache.device, size: size, label: "Brush stroke snapshot")
        try run { commandBuffer in
            guard let blit = commandBuffer.makeBlitCommandEncoder() else { throw GPUError.noEncoder }
            blit.copy(from: live, to: target)
            blit.endEncoding()
        }
        let canvas = BrushCanvas(key: key, texture: target)
        snapshots.append(canvas)
        cache.register(live: canvas)
        return mask(with: stroke)
    }

    public func end() throws -> BrushStroke? {
        precondition(!finished, "a stroke ends once")
        defer { release() }
        let started = Date()
        guard let (dabs, painted) = sampler.end() else { return nil }
        _ = try tick(fresh: dabs, tail: [], started: started)
        var stroke = painted
        if followEdges, let guide, let refinement {
            let measuring = Date()
            let region = touched ?? BrushRegion(x: 0, y: 0, width: 1, height: 1)
            let measured = try FollowEdgesMeasurement.measure(shape: shape, region: region, guideFrame: guide, picture: picture,
                                                              refiner: refinement.refiner)
            stroke.measured = measured.measured
            measurement = measured
            let inputs = try FollowEdgesReplay.inputs([stroke], size: size, shapes: MaskSeeds([measured.raster]))
            guard case .measured(let table, let bytes)? = inputs.segments.first else { preconditionFailure("one measured stroke") }
            let area = region.union(FollowEdgesReplay.region(of: measured.measured, size: size))
            try run { commandBuffer in
                guard let encoder = commandBuffer.makeComputeCommandEncoder(), let follow else { throw GPUError.noEncoder }
                try FollowEdgesReplay.lay(table, shapes: bytes, onto: base.texture, into: live, size: size, region: area, encoder: encoder,
                                          follow: follow, placeholder: pipelines.placeholder, device: cache.device)
                encoder.endEncoding()
            }
            damage = area.union(damage)
            measureSeconds = Date().timeIntervalSince(measuring)
        }
        cache.keep(BrushCanvas(key: BrushCanvasKey(size: size, version: version, strokes: committed + [stroke]), texture: live))
        return stroke
    }

    public func cancel() {
        guard !finished else { return }
        release()
    }

    private func release() {
        finished = true
        for snapshot in snapshots { cache.unregister(live: snapshot) }
        snapshots = []
    }

    public func overlay(into bytes: UnsafeMutableRawPointer, bytesPerRow: Int) throws -> BrushRegion? {
        let region: BrushRegion
        if overlayTexture == nil {
            region = BrushRegion(x: 0, y: 0, width: size.width, height: size.height)
        } else if let damage {
            region = damage
        } else {
            return nil
        }
        damage = nil
        let texture = try overlayTexture ?? {
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r8Unorm, width: size.width, height: size.height, mipmapped: false)
            descriptor.usage = [.shaderRead, .shaderWrite]
            descriptor.storageMode = .shared
            guard let made = cache.device.makeTexture(descriptor: descriptor) else { throw GPUError.textureAllocation }
            made.label = "Brush overlay"
            overlayTexture = made
            return made
        }()
        let (program, textures) = try overlayInputs()
        var params = MaskOverlayParams(texelToPoint: size.texelToPoint, fieldHeight: UInt32(size.height), count: UInt32(program.components.count),
                                       originX: UInt32(region.x), originY: UInt32(region.y), width: UInt32(size.width), height: UInt32(size.height))
        try run { commandBuffer in
            guard let encoder = commandBuffer.makeComputeCommandEncoder() else { throw GPUError.noEncoder }
            encoder.setComputePipelineState(pipelines.overlay)
            encoder.setTexture(texture, index: 0)
            pipelines.bindRasters(textures, to: encoder)
            encoder.setBytes(&params, length: MemoryLayout<MaskOverlayParams>.stride, index: 0)
            program.components.withUnsafeBytes { encoder.setBytes($0.baseAddress!, length: $0.count, index: 1) }
            program.rasterOf.withUnsafeBytes { encoder.setBytes($0.baseAddress!, length: $0.count, index: 2) }
            encoder.dispatchPixels(pipelines.overlay, width: region.width, height: region.height)
            encoder.endEncoding()
        }
        texture.getBytes(bytes.advanced(by: region.y * bytesPerRow + region.x), bytesPerRow: bytesPerRow,
                         from: MTLRegionMake2D(region.x, region.y, region.width, region.height), mipmapLevel: 0)
        return region
    }

    private func overlayInputs() throws -> (MaskProgram, [MTLTexture]) {
        if let overlayTextures { return (overlayProgram, overlayTextures) }
        let mine = MaskRasterSource.brush(committed + [marker])
        let textures = try overlayProgram.rasters.map { source -> MTLTexture in
            guard source != mine else { return live }
            switch source {
            case .brush(let strokes):
                return try cache.canvas(for: BrushCanvasKey(size: size, version: version, strokes: strokes), shapes: refinement?.shapes).texture
            case .refined(let selection):
                guard let refinement else { throw MaskCoverageError.unbakedShape("smart") }
                return try refinement.field(for: selection)
            }
        }
        overlayTextures = textures
        return (overlayProgram, textures)
    }

    private func tick(fresh: [BrushDab], tail: [BrushDab], started: Date) throws -> BrushRegion? {
        let newTail = BrushRegion.touched(by: tail, radius: profile.outer, size: size)
        let reached = [BrushRegion.touched(by: fresh, radius: profile.outer, size: size), newTail, tailRegion].compactMap { $0 }
        guard let first = reached.first else { return nil }
        let changed = reached.dropFirst().reduce(first) { $0.union($1) }
        tailRegion = newTail
        var params = BrushCanvasParams(size: size)
        params.originX = UInt32(changed.x)
        params.originY = UInt32(size.height - changed.y - changed.height)
        params.tile = UInt32(BrushReplay.tile)
        params.freshCount = UInt32(fresh.count)
        params.tailCount = UInt32(tail.count)
        params.flow = sampler.settings.flow
        params.erase = sampler.settings.erase ? 1 : 0
        let freshBins = BrushReplay.bin(fresh.map { BrushRegion.touched(by: $0, radius: profile.outer, size: size) }, size: size)
        let tailBins = BrushReplay.bin(tail.map { BrushRegion.touched(by: $0, radius: profile.outer, size: size) }, size: size)
        params.tilesX = UInt32(freshBins.tilesX)
        let device = cache.device
        var colours: MTLBuffer?
        if follow != nil {
            if firstSample == nil, let first = fresh.first ?? tail.first { firstSample = FollowEdges.sampleTexel(first, size: size) }
            // One colour more than the dabs: the tail's colours are bound where the fresh ones end, and with no tail (every release)
            // that offset must still lie inside the buffer, which Metal's validation checks though the kernel reads nothing there.
            guard let made = device.makeBuffer(length: (fresh.count + tail.count + 1) * MemoryLayout<SIMD4<Float>>.stride,
                                               options: .storageModeShared) else { throw GPUError.textureAllocation }
            colours = made
        }
        let gpuSeconds = try run { commandBuffer in
            guard let encoder = commandBuffer.makeComputeCommandEncoder() else { throw GPUError.noEncoder }
            if let follow, let guide, let colours {
                let samples = (fresh + tail).map { perDab ? FollowEdges.sampleTexel($0, size: size) : firstSample! }
                var followParams = FollowParamsGPU(size: size, count: samples.count)
                if !samples.isEmpty {
                    encoder.setComputePipelineState(follow.colours)
                    encoder.setTexture(guide, index: 0)
                    encoder.setBytes(&followParams, length: MemoryLayout<FollowParamsGPU>.stride, index: 0)
                    try BrushReplay.bind(samples, index: 1, encoder: encoder, device: device)
                    encoder.setBuffer(colours, offset: 0, index: 2)
                    let width = min(samples.count, follow.colours.threadExecutionWidth)
                    encoder.dispatchThreads(MTLSize(width: samples.count, height: 1, depth: 1),
                                            threadsPerThreadgroup: MTLSize(width: width, height: 1, depth: 1))
                }
                encoder.setComputePipelineState(follow.tick)
                encoder.setTexture(guide, index: 3)
                encoder.setBytes(&followParams, length: MemoryLayout<FollowParamsGPU>.stride, index: 7)
                encoder.setBuffer(colours, offset: 0, index: 8)
                encoder.setBuffer(colours, offset: fresh.count * MemoryLayout<SIMD4<Float>>.stride, index: 9)
            } else {
                encoder.setComputePipelineState(pipelines.tick)
            }
            encoder.setTexture(base.texture, index: 0)
            encoder.setTexture(shape, index: 1)
            encoder.setTexture(live, index: 2)
            encoder.setBytes(&params, length: MemoryLayout<BrushCanvasParams>.stride, index: 0)
            try BrushReplay.bind(gpu(fresh), index: 1, encoder: encoder, device: device)
            try BrushReplay.bind(gpu(tail), index: 2, encoder: encoder, device: device)
            try BrushReplay.bind(freshBins.offsets, index: 3, encoder: encoder, device: device)
            try BrushReplay.bind(freshBins.list, index: 4, encoder: encoder, device: device)
            try BrushReplay.bind(tailBins.offsets, index: 5, encoder: encoder, device: device)
            try BrushReplay.bind(tailBins.list, index: 6, encoder: encoder, device: device)
            encoder.dispatchPixels(follow?.tick ?? pipelines.tick, width: changed.width, height: changed.height)
            encoder.endEncoding()
        }
        damage = changed.union(damage)
        touched = changed.union(touched)
        lastTickGPUSeconds = gpuSeconds
        lastTickSeconds = Date().timeIntervalSince(started)
        return changed
    }

    private func gpu(_ dabs: [BrushDab]) -> [BrushDabGPU] {
        dabs.map { BrushDabGPU(center: SIMD2($0.x, $0.y), outer: profile.outer, inner: profile.inner, stroke: 0) }
    }

    @discardableResult
    private func run(_ body: (MTLCommandBuffer) throws -> Void) throws -> Double {
        guard let commandBuffer = cache.queue.makeCommandBuffer() else { throw GPUError.noCommandQueue }
        try body(commandBuffer)
        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()
        if let error = commandBuffer.error { throw error }
        return commandBuffer.gpuEndTime - commandBuffer.gpuStartTime
    }
}

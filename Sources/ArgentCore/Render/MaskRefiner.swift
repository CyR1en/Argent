import Foundation
import Metal

public enum MaskRefinerError: Error, Sendable, LocalizedError, Equatable, CustomStringConvertible {
    case noSeedStore
    case seedUnavailable(RasterID)
    case seedMismatch(RasterID)
    case selectionPending(SmartKind)

    public var errorDescription: String? {
        switch self {
        case .noSeedStore: return "This frame has a smart mask, and no mask seeds are available to this render."
        case .seedUnavailable(let id): return "The seed of a smart mask (\(id.hex.prefix(12))) is missing, so the frame cannot be rendered."
        case .seedMismatch(let id): return "The seed of a smart mask (\(id.hex.prefix(12))) is not the size its edit records."
        case .selectionPending(let kind): return "The \(kind.rawValue) mask has not been made yet."
        }
    }
    public var description: String { errorDescription ?? "A smart mask cannot be refined." }
}

public protocol MaskSeedProvider: Sendable {
    func seed(for ref: RasterRef) throws -> MaskRaster
}

extension MaskSeeds: MaskSeedProvider {
    public func seed(for ref: RasterRef) throws -> MaskRaster {
        guard let raster = self[ref] else { throw MaskRefinerError.seedUnavailable(ref.id) }
        return raster
    }
}

public struct MaskRefineParameters: Sendable, Hashable {
    public let radiusShare: Float
    public let epsilon: Float
    public let grid: Int
    public let contrast: Float

    public init(radiusShare: Float, epsilon: Float, grid: Int = 1, contrast: Float = 1) {
        precondition(radiusShare > 0 && epsilon > 0 && (grid == 1 || grid == 2) && contrast > 0, "invalid refinement parameters")
        self.radiusShare = radiusShare
        self.epsilon = epsilon
        self.grid = grid
        self.contrast = contrast
    }

    public static let sky = MaskRefineParameters(radiusShare: 0.008, epsilon: 0.01)
    public static let person = MaskRefineParameters(radiusShare: 0.004, epsilon: 0.02, grid: 2)
    public static let subject = MaskRefineParameters(radiusShare: 0.008, epsilon: 0.02)
    public static let crisp = MaskRefineParameters(radiusShare: 0.008, epsilon: 0.02, grid: 1, contrast: 2)

    public static func of(_ kind: SmartKind) -> MaskRefineParameters {
        switch kind {
        case .sky: return sky
        case .person: return person
        case .subject, .background: return subject
        }
    }

    public static func of(_ selection: SmartSelection) -> MaskRefineParameters {
        selection.edge == .crisp ? crisp : of(selection.kind)
    }

    public func radius(seedWidth: Int, seedHeight: Int) -> Int {
        max(1, Int((radiusShare * Float(max(seedWidth, seedHeight))).rounded()))
    }

    public func coefficientSize(seedWidth: Int, seedHeight: Int) -> (width: Int, height: Int) {
        ((seedWidth + grid - 1) / grid, (seedHeight + grid - 1) / grid)
    }
}

extension SmartKind {
    public var invertsSeed: Bool { self == .background }
}

public struct MaskGuideID: Sendable, Hashable {
    public let serial: UInt64
    public let width: Int
    public let height: Int
}

extension LinearFrame {
    public var maskGuide: MaskGuideID { MaskGuideID(serial: image.serial, width: width, height: height) }
}

struct MaskRefinementKey: Hashable {
    let guide: MaskGuideID?
    let raster: RasterRef
    let parameters: MaskRefineParameters?
    var field: MaskFieldSize?
    var remap: LensRemap?
}

public struct MaskRefineBuild: Sendable, Equatable {
    public var seedWidth = 0
    public var seedHeight = 0
    public var radius = 0
    public var bands = 0
    public var bandRows = 0
    public var workingBytes = 0
    public var outputBytes = 0
    public var gpuSeconds = 0.0
}

public final class MaskRefiner: @unchecked Sendable {
    public struct Statistics: Sendable, Equatable {
        public var builds = 0
        public var hits = 0
        public var guideFrames = 0
        public var feathers = 0
        public var lastFeatherSeconds = 0.0
        public var lastBuild: MaskRefineBuild?
    }

    /// The working textures' budget, under the 32 MiB the gate allows (plan section 8): Metal rounds each texture up a little, so the
    /// bands are chosen against this and the measured working set is held to 32 MiB.
    public static let workingSetBudget = 28 << 20
    static let workingBytesPerPixel = 4 * 16 + 4
    public static let perPixelMinimumLongSide = 1024
    public static let perPixelLimit = 4
    public static let defaultMaximumBytes = 32 << 20

    private struct Pipelines {
        let field: MTLComputePipelineState
        let guideFrame: MTLComputePipelineState
        let guideFrameDirect: MTLComputePipelineState
        let down: MTLComputePipelineState
        let termsBoxH: MTLComputePipelineState
        let boxH: MTLComputePipelineState
        let boxVSolve: MTLComputePipelineState
        let out: MTLComputePipelineState
        let featherH: MTLComputePipelineState
        let featherV: MTLComputePipelineState
        let featherDirect: MTLComputePipelineState
        let contrast: MTLComputePipelineState
        let alphaField: MTLComputePipelineState
    }

    private static let sharedPipelineLock = NSLock()
    nonisolated(unsafe) private static var sharedPipelinesByDevice: [ObjectIdentifier: Pipelines] = [:]

    struct GuideTile {
        var stride: UInt32
        var tw: UInt32
        var th: UInt32
        var unused: UInt32
    }

    static let featherTileRadius = 64

    struct FeatherPass {
        var radius: UInt32 = 0
        var vertical: UInt32 = 0
    }

    struct Band {
        var w: UInt32 = 0, h: UInt32 = 0
        var epsilon: Float = 0
        var r: Int32 = 0
        var s: UInt32 = 0, rows: UInt32 = 0, outRow0: UInt32 = 0, outRows: UInt32 = 0
        var grid: UInt32 = 1, outWidth: UInt32 = 0, outHeight: UInt32 = 0, unused: UInt32 = 0
    }

    private struct Entry {
        let key: MaskRefinementKey
        let texture: MTLTexture
        var bytes: Int { (texture.parent ?? texture).allocatedSize }
    }

    private let device: MTLDevice
    private let queue: MTLCommandQueue
    private let pool: TexturePool?
    private let lock = NSLock()
    private var pipelines: Pipelines?
    private var resample: MTLComputePipelineState?
    private var entries: [Entry] = []
    private var limit: Int
    private var counts = Statistics()
    private var store: MaskSeedProvider?

    public init(device: MTLDevice, queue: MTLCommandQueue, maximumBytes: Int = MaskRefiner.defaultMaximumBytes, pool: TexturePool? = nil) {
        self.device = device
        self.queue = queue
        self.pool = pool
        self.limit = maximumBytes
    }

    public var seeds: MaskSeedProvider? {
        get { lock.withLock { store } }
        set { lock.withLock { store = newValue } }
    }

    public var statistics: Statistics { lock.withLock { counts } }
    var hasPipelines: Bool { lock.withLock { pipelines != nil } }
    public var residentBytes: Int { lock.withLock { entries.reduce(0) { $0 + $1.bytes } } }
    public var maximumBytes: Int {
        get { lock.withLock { limit } }
        set { lock.withLock { limit = newValue; evict(to: newValue) } }
    }

    public func removeAll() { lock.withLock { evict(to: 0) } }

    public static func developBytes(masks: MaskSet, picture: MaskSpace) -> Int {
        let selections = masks.masks.filter(\.readsSmartSelection).flatMap(\.components).compactMap { component -> SmartSelection? in
            guard case .smart(let selection) = component.shape, selection.raster != nil else { return nil }
            return selection
        }
        guard !selections.isEmpty else { return 0 }
        let field = MaskFieldSize(picture: picture)
        let feathered = Set(selections.filter { $0.feather > 0 }).count * field.width * field.height * (2 + 4)
        var coefficients = feathered, working = 0, seen = Set<String>()
        for selection in selections {
            guard let raster = selection.raster, seen.insert(raster.id.hex + selection.edge.rawValue).inserted else { continue }
            guard selection.edge != .matte else {
                coefficients += raster.width * raster.height + field.width * field.height * 2
                continue
            }
            let parameters = MaskRefineParameters.of(selection)
            let size = parameters.coefficientSize(seedWidth: raster.width, seedHeight: raster.height)
            coefficients += size.width * size.height * 8 + field.width * field.height * 2
            let r = parameters.radius(seedWidth: raster.width, seedHeight: raster.height)
            let rows = min(raster.height, bandRows(seedWidth: raster.width, seedHeight: raster.height, radius: r, grid: parameters.grid) + 4 * r)
            working = max(working, workingBytesPerPixel * raster.width * rows + raster.width * raster.height)
        }
        let guideFrame = selections.contains { $0.edge != .matte } ? field.width * field.height * 8 : 0
        return guideFrame + coefficients + working
    }

    private func evict(to bytes: Int) {
        var held = entries.reduce(0) { $0 + $1.bytes }
        while held > bytes, !entries.isEmpty { held -= entries.removeFirst().bytes }
    }

    public func session(for frame: LinearFrame, picture: MaskSpace, seeds: (any MaskSeedProvider)? = nil) -> MaskRefinementSession {
        MaskRefinementSession(refiner: self, frame: frame, fieldSize: MaskFieldSize(picture: picture), seeds: seeds)
    }

    func coefficients(_ key: MaskRefinementKey, keep: Bool, make: () throws -> MTLTexture) throws -> MTLTexture {
        try lock.withLock {
            if let index = entries.lastIndex(where: { $0.key == key }) {
                let entry = entries.remove(at: index)
                entries.append(entry)
                counts.hits += 1
                return entry.texture
            }
            let texture = try make()
            if keep {
                entries.append(Entry(key: key, texture: texture))
                evict(to: limit)
            }
            return texture
        }
    }

    func seedTextureLocked(_ ref: RasterRef, from given: (any MaskSeedProvider)?, remap: LensRemap? = nil) throws -> MTLTexture {
        guard let store = given ?? store else { throw MaskRefinerError.noSeedStore }
        let raster: MaskRaster
        do { raster = try store.seed(for: ref) } catch { throw MaskRefinerError.seedUnavailable(ref.id) }
        guard raster.width == ref.width, raster.height == ref.height else { throw MaskRefinerError.seedMismatch(ref.id) }
        let seed = try upload(raster)
        return try remap.map { try resampledLocked(seed, by: $0) } ?? seed
    }

    private func resampledLocked(_ seed: MTLTexture, by remap: LensRemap) throws -> MTLTexture {
        let state: MTLComputePipelineState
        if let resample { state = resample }
        else {
            let source = "#include <metal_stdlib>\nusing namespace metal;\n" + ShaderSource.maskRemapPoint + "\n" + ShaderSource.maskResample
            let library = try device.makeLibrary(source: source, options: nil)
            guard let function = library.makeFunction(name: "mask_resample") else { throw GPUError.shaderFunctionMissing("mask_resample") }
            state = try device.makeComputePipelineState(function: function)
            resample = state
        }
        let texture = try GPU.makeTexture(device: device, width: seed.width, height: seed.height,
                                          usage: [.shaderRead, .shaderWrite], pixelFormat: .r8Unorm)
        guard let commandBuffer = queue.makeCommandBuffer() else { throw GPUError.noCommandQueue }
        guard let encoder = commandBuffer.makeComputeCommandEncoder() else { throw GPUError.noEncoder }
        encoder.setComputePipelineState(state)
        encoder.setTexture(seed, index: 0)
        encoder.setTexture(texture, index: 1)
        var extent = SIMD2(remap.extent.x, remap.extent.y)
        encoder.setBytes(&extent, length: MemoryLayout<SIMD2<Float>>.stride, index: 0)
        try BrushReplay.bind(remap.ratio, index: 1, encoder: encoder, device: device)
        encoder.dispatchPixels(state, width: seed.width, height: seed.height)
        encoder.endEncoding()
        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()
        if let error = commandBuffer.error { throw error }
        return texture
    }

    func upload(_ raster: MaskRaster) throws -> MTLTexture {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r8Unorm, width: raster.width, height: raster.height,
                                                                  mipmapped: false)
        descriptor.usage = .shaderRead
        descriptor.storageMode = .shared
        guard let texture = device.makeTexture(descriptor: descriptor) else { throw GPUError.textureAllocation }
        texture.label = "Mask seed"
        let w = raster.width, h = raster.height
        let flipped = [UInt8](unsafeUninitializedCapacity: w * h) { dst, initialized in
            raster.plane.withUnsafeBytes { src in
                let srcBase = src.baseAddress!
                let dstBase = UnsafeMutableRawPointer(dst.baseAddress!)
                for row in 0..<h {
                    memcpy(dstBase.advanced(by: (h - 1 - row) * w), srcBase.advanced(by: row * w), w)
                }
            }
            initialized = w * h
        }
        flipped.withUnsafeBytes {
            texture.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: $0.baseAddress!,
                            bytesPerRow: w)
        }
        return texture
    }

    public func prepare() throws { _ = try lock.withLock { try pipeline() } }

    private func pipeline() throws -> Pipelines {
        if let pipelines { return pipelines }
        let key = ObjectIdentifier(device)
        let made = try Self.sharedPipelineLock.withLock {
            if let existing = Self.sharedPipelinesByDevice[key] { return existing }
            let library = try device.makeLibrary(source: ShaderSource.maskRefiner, options: nil)
            func state(_ name: String) throws -> MTLComputePipelineState {
                guard let function = library.makeFunction(name: name) else { throw GPUError.shaderFunctionMissing(name) }
                return try device.makeComputePipelineState(function: function)
            }
            let built = Pipelines(field: try state("mask_refine_field"), guideFrame: try state("mask_refine_guide_frame"),
                                  guideFrameDirect: try state("mask_refine_guide_frame_direct"),
                                  down: try state("mask_refine_down"), termsBoxH: try state("mask_refine_terms_box_h"),
                                  boxH: try state("mask_refine_box_h"), boxVSolve: try state("mask_refine_box_v_solve"),
                                  out: try state("mask_refine_out"), featherH: try state("mask_feather_h"),
                                  featherV: try state("mask_feather_v"),
                                  featherDirect: try state("mask_feather_pass"), contrast: try state("mask_refine_contrast"),
                                  alphaField: try state("mask_refine_alpha_field"))
            Self.sharedPipelinesByDevice[key] = built
            return built
        }
        pipelines = made
        return made
    }

    func guideFrame(for frame: LinearFrame, size: MaskFieldSize) throws -> MTLTexture {
        try lock.withLock { try guideFrameLocked(for: frame, size: size) }
    }

    func guideFrameLocked(for frame: LinearFrame, size: MaskFieldSize) throws -> MTLTexture {
        guard frame.width > size.width || frame.height > size.height else { return frame.texture }
        let made = try pipeline()
        let texture = try GPU.makeTexture(device: device, width: size.width, height: size.height, usage: [.shaderRead, .shaderWrite])
        texture.label = "Mask guide frame"
        guard let commandBuffer = queue.makeCommandBuffer() else { throw GPUError.noCommandQueue }
        guard let encoder = commandBuffer.makeComputeCommandEncoder() else { throw GPUError.noEncoder }
        encoder.setTexture(frame.texture, index: 0)
        encoder.setTexture(texture, index: 1)
        func tile(_ tw: Int, _ th: Int) -> (stride: Int, bytes: Int) {
            let stride = (tw * frame.width + size.width - 1) / size.width + 4, rows = (th * frame.height + size.height - 1) / size.height + 4
            return (stride, (stride * rows * 8 + 15) / 16 * 16)
        }
        if let (tw, th) = [(16, 8), (8, 8), (8, 4)].first(where: { tile($0.0, $0.1).bytes <= device.maxThreadgroupMemoryLength }) {
            let (stride, bytes) = tile(tw, th)
            var params = GuideTile(stride: UInt32(stride), tw: UInt32(tw), th: UInt32(th), unused: 0)
            encoder.setComputePipelineState(made.guideFrame)
            encoder.setBytes(&params, length: MemoryLayout<GuideTile>.stride, index: 0)
            encoder.setThreadgroupMemoryLength(bytes, index: 0)
            encoder.dispatchThreadgroups(MTLSize(width: (size.width + tw - 1) / tw, height: (size.height + th - 1) / th, depth: 1),
                                         threadsPerThreadgroup: MTLSize(width: tw, height: th, depth: 1))
        } else {
            encoder.setComputePipelineState(made.guideFrameDirect)
            encoder.dispatchThreads(MTLSize(width: size.width, height: size.height, depth: 1),
                                    threadsPerThreadgroup: MTLSize(width: 16, height: 8, depth: 1))
        }
        encoder.endEncoding()
        commandBuffer.commit()
        withExtendedLifetime(frame) { commandBuffer.waitUntilCompleted() }
        if let error = commandBuffer.error { throw error }
        counts.guideFrames += 1
        return texture
    }

    func alphaViewLocked(_ ref: RasterRef, from given: (any MaskSeedProvider)?, remap: LensRemap? = nil) throws -> MTLTexture {
        let alpha = try seedTextureLocked(ref, from: given, remap: remap)
        guard let view = alpha.makeTextureView(pixelFormat: .r8Unorm, textureType: .type2D, levels: 0..<1, slices: 0..<1,
                                               swizzle: MTLTextureSwizzleChannels(red: .zero, green: .zero, blue: .zero, alpha: .red)) else {
            throw GPUError.textureAllocation
        }
        view.label = "Mask alpha"
        return view
    }

    func alphaFieldLocked(alpha: MTLTexture, size: MaskFieldSize) throws -> MTLTexture {
        let made = try pipeline()
        let texture = try GPU.makeTexture(device: device, width: size.width, height: size.height, usage: [.shaderRead, .shaderWrite],
                                          pixelFormat: .r16Float)
        texture.label = "Mask alpha field"
        guard let commandBuffer = queue.makeCommandBuffer() else { throw GPUError.noCommandQueue }
        guard let encoder = commandBuffer.makeComputeCommandEncoder() else { throw GPUError.noEncoder }
        encoder.setComputePipelineState(made.alphaField)
        encoder.setTexture(alpha, index: 0)
        encoder.setTexture(texture, index: 1)
        encoder.dispatchPixels(made.alphaField, width: size.width, height: size.height)
        encoder.endEncoding()
        commandBuffer.commit()
        withExtendedLifetime(alpha) { commandBuffer.waitUntilCompleted() }
        if let error = commandBuffer.error { throw error }
        return texture
    }

    func fieldLocked(coefficients: MTLTexture, guideFrame: MTLTexture, size: MaskFieldSize) throws -> MTLTexture {
        let made = try pipeline()
        let texture = try GPU.makeTexture(device: device, width: size.width, height: size.height, usage: [.shaderRead, .shaderWrite],
                                          pixelFormat: .r16Float)
        texture.label = "Mask refined field"
        guard let commandBuffer = queue.makeCommandBuffer() else { throw GPUError.noCommandQueue }
        guard let encoder = commandBuffer.makeComputeCommandEncoder() else { throw GPUError.noEncoder }
        encoder.setComputePipelineState(made.field)
        encoder.setTexture(guideFrame, index: 0)
        encoder.setTexture(coefficients, index: 1)
        encoder.setTexture(texture, index: 2)
        encoder.dispatchPixels(made.field, width: size.width, height: size.height)
        encoder.endEncoding()
        commandBuffer.commit()
        withExtendedLifetime((guideFrame, coefficients)) { commandBuffer.waitUntilCompleted() }
        if let error = commandBuffer.error { throw error }
        return texture
    }

    func field(coefficients: MTLTexture, guideFrame: MTLTexture, size: MaskFieldSize) throws -> MTLTexture {
        try lock.withLock { try fieldLocked(coefficients: coefficients, guideFrame: guideFrame, size: size) }
    }

    func featheredLocked(_ field: MTLTexture, feather: Float, size: MaskFieldSize) throws -> MTLTexture {
        let made = try pipeline()
        let sigma = MaskFeather.texelSigma(feather, size: size)
        let pooledAcross = try pool?.acquire(width: size.width, height: size.height, pixelFormat: .rg32Float)
        let across = try pooledAcross?.texture
            ?? GPU.makeTexture(device: device, width: size.width, height: size.height, usage: [.shaderRead, .shaderWrite], pixelFormat: .r32Float)
        across.label = "Mask feather pass"
        let texture = try GPU.makeTexture(device: device, width: size.width, height: size.height, usage: [.shaderRead, .shaderWrite],
                                          pixelFormat: .r16Float)
        texture.label = "Mask feathered field"
        guard let commandBuffer = queue.makeCommandBuffer() else { throw GPUError.noCommandQueue }
        guard let encoder = commandBuffer.makeComputeCommandEncoder() else { throw GPUError.noEncoder }
        for (vertical, from, to, s) in [(false, field, across, sigma.x), (true, across, texture, sigma.y)] {
            let weights = MaskFeather.weights(sigma: s)
            var pass = FeatherPass(radius: UInt32(weights.count - 1), vertical: vertical ? 1 : 0)
            encoder.setTexture(from, index: 0)
            encoder.setTexture(to, index: 1)
            encoder.setBytes(&pass, length: MemoryLayout<FeatherPass>.stride, index: 0)
            weights.withUnsafeBytes { encoder.setBytes($0.baseAddress!, length: $0.count, index: 1) }
            if pass.radius > UInt32(Self.featherTileRadius) {
                encoder.setComputePipelineState(made.featherDirect)
                encoder.dispatchPixels(made.featherDirect, width: size.width, height: size.height)
            } else if vertical {
                encoder.setComputePipelineState(made.featherV)
                encoder.dispatchThreadgroups(MTLSize(width: (size.width + 15) / 16, height: (size.height + 63) / 64, depth: 1),
                                             threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1))
            } else {
                encoder.setComputePipelineState(made.featherH)
                encoder.dispatchThreadgroups(MTLSize(width: (size.width + 127) / 128, height: size.height, depth: 1),
                                             threadsPerThreadgroup: MTLSize(width: 32, height: 1, depth: 1))
            }
        }
        encoder.endEncoding()
        commandBuffer.commit()
        withExtendedLifetime((field, across, pooledAcross)) { commandBuffer.waitUntilCompleted() }
        if let error = commandBuffer.error { throw error }
        counts.feathers += 1
        counts.lastFeatherSeconds = commandBuffer.gpuEndTime - commandBuffer.gpuStartTime
        return texture
    }

    func feathered(_ field: MTLTexture, feather: Float, size: MaskFieldSize) throws -> MTLTexture {
        try lock.withLock { try featheredLocked(field, feather: feather, size: size) }
    }

    static func bandRows(seedWidth: Int, seedHeight: Int, radius: Int, grid: Int) -> Int {
        let fit = workingSetBudget / (workingBytesPerPixel * max(seedWidth, 1)) - 4 * radius
        let rows = min(max(fit, grid), seedHeight)
        return grid == 2 && rows < seedHeight ? max(2, rows & ~1) : rows
    }

    func build(seed: MTLTexture, guideFrame: MTLTexture, parameters: MaskRefineParameters,
               bandRows requested: Int? = nil) throws -> (texture: MTLTexture, build: MaskRefineBuild) {
        try lock.withLock { try buildLocked(seed: seed, guideFrame: guideFrame, parameters: parameters, bandRows: requested) }
    }

    func buildLocked(seed: MTLTexture, guideFrame: MTLTexture, parameters: MaskRefineParameters,
                     bandRows requested: Int?) throws -> (texture: MTLTexture, build: MaskRefineBuild) {
        let made = try pipeline()
        let w = seed.width, h = seed.height, grid = parameters.grid
        let r = parameters.radius(seedWidth: w, seedHeight: h)
        let margin = 2 * r
        var rows = min(max(requested ?? Self.bandRows(seedWidth: w, seedHeight: h, radius: r, grid: grid), 1), h)
        if grid == 2, rows < h { rows = max(2, rows & ~1) }
        let textureRows = min(h, rows + 2 * margin)
        var pooled: [PooledTexture] = []
        func working(_ format: MTLPixelFormat, _ label: String) throws -> MTLTexture {
            if let pool, format == .rgba32Float {
                let held = try pool.acquire(width: w, height: textureRows, pixelFormat: format)
                pooled.append(held)
                return held.texture
            }
            let texture = try GPU.makeTexture(device: device, width: w, height: textureRows, usage: [.shaderRead, .shaderWrite],
                                              pixelFormat: format)
            texture.label = label
            return texture
        }
        let a = try working(.rgba32Float, "Refine A"), b = try working(.rgba32Float, "Refine B"), c = try working(.rgba32Float, "Refine C")
        let d = try working(.r32Float, "Refine D"), scratch = try working(.rgba32Float, "Refine scratch")
        let size = parameters.coefficientSize(seedWidth: w, seedHeight: h)
        let output = try GPU.makeTexture(device: device, width: size.width, height: size.height, usage: [.shaderRead, .shaderWrite])
        output.label = "Mask coefficients"
        var report = MaskRefineBuild(seedWidth: w, seedHeight: h, radius: r, bands: (h + rows - 1) / rows, bandRows: rows,
                                     workingBytes: [a, b, c, d, scratch].reduce(0) { $0 + $1.allocatedSize },
                                     outputBytes: output.allocatedSize)

        var band = Band(w: UInt32(w), h: UInt32(h), epsilon: parameters.epsilon, r: Int32(r), grid: UInt32(grid),
                        outWidth: UInt32(size.width), outHeight: UInt32(size.height))
        guard let commandBuffer = queue.makeCommandBuffer() else { throw GPUError.noCommandQueue }
        guard let encoder = commandBuffer.makeComputeCommandEncoder() else { throw GPUError.noEncoder }
        // Every band in one command buffer and one serial encoder: the working textures are reused band after band, and Metal orders
        // the reads after the writes.
        var y0 = 0
        let hGroupsX = (w + 255) / 256
        let vGroupsX = (w + 7) / 8
        let outGroupsX = (size.width + 7) / 8
        while y0 < h {
            let y1 = min(h, y0 + rows)
            let s = max(0, y0 - margin), e = min(h, y1 + margin)
            band.s = UInt32(s)
            band.rows = UInt32(e - s)
            band.outRow0 = UInt32(y0 / grid)
            band.outRows = UInt32((y1 + grid - 1) / grid - y0 / grid)
            let bandHeight = e - s
            encoder.setComputePipelineState(made.down)
            encoder.setTexture(guideFrame, index: 0)
            encoder.setTexture(seed, index: 1)
            encoder.setTexture(a, index: 2)
            encoder.setBytes(&band, length: MemoryLayout<Band>.stride, index: 0)
            encoder.dispatchThreads(MTLSize(width: w, height: bandHeight, depth: 1),
                                    threadsPerThreadgroup: MTLSize(width: 16, height: 8, depth: 1))
            encoder.setComputePipelineState(made.termsBoxH)
            encoder.setTexture(a, index: 0)
            encoder.setTexture(scratch, index: 1)
            encoder.setTexture(b, index: 2)
            encoder.setTexture(c, index: 3)
            encoder.setTexture(d, index: 4)
            encoder.setBytes(&band, length: MemoryLayout<Band>.stride, index: 0)
            encoder.dispatchThreadgroups(MTLSize(width: hGroupsX, height: bandHeight, depth: 1),
                                         threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1))
            encoder.setComputePipelineState(made.boxVSolve)
            encoder.setTexture(scratch, index: 0)
            encoder.setTexture(b, index: 1)
            encoder.setTexture(c, index: 2)
            encoder.setTexture(d, index: 3)
            encoder.setTexture(a, index: 4)
            encoder.setBytes(&band, length: MemoryLayout<Band>.stride, index: 0)
            encoder.dispatchThreadgroups(MTLSize(width: vGroupsX, height: (bandHeight + 31) / 32, depth: 1),
                                         threadsPerThreadgroup: MTLSize(width: 8, height: 32, depth: 1))
            encoder.setComputePipelineState(made.boxH)
            encoder.setTexture(a, index: 0)
            encoder.setTexture(scratch, index: 1)
            encoder.setBytes(&band, length: MemoryLayout<Band>.stride, index: 0)
            encoder.dispatchThreadgroups(MTLSize(width: hGroupsX, height: bandHeight, depth: 1),
                                         threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1))
            encoder.setComputePipelineState(made.out)
            encoder.setTexture(scratch, index: 0)
            encoder.setTexture(output, index: 1)
            encoder.setBytes(&band, length: MemoryLayout<Band>.stride, index: 0)
            let outRowsInt = Int(band.outRows)
            if grid == 1 {
                encoder.dispatchThreadgroups(MTLSize(width: outGroupsX, height: (outRowsInt + 31) / 32, depth: 1),
                                             threadsPerThreadgroup: MTLSize(width: 8, height: 32, depth: 1))
            } else {
                encoder.dispatchThreadgroups(MTLSize(width: outGroupsX, height: (outRowsInt + 15) / 16, depth: 1),
                                             threadsPerThreadgroup: MTLSize(width: 8, height: 16, depth: 1))
            }
            y0 = y1
        }
        if parameters.contrast != 1 {
            var gain = parameters.contrast
            encoder.setComputePipelineState(made.contrast)
            encoder.setTexture(output, index: 0)
            encoder.setBytes(&gain, length: MemoryLayout<Float>.stride, index: 0)
            encoder.dispatchPixels(made.contrast, width: size.width, height: size.height)
        }
        encoder.endEncoding()
        commandBuffer.commit()
        withExtendedLifetime((seed, guideFrame, a, b, c, d, scratch, pooled)) { commandBuffer.waitUntilCompleted() }
        if let error = commandBuffer.error { throw error }
        report.gpuSeconds = commandBuffer.gpuEndTime - commandBuffer.gpuStartTime
        counts.builds += 1
        counts.lastBuild = report
        return (output, report)
    }

    public static func guide(_ rgb: SIMD3<Float>) -> SIMD3<Float> {
        let c = SIMD3<Float>(max(rgb.x, 0), max(rgb.y, 0), max(rgb.z, 0))
        let y = (c * Rec2020.luma).sum(), d: Float = 1e-4
        return SIMD3(log2(y + d), log2((c.z + d) / (y + d)), log2((c.x + d) / (y + d))) / 8
    }

    static func reference(seed: MaskRaster, guide pixels: [SIMD3<Float>], guideWidth fw: Int, guideHeight fh: Int,
                          parameters: MaskRefineParameters) -> [SIMD4<Double>] {
        let w = seed.width, h = seed.height, r = parameters.radius(seedWidth: w, seedHeight: h)
        var guides = [SIMD3<Double>](repeating: .zero, count: w * h), values = [Double](repeating: 0, count: w * h)
        for y in 0..<h {
            let fy0 = Double(y) * Double(fh) / Double(h), fy1 = Double(y + 1) * Double(fh) / Double(h)
            for x in 0..<w {
                let fx0 = Double(x) * Double(fw) / Double(w), fx1 = Double(x + 1) * Double(fw) / Double(w)
                var sum = SIMD3<Double>.zero, weights = 0.0
                for yy in Int(fy0.rounded(.down))..<min(Int(fy1.rounded(.up)), fh) {
                    let wy = min(Double(yy + 1), fy1) - max(Double(yy), fy0)
                    for xx in Int(fx0.rounded(.down))..<min(Int(fx1.rounded(.up)), fw) {
                        let wx = min(Double(xx + 1), fx1) - max(Double(xx), fx0)
                        let p = pixels[yy * fw + xx]
                        sum += wx * wy * SIMD3(Double(p.x), Double(p.y), Double(p.z))
                        weights += wx * wy
                    }
                }
                let mean = sum / max(weights, 1e-6)
                let g = guide(SIMD3(Float(mean.x), Float(mean.y), Float(mean.z)))
                guides[y * w + x] = SIMD3(Double(g.x), Double(g.y), Double(g.z))
                values[y * w + x] = Double(seed.plane[(h - 1 - y) * w + x]) / 255
            }
        }
        func box<T: SIMD>(_ v: [T]) -> [T] where T.Scalar == Double {
            var across = v
            for y in 0..<h {
                for x in 0..<w {
                    var s = T()
                    for i in -r...r { s += v[y * w + min(max(x + i, 0), w - 1)] }
                    across[y * w + x] = s / Double(2 * r + 1)
                }
            }
            var out = across
            for y in 0..<h {
                for x in 0..<w {
                    var s = T()
                    for i in -r...r { s += across[min(max(y + i, 0), h - 1) * w + x] }
                    out[y * w + x] = s / Double(2 * r + 1)
                }
            }
            return out
        }
        let a = box(zip(guides, values).map { SIMD4($0.x, $0.y, $0.z, $1) })
        let gg = box(guides.map { SIMD8($0.x * $0.x, $0.x * $0.y, $0.x * $0.z, $0.y * $0.y, $0.y * $0.z, $0.z * $0.z, 0, 0) })
        let gp = box(zip(guides, values).map { SIMD4($0.x * $1, $0.y * $1, $0.z * $1, 0) })
        let e2 = Double(parameters.epsilon) * Double(parameters.epsilon)
        let solved: [SIMD4<Double>] = (0..<(w * h)).map { i in
            let mu = SIMD3(a[i].x, a[i].y, a[i].z), mp = a[i].w, s = gg[i], q = gp[i]
            let m = [[s[0] - mu.x * mu.x + e2, s[1] - mu.x * mu.y, s[2] - mu.x * mu.z],
                     [s[1] - mu.x * mu.y, s[3] - mu.y * mu.y + e2, s[4] - mu.y * mu.z],
                     [s[2] - mu.x * mu.z, s[4] - mu.y * mu.z, s[5] - mu.z * mu.z + e2]]
            let k = solve3(m, [q.x - mu.x * mp, q.y - mu.y * mp, q.z - mu.z * mp])
            return SIMD4(k[0], k[1], k[2], mp - (k[0] * mu.x + k[1] * mu.y + k[2] * mu.z))
        }
        let final = box(solved)
        guard parameters.grid == 2 else { return final }
        let size = parameters.coefficientSize(seedWidth: w, seedHeight: h)
        return (0..<(size.width * size.height)).map { i in
            let x0 = 2 * (i % size.width), y0 = 2 * (i / size.width), x1 = min(x0 + 1, w - 1), y1 = min(y0 + 1, h - 1)
            return (final[y0 * w + x0] + final[y0 * w + x1] + final[y1 * w + x0] + final[y1 * w + x1]) / 4
        }
    }

    private static func solve3(_ matrix: [[Double]], _ vector: [Double]) -> [Double] {
        var m = matrix, v = vector
        for column in 0..<3 {
            let pivot = (column..<3).max { abs(m[$0][column]) < abs(m[$1][column]) }!
            m.swapAt(column, pivot); v.swapAt(column, pivot)
            for row in (column + 1)..<3 {
                let f = m[row][column] / m[column][column]
                for k in column..<3 { m[row][k] -= f * m[column][k] }
                v[row] -= f * v[column]
            }
        }
        var x = [0.0, 0.0, 0.0]
        for row in stride(from: 2, through: 0, by: -1) {
            var s = v[row]
            for k in (row + 1)..<3 { s -= m[row][k] * x[k] }
            x[row] = s / m[row][row]
        }
        return x
    }

    public static func refined(_ coefficients: [SIMD4<Float>], width: Int, height: Int, uv: SIMD2<Float>, rgb: SIMD3<Float>) -> Float {
        let s = uv * SIMD2(Float(width), Float(height)) - 0.5
        let cell = s.rounded(.down), t = s - cell
        let x0 = min(max(Int(cell.x), 0), width - 1), x1 = min(max(Int(cell.x) + 1, 0), width - 1)
        let y0 = min(max(Int(cell.y), 0), height - 1), y1 = min(max(Int(cell.y) + 1, 0), height - 1)
        func at(_ x: Int, _ y: Int) -> SIMD4<Float> { coefficients[y * width + x] }
        let top = at(x0, y0) + (at(x1, y0) - at(x0, y0)) * t.x
        let bottom = at(x0, y1) + (at(x1, y1) - at(x0, y1)) * t.x
        let k = top + (bottom - top) * t.y
        let g = guide(rgb)
        return min(max(k.x * g.x + k.y * g.y + k.z * g.z + k.w, 0), 1)
    }
}

public final class MaskRefinementSession {
    public let guide: MaskGuideID
    public let fieldSize: MaskFieldSize
    public let perPixel: Bool
    let refiner: MaskRefiner
    private let frame: LinearFrame
    private let seeds: (any MaskSeedProvider)?
    private var frameTexture: MTLTexture?

    init(refiner: MaskRefiner, frame: LinearFrame, fieldSize: MaskFieldSize, seeds: (any MaskSeedProvider)?) {
        self.refiner = refiner
        self.frame = frame
        self.fieldSize = fieldSize
        self.seeds = seeds
        guide = frame.maskGuide
        perPixel = max(frame.width, frame.height) >= MaskRefiner.perPixelMinimumLongSide
    }

    public var shapes: any MaskSeedProvider { MaskRefinerShapes(refiner: refiner, given: seeds) }

    func guideFrame() throws -> MTLTexture {
        if let frameTexture { return frameTexture }
        let made = try refiner.guideFrame(for: frame, size: fieldSize)
        frameTexture = made
        return made
    }

    func remap(for s: SmartSelection) -> LensRemap? { frame.maskLens?.toMask(.smart(s)) }

    func coefficients(for selection: SmartSelection) throws -> MTLTexture {
        guard let raster = selection.raster else { throw MaskRefinerError.selectionPending(selection.kind) }
        if selection.edge == .matte {
            return try refiner.coefficients(MaskRefinementKey(guide: nil, raster: raster, parameters: nil, remap: remap(for: selection)), keep: perPixel) {
                try refiner.alphaViewLocked(raster, from: seeds, remap: remap(for: selection))
            }
        }
        let parameters = MaskRefineParameters.of(selection)
        let key = MaskRefinementKey(guide: guide, raster: raster, parameters: parameters, remap: remap(for: selection))
        return try refiner.coefficients(key, keep: perPixel) {
            let seed = try refiner.seedTextureLocked(raster, from: seeds, remap: remap(for: selection))
            return try refiner.buildLocked(seed: seed, guideFrame: try guideFrameLocked(), parameters: parameters, bandRows: nil).texture
        }
    }

    public func field(for selection: SmartSelection) throws -> MTLTexture {
        guard let raster = selection.raster else { throw MaskRefinerError.selectionPending(selection.kind) }
        let coefficients = try self.coefficients(for: selection)
        let refined: MTLTexture
        if selection.edge == .matte {
            let key = MaskRefinementKey(guide: nil, raster: raster, parameters: nil, field: fieldSize, remap: remap(for: selection))
            refined = try refiner.coefficients(key, keep: perPixel) { try refiner.alphaFieldLocked(alpha: coefficients, size: fieldSize) }
        } else {
            let key = MaskRefinementKey(guide: guide, raster: raster, parameters: MaskRefineParameters.of(selection), field: fieldSize, remap: remap(for: selection))
            refined = try refiner.coefficients(key, keep: perPixel) {
                try refiner.fieldLocked(coefficients: coefficients, guideFrame: try guideFrameLocked(), size: fieldSize)
            }
        }
        guard selection.feather > 0 else { return refined }
        return try refiner.feathered(refined, feather: selection.feather, size: fieldSize)
    }

    private func guideFrameLocked() throws -> MTLTexture {
        if let frameTexture { return frameTexture }
        let made = try refiner.guideFrameLocked(for: frame, size: fieldSize)
        frameTexture = made
        return made
    }
}

struct MaskRefinerShapes: MaskSeedProvider {
    let refiner: MaskRefiner
    let given: (any MaskSeedProvider)?
    func seed(for ref: RasterRef) throws -> MaskRaster {
        guard let store = given ?? refiner.seeds else { throw MaskRefinerError.noSeedStore }
        return try store.seed(for: ref)
    }
}

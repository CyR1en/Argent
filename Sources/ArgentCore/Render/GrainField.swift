import Foundation
import Metal

/// The grain noise the print pass reads: two tiles of unit-variance noise, one per layer in red,
/// green and blue, shaped to the dye clouds' power spectrum at an output's pixel pitch.
///
/// Each layer is white Gaussian noise blurred by the two cloud Gaussians (`GrainModel
/// .cloudSigmasMicrometres`) integrated over the pixel, wrapped at the tile's edge so it tiles
/// without a seam, made on the GPU (on the CPU it took 0.1 to 0.3 s a pitch in a release
/// build and up to 27 s in a debug one, measured). The print pass adds the two tiles at offsets from the frame's seed; their
/// sides, 1024 and 1021, share no factor, so the sum repeats only every 1,045,504 pixels. A
/// develop's tiles are made once per pitch, within 5 percent; below a quarter-pixel cloud the noise
/// is white, which all those pitches share. A picture smaller than its develop gets tiles of its
/// own, shaped like the develop's grain area-resized to it (`tiles(longSide:developLongSide:)`).
/// The last few tile pairs made are kept.
public final class GrainField: @unchecked Sendable {
    public static let sides = (1024, 1021)
    private static let kept = 4
    private static let pitchStep: Float = 1.05

    private struct Pipelines {
        let noise: MTLComputePipelineState
        let blur: MTLComputePipelineState
        let combine: MTLComputePipelineState
    }

    private let device: MTLDevice
    private let queue: MTLCommandQueue
    private let lock = NSLock()
    private var pipelines: Pipelines?
    private var tiles: [(key: Key, a: MTLTexture, b: MTLTexture, scale: Float)] = []

    /// What a tile pair holds.
    private enum Key: Hashable {
        /// A develop's: its pitch in 5 percent steps, 0 for white noise.
        case pitch(Int, silver: Bool)
        /// A smaller picture's: its develop's long side and its own.
        case resized(from: Int, to: Int, silver: Bool)
    }

    public init(device: MTLDevice, queue: MTLCommandQueue) {
        self.device = device
        self.queue = queue
    }

    /// Builds the tile kernels from `library`. Called where renderers are built, on one thread,
    /// since the shader library compiles lazily and is not thread-safe.
    public func prepare(library: MTLLibrary) throws {
        try lock.withLock {
            guard pipelines == nil else { return }
            func pipeline(_ name: String) throws -> MTLComputePipelineState {
                guard let function = library.makeFunction(name: name) else { throw GPUError.shaderFunctionMissing(name) }
                return try device.makeComputePipelineState(function: function)
            }
            pipelines = Pipelines(noise: try pipeline("grain_noise"), blur: try pipeline("grain_blur"),
                                  combine: try pipeline("grain_combine"))
        }
    }

    /// The two tiles for an output whose long side is `longSide` pixels, drawn at its own pitch: a
    /// develop's.
    public func tiles(longSide: Int) throws -> (MTLTexture, MTLTexture) {
        try tiles(longSide: longSide, silver: false)
    }

    private func tiles(longSide: Int, silver: Bool) throws -> (MTLTexture, MTLTexture) {
        let key = Self.bucket(longSide: longSide, silver: silver)
        let found = try tiles(for: .pitch(key, silver: silver)) { (Self.developKernels(bucket: key, silver: silver), 1) }
        return (found.a, found.b)
    }

    /// The tiles, and the grain's scale on the stock's sigma, for a picture `longSide` pixels long that
    /// stands for a develop `developLongSide` long. At the develop's size, or within a pixel of it, they are
    /// the develop's own at r(p). A smaller picture's noise has the statistics of the develop's grain
    /// area-resized to it (`GrainModel.resized`), so the picture and the develop resized to it carry the
    /// same grain (docs/manual-development-validation.md, "Grain tolerance, 2026-10-16").
    public func tiles(longSide: Int, developLongSide: Int, silver: Bool = false) throws -> (a: MTLTexture, b: MTLTexture, scale: Float) {
        guard developLongSide > longSide + 1 else {
            let (a, b) = try tiles(longSide: longSide, silver: silver)
            return (a, b, GrainModel.pixelRatio(longSide: longSide))
        }
        return try tiles(for: .resized(from: developLongSide, to: longSide, silver: silver)) {
            let develop = Self.developKernels(bucket: Self.bucket(longSide: developLongSide, silver: silver), silver: silver)
            let resized = GrainModel.resized(kernels: develop, from: developLongSide, to: longSide)
            return (resized.kernels, GrainModel.pixelRatio(longSide: developLongSide) * resized.sigma)
        }
    }

    /// The pitch of an output `longSide` pixels long in 5 percent steps; 0, white noise, below a
    /// quarter-pixel cloud.
    static func bucket(longSide: Int, silver: Bool = false) -> Int {
        let pitch = GrainModel.pitchMicrometres(longSide: longSide)
        let sigmas = cloudSigmas(silver: silver).map { $0 / pitch }
        return sigmas.max()! < 0.25 ? 0 : Int((log(pitch) / log(Self.pitchStep)).rounded())
    }

    /// A develop's kernels for a bucket: each cloud integrated over a pixel at the bucket's canonical pitch,
    /// so every request in a bucket gets the same grain, whatever frame came first.
    static func developKernels(bucket: Int, silver: Bool = false) -> [[Float]] {
        let bucketPitch = pow(Self.pitchStep, Float(bucket))
        return cloudSigmas(silver: silver).map { bucket == 0 ? kernel(sigma: 0) : kernel(sigma: $0 / bucketPitch) }
    }

    private static func cloudSigmas(silver: Bool) -> [Float] {
        silver ? [4.5, 9] : GrainModel.cloudSigmasMicrometres
    }

    /// The pair kept for `key`, or one made from `spec`'s kernels and kept with its scale.
    private func tiles(for key: Key, spec: () -> (kernels: [[Float]], scale: Float)) throws -> (a: MTLTexture, b: MTLTexture, scale: Float) {
        try lock.withLock {
            if let index = tiles.firstIndex(where: { $0.key == key }) {
                let found = tiles.remove(at: index)
                tiles.append(found)
                return (found.a, found.b, found.scale)
            }
            guard let pipelines else { throw GPUError.shaderFunctionMissing("grain_noise (GrainField.prepare was not called)") }
            let made = spec()
            let a = try texture(side: Self.sides.0, kernels: made.kernels, seed: 0x5eed_0001, pipelines: pipelines)
            let b = try texture(side: Self.sides.1, kernels: made.kernels, seed: 0x5eed_0002, pipelines: pipelines)
            tiles.append((key, a, b, made.scale))
            if tiles.count > Self.kept { tiles.removeFirst() }
            return (a, b, made.scale)
        }
    }

    /// How many tile pairs are kept now.
    var keptCount: Int { lock.withLock { tiles.count } }

    private func makeTexture(side: Int, format: MTLPixelFormat, usage: MTLTextureUsage) throws -> MTLTexture {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: side, height: side, mipmapped: false)
        descriptor.usage = usage
        descriptor.storageMode = .shared
        guard let texture = device.makeTexture(descriptor: descriptor) else { throw GPUError.textureAllocation }
        return texture
    }

    /// One tile: per cloud size, a field of white noise blurred across and down by that cloud's kernel;
    /// the fields summed and scaled to unit variance from the kernels' weights.
    private func texture(side: Int, kernels: [[Float]], seed: UInt32, pipelines: Pipelines) throws -> MTLTexture {
        let work: MTLTextureUsage = [.shaderRead, .shaderWrite]
        let output = try makeTexture(side: side, format: .rgba16Float, usage: [.shaderRead, .shaderWrite])
        guard let commandBuffer = queue.makeCommandBuffer() else { throw GPUError.noCommandQueue }
        var fields: [MTLTexture] = []
        var variance: Float = 0
        for (index, weights) in kernels.enumerated() {
            let noise = try makeTexture(side: side, format: .rgba32Float, usage: work)
            let scratch = try makeTexture(side: side, format: .rgba32Float, usage: work)
            var fieldSeed = seed &+ UInt32(index) &* 0x9e37_79b9
            try encode(pipelines.noise, textures: [noise], into: commandBuffer, side: side) { encoder in
                encoder.setBytes(&fieldSeed, length: 4, index: 0)
            }
            // A separable kernel's 2D sum of squares is the square of its 1D sum of squares.
            let squares = weights.reduce(0) { $0 + $1 * $1 }
            variance += squares * squares
            if weights.count > 1 {
                for horizontal in [true, false] {
                    let (from, to) = horizontal ? (noise, scratch) : (scratch, noise)
                    var params = (UInt32(weights.count / 2), UInt32(horizontal ? 1 : 0))
                    try encode(pipelines.blur, textures: [from, to], into: commandBuffer, side: side) { encoder in
                        encoder.setBytes(weights, length: weights.count * 4, index: 0)
                        encoder.setBytes(&params, length: 8, index: 1)
                    }
                }
            }
            fields.append(noise)
        }
        var scale = 1 / variance.squareRoot()
        try encode(pipelines.combine, textures: [fields[0], fields[fields.count - 1], output], into: commandBuffer, side: side) { encoder in
            encoder.setBytes(&scale, length: 4, index: 0)
        }
        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()
        if let error = commandBuffer.error { throw error }
        return output
    }

    private func encode(_ pipeline: MTLComputePipelineState, textures: [MTLTexture], into commandBuffer: MTLCommandBuffer,
                        side: Int, arguments: (MTLComputeCommandEncoder) -> Void) throws {
        guard let encoder = commandBuffer.makeComputeCommandEncoder() else { throw GPUError.noEncoder }
        encoder.setComputePipelineState(pipeline)
        for (index, texture) in textures.enumerated() { encoder.setTexture(texture, index: index) }
        arguments(encoder)
        encoder.dispatchPixels(pipeline, width: side, height: side)
        encoder.endEncoding()
    }

    /// The pixel-integrated Gaussian's weights: each tap is the Gaussian's mass over that pixel.
    static func kernel(sigma: Float) -> [Float] {
        guard sigma > 0.05 else { return [1] }
        let radius = max(1, Int((3 * sigma + 0.5).rounded(.up)))
        let weights = (-radius...radius).map { i -> Float in
            let scale = 1 / (sigma * Float(2).squareRoot())
            return 0.5 * (erf((Float(i) + 0.5) * scale) - erf((Float(i) - 0.5) * scale))
        }
        let total = weights.reduce(0, +)
        return weights.map { $0 / total }
    }
}

/// Full-resolution film-plane coordinates of a render of a crop. The default render covers the full gate.
public struct FilmGrainWindow: Sendable {
    public let x, y, width, height, fullLongSide: Int
    public init(x: Int, y: Int, width: Int, height: Int, fullLongSide: Int) throws {
        guard x >= 0, y >= 0, width > 0, height > 0, max(width, height) <= fullLongSide, fullLongSide <= Int(Int32.max),
            x <= fullLongSide - width, y <= fullLongSide - height
        else { throw StockError.badValue("invalid film grain window") }
        self.x = x; self.y = y; self.width = width; self.height = height; self.fullLongSide = fullLongSide
    }
}

/// On a reduced preview the brick still lives on the Develop grid. The output averages the
/// printed, positive samples over each exact pixel footprint, including fractional edge cells.
struct DyeCloudPrint {
    private struct Brick {
        var origin = SIMD2<Int32>.zero
        var fineOrigin = SIMD2<Int32>.zero
        var full, outputSize: SIMD2<Int32>
        var radius: Int32
        var seed: UInt32
        var amount: Float
        var toned: UInt32
        var ratios: SIMD2<Float>
        var grainOrigin: SIMD2<Int32> = .zero
        var fineLimit: SIMD2<Int32> = .zero
        var tileWidth: Int32 = 0
        var first: UInt32 = 1
        var last: UInt32 = 1
        var radiusS: Int32 = 0
        var radiusL: Int32 = 0
        var tileHeight: Int32 = 0
        var shiftM: UInt32 = 0
        var chunkW: Int32 = 0
        var chunkH: Int32 = 0
    }

    private struct WeightsKey: Hashable {
        let deviceID: UInt64
        let pitchBits: UInt64
        let d0Bits: UInt32
        let d1Bits: UInt32
    }

    private struct CachedWeights {
        let buffer: MTLBuffer
        let radius: Int
        let radiusS: Int
        let radiusL: Int
        let ratios: SIMD2<Float>
    }

    private struct SamplesKey: Hashable {
        let deviceID: UInt64
        let stockID: String
        let processID: String?
        let mediumID: String?
        let densityRangeBits: UInt32
        let sigmaSampleBits: UInt32
        let knotsCount: Int
    }

    private struct CurveKey: Hashable {
        let deviceID: UInt64
        let curves: ToneCurves
    }

    private final class ResourceCache: @unchecked Sendable {
        let lock = NSLock()
        var weights: [WeightsKey: CachedWeights] = [:]
        var samples: [SamplesKey: MTLBuffer] = [:]
        var curves: [CurveKey: (texture: MTLTexture, parameters: ToneCurveParameters)] = [:]
    }

    private static let cache = ResourceCache()

    static func finishCurves(_ curves: ToneCurves, gpu: GPU, placeholder: MTLTexture) throws -> (
        MTLTexture, ToneCurveParameters
    ) {
        guard curves.hasEffect else { return (placeholder, ToneCurveParameters()) }
        let key = CurveKey(deviceID: gpu.device.registryID, curves: curves)
        if let hit = cache.lock.withLock({ cache.curves[key] }) {
            return (hit.texture, hit.parameters)
        }
        var cp = ToneCurveParameters()
        let channels = try curves.compiled().channels
        let count = channels[0].samples.count
        cp.tableSize = UInt32(count)
        cp.finiteOutput = curves.version == "2026-10-09-curves-2" ? 1 : 0
        for c in channels.indices {
            cp.startSlope[c] = channels[c].startSlope; cp.endSlope[c] = channels[c].endSlope
            if channels[c].active { cp.activeMask |= 1 << UInt32(c) }
        }
        let curveTexture = try GPU.makeTexture(
            device: gpu.device, width: count, height: 1, usage: .shaderRead, pixelFormat: .rgba32Float)
        let values = (0..<count).map { i in
            SIMD4(channels[0].samples[i], channels[1].samples[i], channels[2].samples[i], channels[3].samples[i])
        }
        curveTexture.replace(
            region: MTLRegionMake2D(0, 0, count, 1), mipmapLevel: 0, withBytes: values, bytesPerRow: count * 16)
        cache.lock.withLock {
            if cache.curves.count >= 8 { cache.curves.removeAll() }
            cache.curves[key] = (curveTexture, cp)
        }
        return (curveTexture, cp)
    }

    private static func cachedWeights(device: MTLDevice, diameters: [Float], pitch: Double) throws -> CachedWeights {
        let key = WeightsKey(deviceID: device.registryID, pitchBits: pitch.bitPattern,
                             d0Bits: diameters[0].bitPattern, d1Bits: diameters[1].bitPattern)
        if let hit = cache.lock.withLock({ cache.weights[key] }) { return hit }
        let kernels = diameters.map { diameter in
            let taps = GrainField.kernel(sigma: Float(Double(diameter) * sqrt(4.082) / (2 * Double.pi * pitch)))
            let norm = sqrt(taps.reduce(0) { $0 + $1 * $1 })
            return taps.suffix(from: taps.count / 2).map { $0 / norm }
        }
        let radiusS = kernels[0].count - 1
        let radiusL = kernels[1].count - 1
        let radius = max(radiusS, radiusL)
        let taps = (0...radius).map { i in
            SIMD2(i < kernels[0].count ? kernels[0][i] : 0, i < kernels[1].count ? kernels[1][i] : 0)
        }
        guard let buffer = device.makeBuffer(bytes: taps, length: taps.count * 8, options: .storageModeShared) else {
            throw GPUError.textureAllocation
        }
        let ratios = SIMD2(diameters.map { Float(GrainModel.apertureRatio(diameter: Double($0), pitch: pitch)) })
        let entry = CachedWeights(buffer: buffer, radius: radius, radiusS: radiusS, radiusL: radiusL, ratios: ratios)
        cache.lock.withLock {
            if cache.weights.count >= 16 { cache.weights.removeAll() }
            cache.weights[key] = entry
        }
        return entry
    }

    private static func cachedSamples(device: MTLDevice, stock: Stock, grain: GrainTable, model: StructuralGrain) throws -> MTLBuffer {
        let midSigma = grain.sigma48[grain.sigma48.count / 2].first ?? 0
        let key = SamplesKey(deviceID: device.registryID, stockID: stock.id,
                             processID: stock.resolvedProcessID, mediumID: stock.resolvedPrintMediumID,
                             densityRangeBits: stock.densityRange.bitPattern,
                             sigmaSampleBits: midSigma.bitPattern, knotsCount: model.densityKnotsNet.count)
        if let hit = cache.lock.withLock({ cache.samples[key] }) { return hit }
        var table = grain.sampled().enumerated().map { i, sigma -> SIMD4<Float> in
            let d = Float(i) / 255 * stock.densityRange, knots = model.densityKnotsNet,
                shares = model.fineVarianceShare48
            let high = knots.firstIndex(where: { $0 >= d }) ?? knots.count - 1, low = max(0, high - 1)
            let t = low == high ? 0 : min(1, max(0, (d - knots[low]) / (knots[high] - knots[low])))
            return SIMD4(sigma, shares[low] + t * (shares[high] - shares[low]))
        }
        table[0] = SIMD4(.zero, table[0].w)  // A positive variable with zero mean has zero variance.
        guard let buffer = device.makeBuffer(bytes: table, length: table.count * 16, options: .storageModeShared) else {
            throw GPUError.textureAllocation
        }
        cache.lock.withLock {
            if cache.samples.count >= 24 { cache.samples.removeAll() }
            cache.samples[key] = buffer
        }
        return buffer
    }

    private static func align16(_ bytes: Int) -> Int { (bytes + 15) & ~15 }

    private static func nativeTGBytes(radius: Int, sr: Int) -> Int {
        let horizHalfs = ((16 + 2 * radius) * 32 * 3 + 7) & ~7
        let grainBytes = horizHalfs * 2 + 256 * 3 * 4
        var sharpBytes = 0
        if sr > 0 && sr <= 6 {
            let totalLuma = (32 + 2 * sr) * (16 + 2 * sr)
            let lumaFloats = (totalLuma + 3) & ~3
            let hBlurFloats = 32 * (16 + 2 * sr)
            sharpBytes = (lumaFloats + hBlurFloats) * 4
        }
        return align16(max(grainBytes, sharpBytes))
    }

    private static func reducedTGBytes(ow: Int, oh: Int, cW: Int, cH: Int, radius: Int, sr: Int, shiftM: UInt32) -> Int {
        let zaHalfs = (cW * cH * 3 + 7) & ~7
        let horizHalfs = (((cH + 2 * radius) * cW * 3) + 7) & ~7
        let grainBytes = (2 * zaHalfs + horizHalfs + 256 * 3) * 2
        var sharpBytes = 0
        if sr > 0 && sr <= 6 {
            let totalLuma = (ow + 2 * sr) * (oh + 2 * sr)
            let lumaFloats = (totalLuma + 3) & ~3
            let hBlurFloats = ow * (oh + 2 * sr)
            sharpBytes = (lumaFloats + hBlurFloats) * 4
        }
        let reduceBytes = shiftM > 5 ? 32 * 16 : 0
        return align16(max(grainBytes, max(sharpBytes, reduceBytes)))
    }

    /// Pick `(ow, oh, shiftM, chunkW, chunkH, tgBytes)` maximizing GPU occupancy (`<= 16 KB` TG memory when possible)
    /// and minimizing halo redundancy for any downsampled ratio.
    private static func reducedTilePlan(
        outW: Int, outH: Int, fw: Int, fh: Int, radius: Int, sr: Int, maxTGMem: Int
    ) -> (ow: Int, oh: Int, shiftM: UInt32, cW: Int, cH: Int, tgBytes: Int)? {
        let candidates: [(ow: Int, oh: Int, shiftM: UInt32)] = [
            (16, 16, 0), (16, 8, 1), (8, 16, 1),
            (8, 8, 2), (8, 4, 3), (4, 8, 3),
            (4, 4, 4), (4, 2, 5), (2, 4, 5),
            (1, 1, 8),
        ]
        // Prefer 1-chunk plans fitting in 16 KB (2+ concurrent threadgroups per core on Apple Silicon).
        let softCap = min(16384, maxTGMem)
        var best: (ow: Int, oh: Int, shiftM: UInt32, cW: Int, cH: Int, tgBytes: Int, score: Double)?
        for cap in [softCap, maxTGMem] {
            for c in candidates {
                let maxFineX = (c.ow * fw + outW - 1) / outW + 1
                let maxFineY = (c.oh * fh + outH - 1) / outH + 1
                if c.ow == 1 && c.oh == 1 { continue }
                let cW = min(maxFineX, 40)
                let cH = min(maxFineY, 32)
                guard maxFineX <= cW, maxFineY <= cH else { continue } // single-chunk fit
                let tg = reducedTGBytes(ow: c.ow, oh: c.oh, cW: cW, cH: cH, radius: radius, sr: sr, shiftM: c.shiftM)
                guard tg <= cap else { continue }
                // Score: maximize useful fine pixels per (innov halo area * TG memory slot)
                let haloArea = Double((cW + 2 * radius) * (cH + 2 * radius))
                let fineArea = Double(cW * cH)
                let eff = fineArea / haloArea
                let slots = Double(max(1, maxTGMem / max(1, tg)))
                let score = eff * min(slots, 2.0) * (1.0 + 0.05 * Double(c.ow * c.oh) / 256.0)
                if best == nil || score > best!.score {
                    best = (c.ow, c.oh, c.shiftM, cW, cH, tg, score)
                }
            }
            if let best { return (best.ow, best.oh, best.shiftM, best.cW, best.cH, best.tgBytes) }
        }
        // Extreme downscale (e.g. 1x1 thumbnail): 1x1 output pixel with M = 256, chunked in 24x16 fine blocks.
        let cW = min(24, fw), cH = min(16, fh)
        let tg = reducedTGBytes(ow: 1, oh: 1, cW: cW, cH: cH, radius: radius, sr: sr, shiftM: 8)
        guard tg <= maxTGMem else { return nil }
        return (1, 1, 8, cW, cH, tg)
    }

    @discardableResult static func encode(
        gpu: GPU, frame: LinearFrame, stock: Stock, settings: DevelopSettings,
        densities: MTLTexture, output: MTLTexture, lut: MTLTexture, params: PrintParams,
        tone: [SIMD4<Float>]?, presence: PresencePrintParameters, window: FilmGrainWindow? = nil, sharpening: [Float]? = nil,
        into cb: MTLCommandBuffer
    ) throws -> Int {
        guard let model = stock.structuralGrain, let grain = stock.grain else { return 0 }
        let n = max(frame.width, frame.height)
        let developed = GrainModel.developLongSide(longSide: n, scale: frame.scale)
        let fw =
            window?.width ?? frame.picture?.width
            ?? max(frame.width, Int((Double(frame.width) * Double(developed) / Double(n)).rounded()))
        let fh =
            window?.height ?? frame.picture?.height
            ?? max(frame.height, Int((Double(frame.height) * Double(developed) / Double(n)).rounded()))
        let pitch = Double(settings.filmFormat.longEdgeMicrometres) / Double(window?.fullLongSide ?? max(fw, fh))
        let diameters = [model.bandCloudDiametersUm[0], model.bandCloudDiametersUm.last!]
        let wCache = try cachedWeights(device: gpu.device, diameters: diameters, pitch: pitch)
        let weights = wCache.buffer
        let radius = wCache.radius
        let samples = try cachedSamples(device: gpu.device, stock: stock, grain: grain, model: model)
        var brick = Brick(
            full: SIMD2(Int32(fw), Int32(fh)), outputSize: SIMD2(Int32(frame.width), Int32(frame.height)),
            radius: Int32(radius), seed: settings.grainSeed, amount: settings.grain, toned: tone == nil ? 0 : 1,
            ratios: wCache.ratios)
        brick.grainOrigin = SIMD2(Int32(window?.x ?? 0), Int32(window?.y ?? 0))
        brick.radiusS = Int32(wCache.radiusS)
        brick.radiusL = Int32(wCache.radiusL)

        let pipes = try gpu.filmPipelines()
        let curves = settings.manual.adjustments.curves
        var (curveTexture, cp) = try Self.finishCurves(curves, gpu: gpu, placeholder: densities)
        var printParams = params, manual = try settings.manual.parameters, presence = presence,
            info = PrintToneTableInfo()
        let tone = tone ?? [.zero]
        let sharpWeights = sharpening ?? [1]
        let sr = max(Int(printParams.sharpenRadius), Int(printParams.scalingRadius))
        let maxTGMem = gpu.device.maxThreadgroupMemoryLength

        func bindFast(_ e: MTLComputeCommandEncoder) {
            for (i, t) in [densities, output, lut, curveTexture, pipes.cloudGammaLUT].enumerated() {
                e.setTexture(t, index: i)
            }
            e.setBytes(&brick, length: MemoryLayout<Brick>.stride, index: 0)
            e.setBuffer(weights, offset: 0, index: 1)
            e.setBuffer(samples, offset: 0, index: 2)
            e.setBytes(&printParams, length: MemoryLayout<PrintParams>.stride, index: 3)
            e.setBytes(&manual, length: MemoryLayout<ManualCurveParameters>.stride, index: 4)
            e.setBytes(&cp, length: MemoryLayout<ToneCurveParameters>.stride, index: 5)
            e.setBytes(&presence, length: MemoryLayout<PresencePrintParameters>.stride, index: 6)
            e.setBytes(tone, length: tone.count * 16, index: 7)
            e.setBytes(&info, length: MemoryLayout<PrintToneTableInfo>.stride, index: 8)
            e.setBytes(sharpWeights, length: sharpWeights.count * MemoryLayout<Float>.stride, index: 9)
        }

        // Large-frame SLC-resident strip pipeline: 1.03x innovation halo, zero TG grain bloat, max GPU occupancy.
        if radius <= 16, max(fw, fh) > 1024,
           pipes.cloudStripH.maxTotalThreadsPerThreadgroup >= 256,
           pipes.cloudStripPrintNative.maxTotalThreadsPerThreadgroup >= 256,
           pipes.cloudStripPrintReduced.maxTotalThreadsPerThreadgroup >= 256,
           pipes.cloudStripPrintReduced.threadExecutionWidth >= 32 {
            final class StripKeepAlive: @unchecked Sendable {
                let textures: [PooledTexture]
                init(_ textures: [PooledTexture]) { self.textures = textures }
            }
            let isNative = (fw == frame.width && fh == frame.height)
            let targetFineStrip = isNative ? 128 : 64
            let stripOutRows = isNative ? targetFineStrip : max(1, (targetFineStrip * frame.height) / fh)
            let maxFineRows = isNative ? min(targetFineStrip, fh)
                : min(fh, (stripOutRows * fh + frame.height - 1) / frame.height + 1)
            let hHeight = maxFineRows + 2 * radius
            let stripHA = try gpu.texturePool.acquire(width: fw, height: hHeight)
            let stripHB = try gpu.texturePool.acquire(width: fw, height: hHeight)
            var keepAlive: [PooledTexture] = [stripHA, stripHB]
            let stripHCols = max(1, 256 - 2 * radius)
            brick.chunkW = Int32(stripHCols)

            if isNative {
                let vTGBytes = align16(max((16 + 2 * radius) * 32 * 8,
                                           sr > 0 && sr <= 6 ? (((32 + 2 * sr) * (16 + 2 * sr) + 3) & ~3 + 32 * (16 + 2 * sr)) * 4 : 16))
                if vTGBytes <= maxTGMem {
                    for y0 in stride(from: 0, to: frame.height, by: stripOutRows) {
                        let y1 = min(frame.height, y0 + stripOutRows)
                        let fineRows = y1 - y0
                        brick.origin = SIMD2(0, Int32(y0))
                        brick.fineOrigin = SIMD2(0, Int32(y0))
                        brick.fineLimit = SIMD2(Int32(fw), Int32(y1))
                        guard let eh = cb.makeComputeCommandEncoder() else { throw GPUError.noEncoder }
                        eh.setComputePipelineState(pipes.cloudStripH)
                        eh.setTexture(stripHA.texture, index: 0)
                        eh.setTexture(stripHB.texture, index: 1)
                        eh.setBytes(&brick, length: MemoryLayout<Brick>.stride, index: 0)
                        eh.setBuffer(weights, offset: 0, index: 1)
                        eh.dispatchThreadgroups(MTLSize(width: (fw + stripHCols - 1) / stripHCols, height: fineRows + 2 * radius, depth: 1),
                                                threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1))
                        eh.endEncoding()

                        guard let ep = cb.makeComputeCommandEncoder() else { throw GPUError.noEncoder }
                        ep.setComputePipelineState(pipes.cloudStripPrintNative)
                        bindFast(ep)
                        ep.setTexture(stripHA.texture, index: 5)
                        ep.setTexture(stripHB.texture, index: 6)
                        ep.setThreadgroupMemoryLength(vTGBytes, index: 0)
                        ep.dispatchThreadgroups(MTLSize(width: (frame.width + 31) / 32, height: (fineRows + 15) / 16, depth: 1),
                                                threadsPerThreadgroup: MTLSize(width: 32, height: 8, depth: 1))
                        ep.endEncoding()
                    }
                    let retained = StripKeepAlive(keepAlive)
                    cb.addCompletedHandler { _ in withExtendedLifetime(retained) {} }
                    return samples.allocatedSize + weights.allocatedSize + stripHA.texture.allocatedSize + stripHB.texture.allocatedSize
                }
            } else if frame.width >= 32, frame.height >= 32 {
                // Choose M cooperating threads per output pixel matching horizontal footprint width for coalesced reads & zero tail divergence.
                let ratio = Double(fw) / Double(frame.width)
                let (ow, oh, shiftM): (Int, Int, UInt32) =
                    ratio >= 6.0 ? (8, 4, 3) :
                    ratio >= 3.0 ? (8, 8, 2) :
                    ratio >= 1.7 ? (16, 8, 1) :
                    (32, 8, 0)
                let sharpTG = sr > 0 && sr <= 6
                    ? align16((((ow + 2 * sr) * (oh + 2 * sr) + 3) & ~3 + ow * (oh + 2 * sr)) * 4) : 16
                let vTG = align16((16 + 2 * radius) * 32 * 8)
                if sharpTG <= maxTGMem, vTG <= maxTGMem {
                    let stripA = try gpu.texturePool.acquire(width: fw, height: maxFineRows)
                    let stripB = try gpu.texturePool.acquire(width: fw, height: maxFineRows)
                    keepAlive.append(stripA)
                    keepAlive.append(stripB)
                    brick.tileWidth = Int32(ow)
                    brick.tileHeight = Int32(oh)
                    brick.shiftM = shiftM
                    for y0 in stride(from: 0, to: frame.height, by: stripOutRows) {
                        let y1 = min(frame.height, y0 + stripOutRows)
                        let fineTop = y0 * fh / frame.height
                        let fineBot = (y1 * fh + frame.height - 1) / frame.height
                        let fineRows = fineBot - fineTop
                        brick.origin = SIMD2(0, Int32(y0))
                        brick.fineOrigin = SIMD2(0, Int32(fineTop))
                        brick.fineLimit = SIMD2(Int32(fw), Int32(fineBot))
                        brick.chunkH = Int32(y1)

                        guard let eh = cb.makeComputeCommandEncoder() else { throw GPUError.noEncoder }
                        eh.setComputePipelineState(pipes.cloudStripH)
                        eh.setTexture(stripHA.texture, index: 0)
                        eh.setTexture(stripHB.texture, index: 1)
                        eh.setBytes(&brick, length: MemoryLayout<Brick>.stride, index: 0)
                        eh.setBuffer(weights, offset: 0, index: 1)
                        eh.dispatchThreadgroups(MTLSize(width: (fw + stripHCols - 1) / stripHCols, height: fineRows + 2 * radius, depth: 1),
                                                threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1))
                        eh.endEncoding()

                        guard let ev = cb.makeComputeCommandEncoder() else { throw GPUError.noEncoder }
                        ev.setComputePipelineState(pipes.cloudStripV)
                        ev.setTexture(stripHA.texture, index: 0)
                        ev.setTexture(stripHB.texture, index: 1)
                        ev.setTexture(stripA.texture, index: 2)
                        ev.setTexture(stripB.texture, index: 3)
                        ev.setBytes(&brick, length: MemoryLayout<Brick>.stride, index: 0)
                        ev.setBuffer(weights, offset: 0, index: 1)
                        ev.setThreadgroupMemoryLength(vTG, index: 0)
                        ev.dispatchThreadgroups(MTLSize(width: (fw + 31) / 32, height: (fineRows + 15) / 16, depth: 1),
                                                threadsPerThreadgroup: MTLSize(width: 32, height: 8, depth: 1))
                        ev.endEncoding()

                        guard let ep = cb.makeComputeCommandEncoder() else { throw GPUError.noEncoder }
                        ep.setComputePipelineState(pipes.cloudStripPrintReduced)
                        bindFast(ep)
                        ep.setTexture(stripA.texture, index: 5)
                        ep.setTexture(stripB.texture, index: 6)
                        ep.setThreadgroupMemoryLength(sharpTG, index: 0)
                        ep.dispatchThreadgroups(MTLSize(width: (frame.width + ow - 1) / ow,
                                                        height: ((y1 - y0) + oh - 1) / oh, depth: 1),
                                                threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1))
                        ep.endEncoding()
                    }
                    let retained = StripKeepAlive(keepAlive)
                    cb.addCompletedHandler { _ in withExtendedLifetime(retained) {} }
                    return samples.allocatedSize + weights.allocatedSize
                        + stripHA.texture.allocatedSize + stripHB.texture.allocatedSize
                        + stripA.texture.allocatedSize + stripB.texture.allocatedSize
                }
            }
        }

        if radius <= 16, fw == frame.width, fh == frame.height,
           pipes.cloudPrintNative.maxTotalThreadsPerThreadgroup >= 256 {
            let tgBytes = nativeTGBytes(radius: radius, sr: sr)
            if tgBytes <= maxTGMem {
                guard let e = cb.makeComputeCommandEncoder() else { throw GPUError.noEncoder }
                e.setComputePipelineState(pipes.cloudPrintNative)
                bindFast(e)
                e.setThreadgroupMemoryLength(tgBytes, index: 0)
                let groups = MTLSize(width: (frame.width + 31) / 32, height: (frame.height + 15) / 16, depth: 1)
                e.dispatchThreadgroups(groups, threadsPerThreadgroup: MTLSize(width: 32, height: 8, depth: 1))
                e.endEncoding()
                return samples.allocatedSize + weights.allocatedSize
            }
        }

        if radius <= 16,
           pipes.cloudPrintReduced.maxTotalThreadsPerThreadgroup >= 256,
           pipes.cloudPrintReduced.threadExecutionWidth >= 32,
           let plan = reducedTilePlan(outW: frame.width, outH: frame.height, fw: fw, fh: fh,
                                      radius: radius, sr: sr, maxTGMem: maxTGMem) {
            brick.tileWidth = Int32(plan.ow)
            brick.tileHeight = Int32(plan.oh)
            brick.shiftM = plan.shiftM
            brick.chunkW = Int32(plan.cW)
            brick.chunkH = Int32(plan.cH)
            guard let e = cb.makeComputeCommandEncoder() else { throw GPUError.noEncoder }
            e.setComputePipelineState(pipes.cloudPrintReduced)
            bindFast(e)
            e.setThreadgroupMemoryLength(plan.tgBytes, index: 0)
            let groups = MTLSize(width: (frame.width + plan.ow - 1) / plan.ow,
                                 height: (frame.height + plan.oh - 1) / plan.oh, depth: 1)
            e.dispatchThreadgroups(groups, threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1))
            e.endEncoding()
            return samples.allocatedSize + weights.allocatedSize
        }

        let span = max(1, 256 - 2 * max(0, radius - 16))
        let tw = max(1, (span - 1) * frame.width / fw), th = max(1, (span - 1) * frame.height / fh)
        func end(_ pos: Int, _ full: Int, _ n: Int) -> Int { (pos * full + n - 1) / n }
        let width = min(span, fw, end(tw, fw, frame.width) + 1)
        let coreHeight = min(span, fh, end(th, fh, frame.height) + 1)
        let height = coreHeight + 2 * radius
        let a = try gpu.makeTexture(width: width, height: height), b = try gpu.makeTexture(width: width, height: height)
        let splitsFootprint =
            (fw + frame.width - 1) / frame.width + 1 > span || (fh + frame.height - 1) / frame.height + 1 > span
        guard let partial = gpu.device.makeBuffer(length: splitsFootprint ? tw * th * 16 : 16) else {
            throw GPUError.textureAllocation
        }
        for y in stride(from: 0, to: frame.height, by: th) {
            for x in stride(from: 0, to: frame.width, by: tw) {
                let w = min(tw, frame.width - x), h = min(th, frame.height - y)
                let left = x * fw / frame.width, top = y * fh / frame.height
                let right = end(x + w, fw, frame.width), bottom = end(y + h, fh, frame.height)
                brick.origin = SIMD2(Int32(x), Int32(y)); brick.tileWidth = Int32(w)
                for fy in stride(from: top, to: bottom, by: coreHeight) {
                    for fx in stride(from: left, to: right, by: width) {
                        let edgeX = min(right, fx + width), edgeY = min(bottom, fy + coreHeight)
                        brick.fineOrigin = SIMD2(Int32(fx), Int32(fy))
                        brick.fineLimit = SIMD2(Int32(edgeX), Int32(edgeY))
                        brick.first = fx == left && fy == top ? 1 : 0
                        brick.last = edgeX == right && edgeY == bottom ? 1 : 0
                        guard let noise = cb.makeComputeCommandEncoder() else { throw GPUError.noEncoder }
                        noise.setComputePipelineState(pipes.cloudHorizontal)
                        noise.setBytes(&brick, length: MemoryLayout<Brick>.stride, index: 0);
                        noise.setBuffer(weights, offset: 0, index: 1)
                        noise.setTexture(a, index: 0); noise.setTexture(b, index: 1)
                        noise.dispatchPixels(pipes.cloudHorizontal, width: edgeX - fx, height: edgeY - fy + 2 * radius)
                        noise.endEncoding()
                        guard let e = cb.makeComputeCommandEncoder() else { throw GPUError.noEncoder }
                        e.setComputePipelineState(pipes.cloudPrint)
                        for (i, t) in [densities, output, lut, a, b, curveTexture].enumerated() {
                            e.setTexture(t, index: i)
                        }
                        e.setBytes(&brick, length: MemoryLayout<Brick>.stride, index: 0);
                        e.setBuffer(weights, offset: 0, index: 1)
                        e.setBuffer(samples, offset: 0, index: 2);
                        e.setBytes(&printParams, length: MemoryLayout<PrintParams>.stride, index: 3)
                        e.setBytes(&manual, length: MemoryLayout<ManualCurveParameters>.stride, index: 4)
                        e.setBytes(&cp, length: MemoryLayout<ToneCurveParameters>.stride, index: 5)
                        e.setBytes(&presence, length: MemoryLayout<PresencePrintParameters>.stride, index: 6)
                        e.setBytes(tone, length: tone.count * 16, index: 7);
                        e.setBytes(&info, length: MemoryLayout<PrintToneTableInfo>.stride, index: 8)
                        e.setBuffer(partial, offset: 0, index: 9)
                        e.setBytes(sharpWeights, length: sharpWeights.count * MemoryLayout<Float>.stride, index: 10)
                        e.dispatchPixels(pipes.cloudPrint, width: w, height: h); e.endEncoding()
                    }
                }
            }
        }
        return a.allocatedSize + b.allocatedSize + partial.allocatedSize + samples.allocatedSize + weights.allocatedSize
    }
}

import Foundation
import Metal
import MetalPerformanceShaders

/// Halation: light that crossed the emulsion, reflected from the base and came back as a red
/// and orange glow around the brightest things in the frame (docs/M3-research.md, section 4).
///
/// It is computed once per frame as a global field at low resolution, since a halo reaches
/// across the frame, and added to the light before the Negative LUT, so the film's own response
/// shapes it. The source is each pixel's light after the Rated at gain past a soft knee at
/// +2.5 stops over mid-gray (half a stop wide), area-averaged into the field. The spread is a
/// sum of Gaussians with sigmas from 0.5a to 16a, `a` the stock's radius on a 36 mm film plane,
/// weighted to the halo a 0.10 mm base returns: light reflected at the base's back surface, past
/// the critical angle from 152 micrometres out, through an antihalation undercoat that leaves
/// almost nothing past 400 (`bake/tools/halation_geometry.py`, docs/research/film.md section
/// 4.4). Until 2026-10-07 the weights followed the research's heavy-tailed kernel
/// (1 + r^2/a^2)^-1.5, which put half the halo beyond 300 micrometres and a tenth beyond 1.5 mm;
/// now half lies inside 170 and nine tenths inside 360. Red takes the halo whole, green the
/// stock's share, blue none; the total is the stock's strength times the source's energy.
public final class HalationField {
    /// The halation source weights each pixel by its overlap with the field texel.
    public static let currentVersion = "2026-11-29-1"

    /// The field's long side; smaller frames use their own size.
    public static let fieldLongSide = 1024
    public static let thresholdStops: Float = 2.5
    public static let kneeStops: Float = 0.5
    /// Gaussian sigmas as multiples of `a`, and their weights: the geometry's fit at an undercoat
    /// of 0.4 per pass, rounded. The wider four stay at zero, so the field's passes and the mix
    /// keep their shape if a stock ever needs a tail.
    public static let mixture: [(scale: Float, weight: Float)] = [
        (0.5, 0.30), (1, 0.70), (2, 0), (4, 0), (8, 0), (16, 0),
    ]

    struct SourceParams {
        var threshold: Float
        var knee: Float
        var gain: Float
        var storageScale: Float
    }

    private struct MixParams {
        var w0: Float, w1: Float, w2: Float, w3: Float, w4: Float, w5: Float
        var red: Float, green: Float
    }

    private let gpu: GPU
    let source: MTLComputePipelineState
    let mix: MTLComputePipelineState
    private let placeholders: ManualSceneInputs.Placeholders

    public init(gpu: GPU) throws {
        let pipelines = try gpu.filmPipelines()
        self.gpu = gpu
        source = pipelines.halationSource
        mix = pipelines.halationMix
        placeholders = try ManualSceneInputs.Placeholders(gpu: gpu)
    }

    /// The field for `frame` exposed `exposureStops` off box speed, through `halation`, in the
    /// frame's linear light before the rating's gain; its size is the field's. `manual` must not
    /// need tone tables; `FilmRenderer` makes those for a gain-table compiler's tone controls.
    public func field(for frame: LinearFrame, exposureStops: Float, halation: Stock.Halation,
                      manual: ManualRenderSettings = .identity) throws -> PooledTexture {
        try field(for: frame, exposureStops: exposureStops, halation: halation, scene: try ManualSceneInputs(manual))
    }

    func field(for frame: LinearFrame, exposureStops: Float, halation: Stock.Halation,
               scene: ManualSceneInputs) throws -> PooledTexture {
        try timedField(for: frame, exposureStops: exposureStops, halation: halation, scene: scene).texture
    }

    func timedField(for frame: LinearFrame, exposureStops: Float, halation: Stock.Halation,
                    scene: ManualSceneInputs) throws -> (texture: PooledTexture, seconds: Double) {
        guard let commandBuffer = gpu.queue.makeCommandBuffer() else { throw GPUError.noCommandQueue }
        let (output, scratch) = try encodeField(for: frame, exposureStops: exposureStops, halation: halation, scene: scene,
                                                into: commandBuffer)
        commandBuffer.commit()
        withExtendedLifetime((frame, scratch)) { commandBuffer.waitUntilCompleted() }
        if let error = commandBuffer.error { throw error }
        return (output, commandBuffer.gpuEndTime-commandBuffer.gpuStartTime)
    }

    /// `timedField`'s passes, encoded into `commandBuffer` for a render to run with its own; the field, and the textures it is made
    /// through, which must outlive the buffer.
    func encodeField(for frame: LinearFrame, exposureStops: Float, halation: Stock.Halation, scene: ManualSceneInputs,
                     into commandBuffer: MTLCommandBuffer) throws -> (texture: PooledTexture, scratch: [PooledTexture]) {
        var refinements = scene.parameters
        let longSide = max(frame.width, frame.height)
        let fieldLong = min(Self.fieldLongSide, longSide)
        let width = max(1, Int((Float(frame.width) * Float(fieldLong) / Float(longSide)).rounded()))
        let height = max(1, Int((Float(frame.height) * Float(fieldLong) / Float(longSide)).rounded()))
        let sourceTexture = try gpu.texturePool.acquire(width: width, height: height)
        let output = try gpu.texturePool.acquire(width: width, height: height)
        // Only the parts the mixture weighs are blurred. A part it weighs at 0 adds exactly nothing to the mix, from any finite
        // texture, so the mix reads a weighed part's blur in its place.
        var blurred: [PooledTexture?] = []
        for part in Self.mixture { blurred.append(part.weight != 0 ? try gpu.texturePool.acquire(width: width, height: height) : nil) }

        let gain = exp2(exposureStops)
        let threshold = 0.18 * exp2(Self.thresholdStops)
        let storageScale = exp2(-Self.storageStops(exposureStops: exposureStops, scene: scene))
        var sourceParams = SourceParams(threshold: threshold,
                                        knee: threshold * (exp2(Self.kneeStops / 2) - exp2(-Self.kneeStops / 2)),
                                        gain: gain, storageScale: storageScale)
        guard let sourceEncoder = commandBuffer.makeComputeCommandEncoder() else { throw GPUError.noEncoder }
        // A field pixel reads every frame pixel its footprint touches, so a frame pixel on a footprint's edge is read by each
        // field pixel that shares it: 2.8 times the scene evaluations of whole blocks at a preview's 1504 px and 1.3 times at
        // 7008 px. On a masked preview's render that adds 0.35 ms of GPU time (M5 Pro).
        let source = scene.masks?.pipelines.halationSource ?? self.source
        sourceEncoder.setComputePipelineState(source)
        sourceEncoder.setTexture(frame.texture, index: 0)
        sourceEncoder.setTexture(sourceTexture.texture, index: 1)
        sourceEncoder.setTexture(scene.base ?? placeholders.base, index: 2)
        sourceEncoder.setBytes(&sourceParams, length: MemoryLayout<SourceParams>.stride, index: 0)
        sourceEncoder.setBytes(&refinements, length: MemoryLayout<ManualCurveParameters>.stride, index: 1)
        sourceEncoder.setBuffer(scene.tables ?? placeholders.tables, offset: 0, index: 2)
        scene.masks?.bind(to: sourceEncoder)
        scene.presence.bind(to: sourceEncoder, placeholders: placeholders)
        sourceEncoder.dispatchPixels(source, width: width, height: height)
        sourceEncoder.endEncoding()
        // `a` in field pixels: the stock's radius against the field's pitch on a 36 mm frame.
        let radius = halation.radiusMicrometres / (GrainModel.filmLongEdgeMicrometres / Float(fieldLong))
        for (index, part) in Self.mixture.enumerated() {
            guard let destination = blurred[index] else { continue }
            let blur = MPSImageGaussianBlur(device: gpu.device, sigma: radius * part.scale)
            blur.edgeMode = .zero
            blur.encode(commandBuffer: commandBuffer, sourceTexture: sourceTexture.texture,
                        destinationTexture: destination.texture)
        }
        let weighed = blurred.compactMap { $0 }
        guard let stand = weighed.first else { throw StockError.badValue("halation mixture weighs no part") }
        let w = Self.mixture.map { $0.weight * halation.strength / gain / storageScale }
        var mixParams = MixParams(w0: w[0], w1: w[1], w2: w[2], w3: w[3], w4: w[4], w5: w[5], red: 1, green: halation.greenShare)
        guard let mixEncoder = commandBuffer.makeComputeCommandEncoder() else { throw GPUError.noEncoder }
        let mix = scene.masks?.pipelines.halationMix ?? self.mix
        mixEncoder.setComputePipelineState(mix)
        for (index, texture) in blurred.enumerated() { mixEncoder.setTexture((texture ?? stand).texture, index: index) }
        mixEncoder.setTexture(output.texture, index: 6)
        mixEncoder.setBytes(&mixParams, length: MemoryLayout<MixParams>.stride, index: 0)
        mixEncoder.dispatchPixels(mix, width: width, height: height)
        mixEncoder.endEncoding()
        return (output, [sourceTexture] + weighed)
    }

    /// The stops the source is stored under. Scene EV can move a finite half-float sample past the source texture's range. Store the
    /// halo source in power-of-two scaled units and undo that scale in the mix. This preserves its energy without extra textures; identity
    /// keeps the old units and rounding. The two logistic region weights sum to less than one; the gain-table compilers' tables carry
    /// their own largest gain, and masks bring a bound of their own, from their sliders, since their law's limits are +32 and +8.
    /// Presence's scene stages add the most they can raise light; without them every storage scale is today's.
    static func storageStops(exposureStops: Float, scene: ManualSceneInputs) -> Float {
        let a = scene.adjustments
        let presence = scene.presence.maximumGainStops
        if let masks = scene.masks {
            return min(ceil(max(0, exposureStops + max(0, a.exposureEV) + masks.maximumExposure + masks.maximumGain + presence)),
                       LocalMaskInputs.storageStopsLimit)
        }
        let sceneStops = scene.parameters.sceneTables != 0 ? scene.maximumGain : max(0, max(a.highlights, a.shadows)) * 0.015
        guard presence > 0 else {
            return scene.parameters.sceneActive == 0 ? 0 : ceil(max(0, exposureStops + max(0, a.exposureEV) + sceneStops))
        }
        let light = scene.parameters.sceneActive == 0 ? 0 : sceneStops
        return ceil(max(0, exposureStops + max(0, a.exposureEV) + light + presence))
    }
}

extension HalationField {
    struct ReturnedExposure {
        let texture: MTLTexture
        let transport: SIMD4<Float>
        let allocatedBytes: Int
    }

    /// How `layer_restrict_tile` takes a restriction from `fine` to `coarse` cells: its threadgroup of cells, the widest run of fine
    /// columns a tile reads, and the fine rows it holds at a time. `nil` when cells are too few fine pixels across for tiles to
    /// pay, or a tile's rows do not fit, and `layer_restrict` takes it, one cell to a thread. The two kernels give the same bits.
    static func restrictTile(fine: (Int, Int), coarse: (Int, Int), pipeline: MTLComputePipelineState,
                             memory: Int) -> (size: MTLSize, span: Int, chunk: Int)? {
        let size = MTLSize(width: 32, height: 8, depth: 1)
        guard fine.0 >= 4 * coarse.0, fine.1 >= 4 * coarse.1,
              pipeline.maxTotalThreadsPerThreadgroup >= size.width * size.height else { return nil }
        // The kernel's own bounds of a tile's fine columns, in its integer arithmetic (both truncate toward zero).
        func low(_ c: Int, _ nf: Int, _ nc: Int) -> Int { max(0, ((2 * c - 1) * nf) / (2 * nc) - 1) }
        func high(_ c: Int, _ nf: Int, _ nc: Int) -> Int { min(nf, ((2 * c + 3) * nf) / (2 * nc) + 1) }
        var span = 0
        for first in stride(from: 0, to: coarse.0, by: size.width) {
            let last = min(first + size.width, coarse.0) - 1
            span = max(span, high(last, fine.0, coarse.0) - low(first, fine.0, coarse.0))
        }
        func rounded(_ bytes: Int) -> Int { (bytes + 15) / 16 * 16 }
        let budget = min(memory, 32768) - rounded(span * 8) - rounded(span * 4) - 16
        let chunk = min(16, budget / max(1, span * 8))
        guard span > 0, chunk >= 1 else { return nil }
        return (size, span, min(chunk, max(1, 16384 / (span * 8))))
    }

    /// U transposed times the current cell areas. The 2-D weights factor into these two axes.
    static func areas(_ fine: [Float], count: Int) -> [Float] {
        var coarse = [Double](repeating: 0, count: count)
        for (i, w) in fine.enumerated() {
            let p = (Double(i) + 0.5) * Double(count) / Double(fine.count) - 0.5
            let lo = Int(floor(p)), f = p - Double(lo)
            coarse[max(0, lo)] += Double(w) * (1 - f)
            coarse[min(count - 1, lo + 1)] += Double(w) * f
        }
        return coarse.map(Float.init)
    }

    /// Form the annulus on the actual discrete lattice, before convolution. The least
    /// wide/narrow ratio occurs at the center for these nested Gaussians.
    static func stencil(sigma: SIMD2<Double>, weights: SIMD2<Double>) -> (radius: Int, taps: [Float]) {
        let r = Int(ceil(4 * sigma.max()))
        func gaussian(_ s: Double) -> [Double] {
            let row = (-r...r).map { exp(-0.5 * pow(Double($0) / max(s, 1e-8), 2)) }
            let mass = row.reduce(0, +)
            return row.map { $0 / mass }
        }
        let a = gaussian(sigma.x), b = gaussian(sigma.y)
        let mass = weights.x + weights.y
        var w = weights
        if w.x < 0 {
            let ratio = min(-w.x / w.y, pow(b[r] / a[r], 2), 1 - 1e-10)
            w.y = mass / (1 - ratio)
            w.x = mass - w.y
        }
        var taps = [Float]()
        for j in a.indices {
            for i in a.indices {
                taps.append(Float(max(0, w.x * a[i] * a[j] + w.y * b[i] * b[j])))
            }
        }
        return (r, taps)
    }

    func returnedExposure(
        from input: MTLTexture, scale: Float, gate: Float, halation h: Stock.Halation,
        into cb: MTLCommandBuffer
    ) throws -> ReturnedExposure {
        let pipeline = try gpu.filmPipelines()
        let authored = h.ringWeights ?? Self.mixture.map(\.weight)
        let mass = authored.reduce(0, +)
        guard authored.count == 6, mass.isFinite, mass > 0, authored.dropFirst().allSatisfy({ $0 >= 0 }),
            authored[0] >= 0 || authored[0] + authored[1] > 0
        else {
            throw StockError.badValue("halation ring needs positive mass and a nonnegative realizable annulus")
        }
        let weights = authored.map { $0 / mass }
        let threshold = 0.18 * exp2(h.thresholdStops)
        let beta = h.strength / (1 + h.strength), sg = h.strength * h.greenShare
        let transport = SIMD4(
            beta, h.greenShareMode == .returnRatio ? sg / (1 + sg) : beta * h.greenShare, 0, threshold)
        var finest = input
        var wx = [Float](repeating: 1, count: input.width), wy = [Float](repeating: 1, count: input.height)
        var levels: [(texture: MTLTexture, hasScatter: Bool)] = []
        var allocated = 0
        func buffer(_ values: [Float]) throws -> MTLBuffer {
            guard let b = gpu.device.makeBuffer(bytes: values, length: values.count * 4) else {
                throw GPUError.textureAllocation
            }
            allocated += b.allocatedSize
            return b
        }
        func field(_ w: Int, _ h: Int) throws -> MTLTexture {
            let t = try GPU.makeTexture(
                device: gpu.device, width: w, height: h, usage: [.shaderRead, .shaderWrite], pixelFormat: .rg32Float)
            allocated += t.allocatedSize
            return t
        }
        let radiusUm = Double(h.radiusMicrometres)
        guard radiusUm.isFinite, radiusUm > 0, radiusUm <= 2000, gate.isFinite, gate > 0 else {
            throw StockError.badValue("halation radiusMicrometres must be finite and within (0, 2000]")
        }
        let last = max(1, weights.lastIndex(where: { $0 != 0 }) ?? 1)
        // Size the finest pyramid level so sigma stays <= 3.5 field pixels (r <= 14, side <= 29)
        // on full-res 35 mm / medium-format develops, including wide-radius stocks like CineStill 800T.
        let targetLongSide = Int(min(512.0, max(64.0, floor(3.5 * Double(gate) / radiusUm))))
        let firstFactor = max(2, Int(ceil(Double(max(input.width, input.height)) / Double(targetLongSide))))
        for lobe in 1...last {
            let factor = lobe == 1 ? firstFactor : 2
            let w = (finest.width + factor - 1) / factor, hh = (finest.height + factor - 1) / factor
            let down = try field(w, hh), result = try field(w, hh)
            var source = lobe == 1 ? SIMD2(threshold, 1 / scale) : .zero
            guard let d = cb.makeComputeCommandEncoder() else { throw GPUError.noEncoder }
            d.setTexture(finest, index: 0); d.setTexture(down, index: 1)
            d.setBuffer(try buffer(wx), offset: 0, index: 0); d.setBuffer(try buffer(wy), offset: 0, index: 1)
            d.setBytes(&source, length: 8, index: 2)
            if let tile = Self.restrictTile(fine: (finest.width, finest.height), coarse: (w, hh), pipeline: pipeline.restrictLayerTile,
                                            memory: gpu.device.maxThreadgroupMemoryLength) {
                var chunk = Int32(tile.chunk)
                d.setComputePipelineState(pipeline.restrictLayerTile)
                d.setBytes(&chunk, length: 4, index: 3)
                // Threadgroup lengths are whole multiples of 16 bytes.
                func rounded(_ bytes: Int) -> Int { (bytes + 15) / 16 * 16 }
                d.setThreadgroupMemoryLength(rounded(tile.chunk * tile.span * 8), index: 0)
                d.setThreadgroupMemoryLength(rounded(tile.span * 8), index: 1)
                d.setThreadgroupMemoryLength(rounded(tile.span * 4), index: 2)
                d.dispatchThreadgroups(MTLSize(width: (w + tile.size.width - 1) / tile.size.width,
                                               height: (hh + tile.size.height - 1) / tile.size.height, depth: 1),
                                       threadsPerThreadgroup: tile.size)
            } else {
                d.setComputePipelineState(pipeline.restrictLayer)
                d.dispatchPixels(pipeline.restrictLayer, width: w, height: hh)
            }
            d.endEncoding()
            wx = Self.areas(wx, count: w); wy = Self.areas(wy, count: hh)
            let pair = SIMD2(lobe == 1 ? Double(weights[0]) : 0, Double(weights[lobe]))
            levels.append((result, pair != .zero))
            finest = down
            guard pair != .zero else { continue }
            let radius = Double(h.radiusMicrometres / gate) * Double(max(w, hh))
            let sigma = radius * pow(2, Double(lobe - 1))
            let maxStencilRadius = 32
            guard sigma.isFinite, sigma >= 0, sigma <= Double(maxStencilRadius) / 4 else {
                throw StockError.badValue("halation stencil exceeds the supported radius of \(maxStencilRadius) field pixels")
            }
            let side = 2 * Int(ceil(4 * sigma)) + 1
            let maxTapVisits = 1 << 28
            guard side > 0, w * hh <= maxTapVisits / (side * side) else {
                throw StockError.badValue("halation stencil exceeds the scatter work limit for this field size")
            }
            let stencil = Self.stencil(sigma: SIMD2(sigma * 0.5, sigma), weights: pair)
            guard let k = cb.makeComputeCommandEncoder() else { throw GPUError.noEncoder }
            k.setComputePipelineState(pipeline.scatterLayer)
            k.setTexture(down, index: 0); k.setTexture(result, index: 1)
            var r = Int32(stencil.0)
            k.setBuffer(try buffer(stencil.1), offset: 0, index: 0); k.setBytes(&r, length: 4, index: 1)
            k.setBuffer(try buffer(wx), offset: 0, index: 2); k.setBuffer(try buffer(wy), offset: 0, index: 3)
            k.dispatchPixels(pipeline.scatterLayer, width: w, height: hh); k.endEncoding()
        }
        for i in levels.indices.dropFirst().reversed() {
            let (out, hasScatter) = levels[i - 1]
            var accumulate: UInt32 = hasScatter ? 1 : 0
            guard let u = cb.makeComputeCommandEncoder() else { throw GPUError.noEncoder }
            u.setComputePipelineState(pipeline.accumulateLayer)
            u.setTexture(levels[i].texture, index: 0); u.setTexture(out, index: 1)
            u.setBytes(&accumulate, length: 4, index: 0)
            u.dispatchPixels(pipeline.accumulateLayer, width: out.width, height: out.height); u.endEncoding()
        }
        return ReturnedExposure(texture: levels[0].texture, transport: transport, allocatedBytes: allocated)
    }
}

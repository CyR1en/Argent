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
    private let zeroBlur: MTLTexture
    private let cacheLock = NSLock()
    private var planCache: [PyramidKey: PyramidPlan] = [:]

    public init(gpu: GPU) throws {
        let pipelines = try gpu.filmPipelines()
        self.gpu = gpu
        source = pipelines.halationSource
        mix = pipelines.halationMix
        placeholders = try ManualSceneInputs.Placeholders(gpu: gpu)
        let zero = try gpu.makeTexture(width: 1, height: 1, usage: .shaderRead)
        let zeros: [Float16] = [0, 0, 0, 1]
        zeros.withUnsafeBytes {
            zero.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0, withBytes: $0.baseAddress!, bytesPerRow: 8)
        }
        zeroBlur = zero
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

    func encodeField(for frame: LinearFrame, exposureStops: Float, halation: Stock.Halation,
                     scene: ManualSceneInputs, into commandBuffer: MTLCommandBuffer) throws -> (texture: PooledTexture, keepAlive: [PooledTexture]) {
        var refinements = scene.parameters
        let longSide = max(frame.width, frame.height)
        let fieldLong = min(Self.fieldLongSide, longSide)
        let width = max(1, Int((Float(frame.width) * Float(fieldLong) / Float(longSide)).rounded()))
        let height = max(1, Int((Float(frame.height) * Float(fieldLong) / Float(longSide)).rounded()))
        let sourceTexture = try gpu.texturePool.acquire(width: width, height: height)
        let output = try gpu.texturePool.acquire(width: width, height: height)
        var blurred: [PooledTexture?] = []
        var keepAlive: [PooledTexture] = [sourceTexture]
        for part in Self.mixture {
            if part.weight != 0 {
                let tex = try gpu.texturePool.acquire(width: width, height: height)
                blurred.append(tex)
                keepAlive.append(tex)
            } else {
                blurred.append(nil)
            }
        }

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
        for (index, part) in Self.mixture.enumerated() where part.weight != 0 {
            let blur = MPSImageGaussianBlur(device: gpu.device, sigma: radius * part.scale)
            blur.edgeMode = .zero
            blur.encode(commandBuffer: commandBuffer, sourceTexture: sourceTexture.texture,
                        destinationTexture: blurred[index]!.texture)
        }
        let w = Self.mixture.map { $0.weight * halation.strength / gain / storageScale }
        var mixParams = MixParams(w0: w[0], w1: w[1], w2: w[2], w3: w[3], w4: w[4], w5: w[5], red: 1, green: halation.greenShare)
        guard let mixEncoder = commandBuffer.makeComputeCommandEncoder() else { throw GPUError.noEncoder }
        let mix = scene.masks?.pipelines.halationMix ?? self.mix
        mixEncoder.setComputePipelineState(mix)
        for (index, texture) in blurred.enumerated() { mixEncoder.setTexture(texture?.texture ?? zeroBlur, index: index) }
        mixEncoder.setTexture(output.texture, index: 6)
        mixEncoder.setBytes(&mixParams, length: MemoryLayout<MixParams>.stride, index: 0)
        mixEncoder.dispatchPixels(mix, width: width, height: height)
        mixEncoder.endEncoding()
        return (output, keepAlive)
    }

    func timedField(for frame: LinearFrame, exposureStops: Float, halation: Stock.Halation,
                    scene: ManualSceneInputs) throws -> (texture: PooledTexture, seconds: Double) {
        guard let commandBuffer = gpu.queue.makeCommandBuffer() else { throw GPUError.noCommandQueue }
        let (output, keepAlive) = try encodeField(for: frame, exposureStops: exposureStops, halation: halation, scene: scene, into: commandBuffer)
        commandBuffer.commit()
        withExtendedLifetime((frame, keepAlive)) { commandBuffer.waitUntilCompleted() }
        if let error = commandBuffer.error { throw error }
        return (output, commandBuffer.gpuEndTime-commandBuffer.gpuStartTime)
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
    private struct RestrictParams {
        var threshold: Float
        var invScale: Float
        var unitWeights: UInt32
        var unused: UInt32 = 0
    }

    private struct ScatterParams {
        var radius: Int32
        var wA: Float
        var wB: Float
        var flags: UInt32
    }

    private struct PyramidKey: Hashable {
        let width: Int
        let height: Int
        let gateBits: UInt32
        let radiusBits: UInt32
        let weightsBits: [UInt32]
    }

    private struct LevelPlan {
        let width: Int
        let height: Int
        let factor: Int
        let hasScatter: Bool
        let wxIn: MTLBuffer?
        let wyIn: MTLBuffer?
        let wxOut: MTLBuffer
        let wyOut: MTLBuffer
        let uniformX: Bool
        let uniformY: Bool
        let radius: Int
        let separable: Bool
        let wA: Float
        let wB: Float
        let taps1D: [SIMD2<Float>]
        let taps2D: MTLBuffer?
    }

    private struct PyramidPlan {
        let levels: [LevelPlan]
        let bufferBytes: Int
    }

    struct ReturnedExposure {
        let output: PooledTexture
        let keepAlive: [PooledTexture]
        var texture: MTLTexture { output.texture }
        let transport: SIMD4<Float>
        let allocatedBytes: Int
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

    private func buildPlan(width: Int, height: Int, gate: Float, halation h: Stock.Halation, weights: [Float]) throws -> PyramidPlan {
        let key = PyramidKey(width: width, height: height, gateBits: gate.bitPattern,
                             radiusBits: h.radiusMicrometres.bitPattern, weightsBits: weights.map(\.bitPattern))
        if let cached = cacheLock.withLock({ planCache[key] }) { return cached }

        let radiusUm = Double(h.radiusMicrometres)
        let last = max(1, weights.lastIndex(where: { $0 != 0 }) ?? 1)
        // Size the finest pyramid level so sigma stays <= 3.5 field pixels (r <= 14, side <= 29)
        // on full-res 35 mm / medium-format develops, including wide-radius stocks like CineStill 800T.
        let targetLongSide = Int(min(512.0, max(64.0, floor(3.5 * Double(gate) / radiusUm))))
        let firstFactor = max(2, Int(ceil(Double(max(width, height)) / Double(targetLongSide))))

        var bufferBytes = 0
        func makeBuffer(_ values: [Float]) throws -> MTLBuffer {
            guard let b = gpu.device.makeBuffer(bytes: values, length: values.count * 4, options: .storageModeShared) else {
                throw GPUError.textureAllocation
            }
            bufferBytes += b.allocatedSize
            return b
        }

        var curW = width, curH = height
        var wx = [Float](repeating: 1, count: width), wy = [Float](repeating: 1, count: height)
        var prevWxBuf: MTLBuffer? = nil, prevWyBuf: MTLBuffer? = nil
        var plans: [LevelPlan] = []
        for lobe in 1...last {
            let factor = lobe == 1 ? firstFactor : 2
            let w = (curW + factor - 1) / factor, hh = (curH + factor - 1) / factor
            let wxNext = Self.areas(wx, count: w), wyNext = Self.areas(wy, count: hh)
            let wxOutBuf = try makeBuffer(wxNext), wyOutBuf = try makeBuffer(wyNext)
            let pair = SIMD2(lobe == 1 ? Double(weights[0]) : 0, Double(weights[lobe]))
            let hasScatter = pair != .zero

            let minX = wxNext.min() ?? 1, maxX = wxNext.max() ?? 1
            let minY = wyNext.min() ?? 1, maxY = wyNext.max() ?? 1
            let spreadX = maxX > 0 ? Double(maxX - minX) / Double(maxX) : 0
            let spreadY = maxY > 0 ? Double(maxY - minY) / Double(maxY) : 0
            let uniformX = spreadX <= 1e-7
            let uniformY = spreadY <= 1e-7

            var r = 0
            var separable = false
            var wA: Float = 0, wB: Float = 0
            var taps1D: [SIMD2<Float>] = []
            var taps2DBuf: MTLBuffer? = nil

            if hasScatter {
                let radius = Double(h.radiusMicrometres / gate) * Double(max(w, hh))
                let sigma = radius * pow(2, Double(lobe - 1))
                let maxStencilRadius = 32
                guard sigma.isFinite, sigma >= 0, sigma <= Double(maxStencilRadius) / 4 else {
                    throw StockError.badValue("halation stencil exceeds the supported radius of \(maxStencilRadius) field pixels")
                }
                r = Int(ceil(4 * sigma))
                let side = 2 * r + 1
                let maxTapVisits = 1 << 28
                guard side > 0, w * hh <= maxTapVisits / (side * side) else {
                    throw StockError.badValue("halation stencil exceeds the scatter work limit for this field size")
                }
                func gaussian(_ s: Double) -> [Double] {
                    let row = (-r...r).map { exp(-0.5 * pow(Double($0) / max(s, 1e-8), 2)) }
                    let total = row.reduce(0, +)
                    return row.map { $0 / total }
                }
                let a = gaussian(sigma * 0.5), b = gaussian(sigma)
                let mass = pair.x + pair.y
                var wPair = pair
                if wPair.x < 0 {
                    let ratio = min(-wPair.x / wPair.y, pow(b[r] / a[r], 2), 1 - 1e-10)
                    wPair.y = mass / (1 - ratio)
                    wPair.x = mass - wPair.y
                }
                wA = Float(wPair.x)
                wB = Float(wPair.y)
                let ratioSafe: Bool
                if wPair.x >= 0 {
                    ratioSafe = true
                } else {
                    let bound = (b[r] / (a[r] + spreadX)) * (b[r] / (a[r] + spreadY))
                    ratioSafe = (-wPair.x / wPair.y) <= bound * (1 - 1e-6)
                }
                if ratioSafe && r <= 32 {
                    separable = true
                    taps1D = (0...r).map { k in SIMD2(Float(a[r + k]), Float(b[r + k])) }
                } else {
                    let st = Self.stencil(sigma: SIMD2(sigma * 0.5, sigma), weights: pair)
                    taps2DBuf = try makeBuffer(st.1)
                }
            }

            plans.append(LevelPlan(width: w, height: hh, factor: factor, hasScatter: hasScatter,
                                   wxIn: prevWxBuf, wyIn: prevWyBuf, wxOut: wxOutBuf, wyOut: wyOutBuf,
                                   uniformX: uniformX, uniformY: uniformY, radius: r, separable: separable,
                                   wA: wA, wB: wB, taps1D: taps1D, taps2D: taps2DBuf))
            wx = wxNext; wy = wyNext
            prevWxBuf = wxOutBuf; prevWyBuf = wyOutBuf
            curW = w; curH = hh
        }

        let plan = PyramidPlan(levels: plans, bufferBytes: bufferBytes)
        cacheLock.withLock {
            if planCache.count >= 8 { planCache.removeAll() }
            planCache[key] = plan
        }
        return plan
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
        let radiusUm = Double(h.radiusMicrometres)
        guard radiusUm.isFinite, radiusUm > 0, radiusUm <= 2000, gate.isFinite, gate > 0 else {
            throw StockError.badValue("halation radiusMicrometres must be finite and within (0, 2000]")
        }
        let plan = try buildPlan(width: input.width, height: input.height, gate: gate, halation: h, weights: weights)

        let threshold = 0.18 * exp2(h.thresholdStops)
        let beta = h.strength / (1 + h.strength), sg = h.strength * h.greenShare
        let transport = SIMD4(
            beta, h.greenShareMode == .returnRatio ? sg / (1 + sg) : beta * h.greenShare, 0, threshold)

        var finest = input
        var levels: [(texture: PooledTexture, hasScatter: Bool)] = []
        var keepAlive: [PooledTexture] = []
        var allocated = plan.bufferBytes

        let canTileRestrict = pipeline.restrictLayerTile.maxTotalThreadsPerThreadgroup >= 256
            && pipeline.restrictLayerTile.threadExecutionWidth >= 16

        for (index, level) in plan.levels.enumerated() {
            let down = try gpu.texturePool.acquire(width: level.width, height: level.height, pixelFormat: .rg32Float)
            let result = try gpu.texturePool.acquire(width: level.width, height: level.height, pixelFormat: .rg32Float)
            keepAlive.append(down)
            keepAlive.append(result)
            allocated += down.texture.allocatedSize + result.texture.allocatedSize

            let isFirst = index == 0
            var rParams = RestrictParams(threshold: isFirst ? threshold : 0,
                                         invScale: isFirst ? 1 / scale : 0,
                                         unitWeights: isFirst ? 1 : 0)
            guard let d = cb.makeComputeCommandEncoder() else { throw GPUError.noEncoder }
            if canTileRestrict && level.factor >= 4 && finest.width >= 256 && finest.height >= 256 {
                d.setComputePipelineState(pipeline.restrictLayerTile)
                d.setTexture(finest, index: 0); d.setTexture(down.texture, index: 1)
                d.setBuffer(level.wxIn ?? placeholders.tables, offset: 0, index: 0)
                d.setBuffer(level.wyIn ?? placeholders.tables, offset: 0, index: 1)
                d.setBytes(&rParams, length: MemoryLayout<RestrictParams>.stride, index: 2)
                d.dispatchThreadgroups(MTLSize(width: (level.width + 3) / 4, height: (level.height + 7) / 8, depth: 1),
                                       threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1))
            } else {
                d.setComputePipelineState(pipeline.restrictLayer)
                d.setTexture(finest, index: 0); d.setTexture(down.texture, index: 1)
                d.setBuffer(level.wxIn ?? placeholders.tables, offset: 0, index: 0)
                d.setBuffer(level.wyIn ?? placeholders.tables, offset: 0, index: 1)
                d.setBytes(&rParams, length: MemoryLayout<RestrictParams>.stride, index: 2)
                d.dispatchPixels(pipeline.restrictLayer, width: level.width, height: level.height)
            }
            d.endEncoding()

            levels.append((result, level.hasScatter))
            finest = down.texture
            guard level.hasScatter else { continue }

            if level.separable {
                let temp = try gpu.texturePool.acquire(width: level.width, height: level.height, pixelFormat: .rgba32Float)
                keepAlive.append(temp)
                allocated += temp.texture.allocatedSize
                let flags: UInt32 = (level.wA != 0 ? 1 : 0) | (level.uniformX ? 2 : 0) | (level.uniformY ? 4 : 0)
                var sp = ScatterParams(radius: Int32(level.radius), wA: level.wA, wB: level.wB, flags: flags)
                guard let sx = cb.makeComputeCommandEncoder() else { throw GPUError.noEncoder }
                sx.setComputePipelineState(pipeline.scatterLayerX)
                sx.setTexture(down.texture, index: 0); sx.setTexture(temp.texture, index: 1)
                sx.setBytes(level.taps1D, length: level.taps1D.count * MemoryLayout<SIMD2<Float>>.stride, index: 0)
                sx.setBytes(&sp, length: MemoryLayout<ScatterParams>.stride, index: 1)
                sx.setBuffer(level.wxOut, offset: 0, index: 2)
                sx.dispatchThreadgroups(MTLSize(width: (level.width + 31) / 32, height: (level.height + 7) / 8, depth: 1),
                                        threadsPerThreadgroup: MTLSize(width: 32, height: 8, depth: 1))
                sx.endEncoding()

                guard let sy = cb.makeComputeCommandEncoder() else { throw GPUError.noEncoder }
                sy.setComputePipelineState(pipeline.scatterLayerY)
                sy.setTexture(temp.texture, index: 0); sy.setTexture(result.texture, index: 1)
                sy.setBytes(level.taps1D, length: level.taps1D.count * MemoryLayout<SIMD2<Float>>.stride, index: 0)
                sy.setBytes(&sp, length: MemoryLayout<ScatterParams>.stride, index: 1)
                sy.setBuffer(level.wyOut, offset: 0, index: 2)
                sy.dispatchThreadgroups(MTLSize(width: (level.width + 7) / 8, height: (level.height + 15) / 16, depth: 1),
                                        threadsPerThreadgroup: MTLSize(width: 8, height: 16, depth: 1))
                sy.endEncoding()
            } else if let taps2D = level.taps2D {
                guard let k = cb.makeComputeCommandEncoder() else { throw GPUError.noEncoder }
                k.setComputePipelineState(pipeline.scatterLayer)
                k.setTexture(down.texture, index: 0); k.setTexture(result.texture, index: 1)
                var r = Int32(level.radius)
                k.setBuffer(taps2D, offset: 0, index: 0); k.setBytes(&r, length: 4, index: 1)
                k.setBuffer(level.wxOut, offset: 0, index: 2); k.setBuffer(level.wyOut, offset: 0, index: 3)
                k.dispatchPixels(pipeline.scatterLayer, width: level.width, height: level.height)
                k.endEncoding()
            }
        }
        for i in levels.indices.dropFirst().reversed() {
            let (out, hasScatter) = levels[i - 1]
            var accumulate: UInt32 = hasScatter ? 1 : 0
            guard let u = cb.makeComputeCommandEncoder() else { throw GPUError.noEncoder }
            u.setComputePipelineState(pipeline.accumulateLayer)
            u.setTexture(levels[i].texture.texture, index: 0); u.setTexture(out.texture, index: 1)
            u.setBytes(&accumulate, length: 4, index: 0)
            u.dispatchPixels(pipeline.accumulateLayer, width: out.width, height: out.height); u.endEncoding()
        }
        final class KeepAlive: @unchecked Sendable {
            let textures: [PooledTexture]
            init(_ textures: [PooledTexture]) { self.textures = textures }
        }
        let retained = KeepAlive(keepAlive)
        cb.addCompletedHandler { _ in withExtendedLifetime(retained) {} }
        return ReturnedExposure(output: levels[0].texture, keepAlive: keepAlive, transport: transport, allocatedBytes: allocated)
    }
}

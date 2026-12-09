import Metal
import Foundation

/// Capture sharpening: one mild unsharp mask on the dye amounts after the Negative LUT and
/// before grain, so grain is never sharpened and the paper's curve shapes the result
/// (docs/M3-auto.md, section 7).
///
/// It takes back some of the softness of the sensor, the demosaic and the lens, which lives at
/// the sensor's pixel scale, so the mask's blur is a fixed size in sensor pixels and follows
/// the render's scale: a decode at a quarter of the sensor's pixels gets a blur a quarter as
/// wide, the same filter at every frequency both renders can show. The blur is Lindeberg's
/// discrete Gaussian, whose variance is exactly sigma squared at any sigma, so a 0.2-pixel blur
/// at the contact sheet's scale is the same filter and not a rounding of it.
///
/// A smaller picture should look as sharp as the full-size develop area-resized to it, and
/// Apple's decoder, asked for a scaled decode in draft mode, returns one softer than that, by
/// about a fixed blur in its own pixels (measured). So a draft decode also gets a second mask
/// fixed in the decode's pixels, which takes that blur out; a decode above draft mode is as sharp
/// as the area-resized develop already, and a full-size decode needs nothing. RAW 9's scaled decodes
/// run without draft mode, as sharp as its develop area-resized, and get no such mask
/// (`AppleRawDecoder.draftMode`).
///
/// The mask works on a luminance of the dye amounts and adds the same detail to all three
/// layers, which is a change in neutral density: edges gain contrast without colour fringes, and
/// the blue layer's noise, the worst of the three, barely enters. A soft threshold leaves detail
/// smaller than the decode's noise mostly alone.
public enum CaptureSharpening {
    /// One unsharp mask: its blur, a Gaussian's sigma in the render's pixels, and the share of
    /// the detail it adds back.
    public struct Mask: Sendable, Equatable {
        public var sigma: Float
        public var amount: Float

        public init(sigma: Float, amount: Float) {
            self.sigma = sigma
            self.amount = amount
        }
    }

    /// The sensor's mask at full size: its sigma in sensor pixels, the blur a Gaussian step fits on
    /// a sharp edge of the full-size decode of the CC0 samples (1.10 to 1.84 px over three frames,
    /// median 1.15) rounded down to a tenth, and a round amount (docs/provenance.md).
    public static let sensor = Mask(sigma: 1.1, amount: 1.0)
    /// The mask for Apple's scaling in draft mode (scales up to a half), in the decode's own
    /// pixels: of the masks that bring a scaled decode's finest detail nearest the develop
    /// area-resized to its size on the CC0 samples, the one with the smallest amount. Above draft
    /// mode a scaled decode needs none (docs/provenance.md; docs/M3-auto.md, section 9).
    public static let draftScaling = Mask(sigma: 0.6, amount: 1.0)
    /// Detail below about this much luminance, in normalized dye amounts, is mostly left alone: the
    /// smallest of 0.002, 0.004, 0.006 and 0.009 at which the sensor's mask raises the L* noise of
    /// flat patches by under 10 percent, without grain, on the CC0 sample simulated at ISO 3200
    /// (8.6 percent, measured; docs/provenance.md).
    public static let threshold: Float = 0.009
    /// The widest kernel the shader takes, in taps either side; `SHARPEN_MAX_RADIUS` in the
    /// Metal source.
    public static let maxRadius = 6
    /// The kernel is cut where less than this much of its weight lies beyond.
    static let tailMass = 1e-3

    /// The two masks for `frame`: the sensor's at the frame's scale against the sensor's pixels,
    /// and the one for Apple's scaling, `nil` for a frame not decoded in draft mode. A frame
    /// resized after its decode, as the contact sheet's can be from the frame view's, carries
    /// the decoder's blur shrunk by the resize, and its mask shrinks with it.
    public static func masks(for frame: LinearFrame) -> (sensor: Mask, scaling: Mask?) {
        masks(for: frame, sensor: sensor, draftScaling: draftScaling)
    }

    /// The same for other constants, which the measurements that choose them sweep.
    static func masks(for frame: LinearFrame, sensor base: Mask, draftScaling draft: Mask) -> (sensor: Mask, scaling: Mask?) {
        let sensor = Mask(sigma: base.sigma * frame.scale, amount: base.amount)
        guard let pins = frame.pins, pins.draftMode, pins.scale < 1, pins.scale > 0 else { return (sensor, nil) }
        return (sensor, Mask(sigma: draft.sigma * min(1, frame.scale / pins.scale), amount: draft.amount))
    }

    /// A mask's blur, normalized, `2r + 1` taps; one tap where the blur is too small to matter.
    public static func kernel(sigma: Float) -> [Float] {
        let t = Double(sigma) * Double(sigma)
        guard t > 1e-4 else { return [1] }
        // T(n; t) = e^-t I_n(t), the modified Bessel function of the first kind.
        var taps: [Double] = []
        var outside = 1.0
        for n in 0...maxRadius {
            let value = exp(-t) * besselI(n, t)
            taps.append(value)
            outside -= n == 0 ? value : 2 * value
            if outside < tailMass { break }
        }
        let side: [Double] = Array(taps.dropFirst().reversed()) + taps
        let total = side.reduce(0, +)
        return side.map { Float($0 / total) }
    }

    /// I_n(t) by its series, the sum over k of (t/2)^(2k+n) / (k! (k+n)!).
    static func besselI(_ n: Int, _ t: Double) -> Double {
        let half = t / 2
        var term = pow(half, Double(n)) / tgamma(Double(n + 1))
        var sum = term
        var k = 0
        while term > 1e-17 * sum, k < 100 {
            k += 1
            term *= half * half / (Double(k) * Double(k + n))
            sum += term
        }
        return sum
    }

    /// The soft threshold: detail well above `threshold` passes whole, detail well below it
    /// goes as its cube, so noise is not raised.
    public static func cored(_ detail: Float, threshold: Float = threshold) -> Float {
        let squared = detail * detail
        return detail * squared / max(squared + threshold * threshold, 1e-20)
    }
}

/// Nonnegative unit-area FIRs for physical Gaussian transfer through 0.8 Nyquist.
enum EmulsionFilter {
    // Minimax half-kernels for sigma = i/32 pixel. For 513 frequencies on [0, 0.8π],
    // minimize max |1 + 2 Σ w_j (cos(jω) − 1) − exp(−σ²ω²/2)| subject to
    // w_j ≥ 0, 2 Σ w_j ≤ 1, j ≤ ceil(4σ). Convex interpolation preserves those bounds.
    private static let subpixel: [SIMD4<Float>] = [
        SIMD4(0, 0, 0, 0),
        SIMD4(0.000762462, 0, 0, 0),
        SIMD4(0.00303819, 0, 0, 0),
        SIMD4(0.006792544, 0, 0, 0),
        SIMD4(0.01196887, 0, 0, 0),
        SIMD4(0.018490082, 0, 0, 0),
        SIMD4(0.026260779, 0, 0, 0),
        SIMD4(0.035169786, 0, 0, 0),
        SIMD4(0.045093131, 0, 0, 0),
        SIMD4(0.055897215, 0, 0, 0),
        SIMD4(0.067442064, 0, 0, 0),
        SIMD4(0.079584601, 0, 0, 0),
        SIMD4(0.09218196, 0, 0, 0),
        SIMD4(0.105094297, 0, 0, 0),
        SIMD4(0.118187461, 0, 0, 0),
        SIMD4(0.131335078, 0, 0, 0),
        SIMD4(0.144419808, 0, 0, 0),
        SIMD4(0.157333479, 0, 0, 0),
        SIMD4(0.169973048, 0, 0, 0),
        SIMD4(0.182224437, 0, 0, 0),
        SIMD4(0.19360882, 0, 0.000947179, 0),
        SIMD4(0.204250366, 0, 0.001899228, 0),
        SIMD4(0.212042733, 0.003293472, 0.001744813, 0),
        SIMD4(0.218617229, 0.00754388, 0.001484251, 0),
        SIMD4(0.224282652, 0.012124731, 0.001291782, 0),
        SIMD4(0.229068632, 0.016979106, 0.001191131, 0),
        SIMD4(0.233016921, 0.022047726, 0.001204705, 0),
        SIMD4(0.236178829, 0.02727049, 0.001353109, 0),
        SIMD4(0.238612897, 0.032588216, 0.0016545, 0),
        SIMD4(0.240382358, 0.037944269, 0.002124072, 0),
        SIMD4(0.241552371, 0.043287852, 0.002771228, 0),
        SIMD4(0.242178869, 0.048579922, 0.003578583, 0.000011436),
        SIMD4(0.242266504, 0.053791446, 0.004548071, 0.000085902),
    ]

    static func taps(sigma: Float) -> [Float] {
        if sigma == 0 { return [1] }
        let s = Double(sigma)
        if s < 1 {
            let position = sigma * 32, lower = Int(position)
            let weights = subpixel[lower] + (position - Float(lower)) * (subpixel[lower + 1] - subpixel[lower])
            let side = (0..<Int(ceil(4 * s))).map { weights[$0] }
            return [1 - 2 * side.reduce(0, +)] + side
        }
        let h = Int(ceil(4 * s))
        let taps = (0...h).map { exp(-0.5 * pow(Double($0) / s, 2)) }
        let mass = 2 * taps.reduce(0, +) - 1
        return taps.map { Float($0 / mass) }
    }

    /// Each ring row contains the complete horizontal convolution. A source row is consumed
    /// before its in-place vertical result can overwrite it, even when the support exceeds 128.
    static func apply(
        _ optics: EmulsionOptics, adjacency: Bool, pitch: Float, to surface: MTLTexture,
        gpu: GPU, into cb: MTLCommandBuffer
    ) throws {
        let t = optics.turbidity, a = optics.adjacency
        let narrow = adjacency ? a.radiusUm * a.narrowRatio : t.sigmaUm
        let wide = adjacency ? a.radiusUm : t.sigmaUm * t.wideRatio
        try apply(
            narrow: narrow, wide: wide, mixture: SIMD4(adjacency ? a.gain : t.wideWeight, adjacency ? 1 : 0),
            pitch: pitch, to: surface, gpu: gpu, into: cb)
    }

    static let maxPixelHalo = 512

    private struct WeightsKey: Hashable {
        let deviceID: UInt64
        let narrowBits: SIMD3<UInt32>
        let wideBits: SIMD3<UInt32>
        let pitchBits: UInt32
    }

    private struct CachedWeights {
        let buffer: MTLBuffer
        let count: Int
        let countSmall: Int
    }

    private final class Cache: @unchecked Sendable {
        let lock = NSLock()
        var weights: [WeightsKey: CachedWeights] = [:]
    }

    private static let cache = Cache()

    private static func cachedWeights(device: MTLDevice, narrow: SIMD3<Float>, wide: SIMD3<Float>, pitch: Float) throws -> CachedWeights {
        let key = WeightsKey(deviceID: device.registryID,
                             narrowBits: SIMD3(narrow.x.bitPattern, narrow.y.bitPattern, narrow.z.bitPattern),
                             wideBits: SIMD3(wide.x.bitPattern, wide.y.bitPattern, wide.z.bitPattern),
                             pitchBits: pitch.bitPattern)
        if let hit = cache.lock.withLock({ cache.weights[key] }) { return hit }
        let narrowChannels = (0..<3).map { taps(sigma: narrow[$0] / pitch) }
        let wideChannels = (0..<3).map { taps(sigma: wide[$0] / pitch) }
        let countSmall = narrowChannels.map(\.count).max()!
        let count = max(countSmall, wideChannels.map(\.count).max()!)
        let channels = narrowChannels + wideChannels
        let packed = (0..<2 * count).map { i -> SIMD4<Float> in
            let band = i / count, k = i % count
            var entry = SIMD4<Float>.zero
            for c in 0..<3 where k < channels[band * 3 + c].count { entry[c] = channels[band * 3 + c][k] }
            return entry
        }
        guard let buffer = device.makeBuffer(bytes: packed, length: packed.count * 16, options: .storageModeShared) else {
            throw GPUError.textureAllocation
        }
        let entry = CachedWeights(buffer: buffer, count: count, countSmall: countSmall)
        cache.lock.withLock {
            if cache.weights.count >= 32 { cache.weights.removeAll() }
            cache.weights[key] = entry
        }
        return entry
    }

    static func apply(
        narrow: SIMD3<Float>, wide: SIMD3<Float>, mixture: SIMD4<Float>, pitch: Float,
        to surface: MTLTexture, gpu: GPU, into cb: MTLCommandBuffer
    ) throws {
        guard pitch.isFinite, pitch > 0 else { throw StockError.badValue("optics pixel pitch must be positive") }
        let maxSigma = max(narrow.max(), wide.max()) / pitch
        guard maxSigma.isFinite, maxSigma >= 0, Int(ceil(4 * Double(maxSigma))) <= maxPixelHalo else {
            throw StockError.badValue("optics kernel exceeds supported pixel radius of \(maxPixelHalo)")
        }
        let wCache = try cachedWeights(device: gpu.device, narrow: narrow, wide: wide, pitch: pitch)
        let weights = wCache.buffer
        let count = wCache.count, countSmall = wCache.countSmall
        let strip = 128, halo = count - 1, span = min(surface.height, strip + 2 * halo)
        // A 16-bit render's dye amounts (`DyeStorage.float32`) are blurred through 32-bit strips by kernels that keep the sums as
        // they are; every other surface through half-float strips, each sum rounded to the nearest half float, as always.
        let floats = surface.pixelFormat == DyeStorage.float32.pixelFormat
        let stripFormat: MTLPixelFormat = floats ? .rgba32Float : .rgba16Float
        let first = try gpu.texturePool.acquire(width: surface.width, height: span, pixelFormat: stripFormat)
        let second = try gpu.texturePool.acquire(width: surface.width, height: span, pixelFormat: stripFormat)
        let kernels = try gpu.filmPipelines()
        let floatKernels = floats ? try gpu.floatDyePipelines() : nil
        let hPipe = floatKernels?.opticalHorizontal ?? kernels.opticalHorizontal
        let vPipe = floatKernels?.opticalVertical ?? kernels.opticalVertical
        let maxTG = gpu.device.maxThreadgroupMemoryLength
        let elemBytes = floats ? 16 : 8
        let hTileCols = halo <= 64 ? (256 - 2 * halo) : 256
        let hTGBytes = ((hTileCols + 2 * halo) * elemBytes + 15) & ~15
        let softCap = min(16384, maxTG)
        var rowsPerTG = 0
        var vTGBytes = 16
        for candidate in [64, 32, 16] {
            let needed = ((candidate + 2 * halo) * 16 * elemBytes + 15) & ~15
            if needed <= softCap {
                rowsPerTG = candidate; vTGBytes = needed; break
            }
        }
        if rowsPerTG == 0 {
            let needed = ((16 + 2 * halo) * 16 * elemBytes + 15) & ~15
            if needed <= maxTG { rowsPerTG = 16; vTGBytes = needed }
        }
        let vPackedW = Int32((rowsPerTG << 16) | countSmall)
        let vDispatchStep = rowsPerTG > 0 ? rowsPerTG : 16
        var mixture = mixture
        var completed = 0
        for y in stride(from: 0, to: surface.height, by: strip) {
            let rows = min(strip, surface.height - y)
            let next = min(surface.height, y + rows + halo)
            let hLen = next - completed
            if hLen > 0 {
                guard let e = cb.makeComputeCommandEncoder() else { throw GPUError.noEncoder }
                var params = SIMD4<Int32>(Int32(completed), Int32(count), Int32(span), Int32(countSmall))
                e.setComputePipelineState(hPipe)
                e.setTexture(surface, index: 0); e.setTexture(first.texture, index: 1); e.setTexture(second.texture, index: 2)
                e.setBuffer(weights, offset: 0, index: 0); e.setBytes(&params, length: 16, index: 1)
                e.setThreadgroupMemoryLength(hTGBytes, index: 0)
                e.dispatchThreadgroups(MTLSize(width: (surface.width + hTileCols - 1) / hTileCols, height: hLen, depth: 1),
                                       threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1))
                e.endEncoding()
            }
            if rows > 0 {
                guard let e = cb.makeComputeCommandEncoder() else { throw GPUError.noEncoder }
                var params = SIMD4<Int32>(Int32(y), Int32(count), Int32(span), vPackedW)
                e.setComputePipelineState(vPipe)
                e.setTexture(surface, index: 0); e.setTexture(first.texture, index: 1); e.setTexture(second.texture, index: 2)
                e.setBuffer(weights, offset: 0, index: 0); e.setBytes(&params, length: 16, index: 1)
                e.setBytes(&mixture, length: 16, index: 2)
                e.setThreadgroupMemoryLength(vTGBytes, index: 0)
                e.dispatchThreadgroups(MTLSize(width: (surface.width + 15) / 16, height: (rows + vDispatchStep - 1) / vDispatchStep, depth: 1),
                                       threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1))
                e.endEncoding()
            }
            completed = next
        }
        final class OpticalKeepAlive: @unchecked Sendable {
            let textures: [PooledTexture]
            init(_ textures: [PooledTexture]) { self.textures = textures }
        }
        let retained = OpticalKeepAlive([first, second])
        cb.addCompletedHandler { _ in withExtendedLifetime(retained) {} }
    }
}

/// The two independently baked optical stages. The exposure LUT outputs filtered log10 paper
/// exposure; the development LUT addresses that physical domain and outputs linear Rec.2020.
public struct SplitOpticalPrint: Sendable {
    public let dyeToLogExposure: LUT3D
    public let logExposureToPrint: LUT3D
    public init(dyeToLogExposure: LUT3D, logExposureToPrint: LUT3D) {
        self.dyeToLogExposure = dyeToLogExposure; self.logExposureToPrint = logExposureToPrint
    }

    public func compensationStops(boxDye: SIMD3<Float>, shiftedDye: SIMD3<Float>) -> SIMD3<Float> {
        (dyeToLogExposure.sample(encoded: shiftedDye) - dyeToLogExposure.sample(encoded: boxDye)) / log10(2)
    }

    struct Prepared {
        let exposure, paper: MTLTexture
        let exposureLUT, paperLUT: LUT3D
        let storageStops, glare: Float

        init(_ split: SplitOpticalPrint, glare: Float, device: MTLDevice) throws {
            exposureLUT = split.dyeToLogExposure; paperLUT = split.logExposureToPrint
            exposure = try exposureLUT.makeTexture(device: device); paper = try paperLUT.makeTexture(device: device)
            let peak = Float(Float16(exposureLUT.values.max() ?? 0))
            storageStops = max(0, ceil(peak / log10(2) - log2(65504)))
            self.glare = glare
        }
        func finish(
            _ target: MTLTexture, pitch: Float, stops: SIMD3<Float>, units: SIMD3<Float>,
            settings: DevelopSettings, tone: [SIMD4<Float>]?, presence: PresencePrintParameters, gpu: GPU,
            into cb: MTLCommandBuffer
        ) throws {
            try EmulsionFilter.apply(
                narrow: .zero, wide: SIMD3(repeating: 250), mixture: SIMD4(glare, glare, glare, 0),
                pitch: pitch, to: target, gpu: gpu, into: cb)
            var p = PrintParams(offset: .zero, lutSize: paperLUT.size)
            p.domainMin = SIMD4(paperLUT.domainMin, 0); p.domainMax = SIMD4(paperLUT.domainMax, 1)
            var gains = SIMD4(stops, storageStops), toneScale = SIMD4(1 / units, tone == nil ? Float(0) : 1)
            var manual = try settings.manual.parameters, presence = presence, info = PrintToneTableInfo()
            var (curves, cp) = try DyeCloudPrint.finishCurves(
                settings.manual.adjustments.curves, gpu: gpu, placeholder: target)
            let table = tone ?? [.zero]
            let pipe = try gpu.filmPipelines().opticalPaper
            guard let e = cb.makeComputeCommandEncoder() else { throw GPUError.noEncoder }
            e.setComputePipelineState(pipe); e.setTexture(target, index: 0); e.setTexture(paper, index: 1);
            e.setTexture(curves, index: 2)
            e.setBytes(&p, length: MemoryLayout<PrintParams>.stride, index: 0); e.setBytes(&gains, length: 16, index: 1)
            e.setBytes(&manual, length: MemoryLayout<ManualCurveParameters>.stride, index: 2)
            e.setBytes(&cp, length: MemoryLayout<ToneCurveParameters>.stride, index: 3)
            e.setBytes(&presence, length: MemoryLayout<PresencePrintParameters>.stride, index: 4)
            e.setBytes(table, length: table.count * 16, index: 5);
            e.setBytes(&info, length: MemoryLayout<PrintToneTableInfo>.stride, index: 6)
            e.setBytes(&toneScale, length: 16, index: 7);
            e.dispatchPixels(pipe, width: target.width, height: target.height); e.endEncoding()
        }
    }
}

import Metal
import Foundation

/// A smaller picture should look as sharp as the full-size develop area-resized to it, and
/// Apple's decoder, asked for a scaled decode in draft mode, returns one softer than that, by
/// about a fixed blur in its own pixels (measured). So a draft decode also gets a second mask
/// fixed in the decode's pixels, which takes that blur out; a decode above draft mode is as sharp
/// as the area-resized develop already, and a full-size decode needs nothing. RAW 9's scaled decodes
/// run without draft mode, as sharp as its develop area-resized, and get no such mask
/// (`AppleRawDecoder.draftMode`).
public enum CaptureSharpening {
    public struct Mask: Sendable, Equatable {
        public var sigma: Float
        public var amount: Float

        public init(sigma: Float, amount: Float) {
            self.sigma = sigma
            self.amount = amount
        }
    }

    public static let sensor = Mask(sigma: 1.1, amount: 1.0)
    public static let draftScaling = Mask(sigma: 0.6, amount: 1.0)
    public static let threshold: Float = 0.009
    public static let maxRadius = 6
    static let tailMass = 1e-3

    public static func masks(for frame: LinearFrame) -> (sensor: Mask, scaling: Mask?) {
        masks(for: frame, sensor: sensor, draftScaling: draftScaling)
    }

    static func masks(for frame: LinearFrame, sensor base: Mask, draftScaling draft: Mask) -> (sensor: Mask, scaling: Mask?) {
        let sensor = Mask(sigma: base.sigma * frame.scale, amount: base.amount)
        guard let pins = frame.pins, pins.draftMode, pins.scale < 1, pins.scale > 0 else { return (sensor, nil) }
        return (sensor, Mask(sigma: draft.sigma * min(1, frame.scale / pins.scale), amount: draft.amount))
    }

    public static func kernel(sigma: Float) -> [Float] {
        let t = Double(sigma) * Double(sigma)
        guard t > 1e-4 else { return [1] }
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

    public static func cored(_ detail: Float, threshold: Float = threshold) -> Float {
        let squared = detail * detail
        return detail * squared / max(squared + threshold * threshold, 1e-20)
    }
}

enum EmulsionFilter {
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

    static func apply(
        narrow: SIMD3<Float>, wide: SIMD3<Float>, mixture: SIMD4<Float>, pitch: Float,
        to surface: MTLTexture, gpu: GPU, into cb: MTLCommandBuffer
    ) throws {
        guard pitch.isFinite, pitch > 0 else { throw StockError.badValue("optics pixel pitch must be positive") }
        let maxSigma = max(narrow.max(), wide.max()) / pitch
        guard maxSigma.isFinite, maxSigma >= 0, Int(ceil(4 * Double(maxSigma))) <= maxPixelHalo else {
            throw StockError.badValue("optics kernel exceeds supported pixel radius of \(maxPixelHalo)")
        }
        let channels = [narrow, wide].flatMap { s in (0..<3).map { taps(sigma: s[$0] / pitch) } }
        let count = channels.map(\.count).max()!
        let packed = (0..<2 * count).map { i -> SIMD4<Float> in
            let band = i / count, k = i % count
            var entry = SIMD4<Float>.zero
            for c in 0..<3 where k < channels[band * 3 + c].count { entry[c] = channels[band * 3 + c][k] }
            return entry
        }
        guard let weights = gpu.device.makeBuffer(bytes: packed, length: packed.count * 16) else {
            throw GPUError.textureAllocation
        }
        let strip = 128, halo = count - 1, span = min(surface.height, strip + 2 * halo)
        let floats = surface.pixelFormat == DyeStorage.float32.pixelFormat
        let first = try GPU.makeTexture(device: gpu.device, width: surface.width, height: span, usage: [.shaderRead, .shaderWrite],
                                        pixelFormat: floats ? .rgba32Float : .rgba16Float)
        let second = try GPU.makeTexture(device: gpu.device, width: surface.width, height: span, usage: [.shaderRead, .shaderWrite],
                                         pixelFormat: floats ? .rgba32Float : .rgba16Float)
        let kernels = try gpu.filmPipelines()
        let floatKernels = floats ? try gpu.floatDyePipelines() : nil
        var mixture = mixture
        var completed = 0
        for y in stride(from: 0, to: surface.height, by: strip) {
            let rows = min(strip, surface.height - y)
            let next = min(surface.height, y + rows + halo)
            func encode(_ pipe: MTLComputePipelineState, start: Int, length: Int) throws {
                guard length > 0 else { return }
                guard let e = cb.makeComputeCommandEncoder() else { throw GPUError.noEncoder }
                var params = SIMD4<Int32>(Int32(start), Int32(count), Int32(span), 0)
                e.setComputePipelineState(pipe)
                e.setTexture(surface, index: 0); e.setTexture(first, index: 1); e.setTexture(second, index: 2)
                e.setBuffer(weights, offset: 0, index: 0); e.setBytes(&params, length: 16, index: 1);
                e.setBytes(&mixture, length: 16, index: 2)
                e.dispatchPixels(pipe, width: surface.width, height: length)
                e.endEncoding()
            }
            let horizontal = floatKernels?.opticalHorizontalTile ?? kernels.opticalHorizontalTile
            let vertical = floatKernels?.opticalVerticalTile ?? kernels.opticalVerticalTile
            if horizontal.maxTotalThreadsPerThreadgroup >= 256, vertical.maxTotalThreadsPerThreadgroup >= 256 {
                func encodeTile(_ pipe: MTLComputePipelineState, start: Int, length: Int, groups: MTLSize, threads: MTLSize,
                                memory: [Int]) throws {
                    guard length > 0 else { return }
                    guard let e = cb.makeComputeCommandEncoder() else { throw GPUError.noEncoder }
                    var params = SIMD4<Int32>(Int32(start), Int32(count), Int32(span), Int32(length))
                    e.setComputePipelineState(pipe)
                    e.setTexture(surface, index: 0); e.setTexture(first, index: 1); e.setTexture(second, index: 2)
                    e.setBuffer(weights, offset: 0, index: 0); e.setBytes(&params, length: 16, index: 1)
                    e.setBytes(&mixture, length: 16, index: 2)
                    for (i, bytes) in memory.enumerated() { e.setThreadgroupMemoryLength(bytes, index: i) }
                    e.dispatchThreadgroups(groups, threadsPerThreadgroup: threads)
                    e.endEncoding()
                }
                let length = next - completed
                try encodeTile(horizontal, start: completed, length: length,
                               groups: MTLSize(width: (surface.width + 255) / 256, height: length, depth: 1),
                               threads: MTLSize(width: 256, height: 1, depth: 1), memory: [(256 + 2 * halo) * 16])
                try encodeTile(vertical, start: y, length: rows,
                               groups: MTLSize(width: (surface.width + 15) / 16, height: (rows + 15) / 16, depth: 1),
                               threads: MTLSize(width: 16, height: 16, depth: 1), memory: [32 * 16 * 16, 32 * 16 * 16])
                completed = next
                continue
            }
            try encode(floatKernels?.opticalHorizontal ?? kernels.opticalHorizontal, start: completed, length: next - completed)
            try encode(floatKernels?.opticalVertical ?? kernels.opticalVertical, start: y, length: rows)
            completed = next
        }
    }
}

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

import Foundation
import Metal

public struct ToneBaseParameters: Sendable, Equatable, Hashable {
    public let radiusFraction: Float
    public let epsilon: Float
    public let fieldLongSide: Int
    public let coefficientRadiusShare: Float

    public init(radiusFraction: Float, epsilon: Float, fieldLongSide: Int, coefficientRadiusShare: Float = 1) {
        precondition(radiusFraction > 0 && epsilon > 0 && fieldLongSide > 0
                     && coefficientRadiusShare > 0 && coefficientRadiusShare <= 1, "invalid tone base parameters")
        self.radiusFraction = radiusFraction
        self.epsilon = epsilon
        self.fieldLongSide = fieldLongSide
        self.coefficientRadiusShare = coefficientRadiusShare
    }

    public static let compiler2026_10_29_1 = ToneBaseParameters(radiusFraction: 0.015, epsilon: 0.7, fieldLongSide: 1024,
                                                                coefficientRadiusShare: 0.5)

    public func fieldSize(width: Int, height: Int) -> (width: Int, height: Int) {
        let longSide = max(width, height)
        let fieldLong = min(fieldLongSide, longSide)
        return (max(1, Int((Float(width) * Float(fieldLong) / Float(longSide)).rounded())),
                max(1, Int((Float(height) * Float(fieldLong) / Float(longSide)).rounded())))
    }

    public func radius(fieldLong: Int) -> Int {
        max(1, Int((radiusFraction * Float(fieldLong)).rounded()))
    }

    public func coefficientRadius(fieldLong: Int) -> Int {
        max(1, Int((Float(radius(fieldLong: fieldLong)) * coefficientRadiusShare).rounded()))
    }
}

public final class ToneBaseField {
    public static let guideEpsilon: Float = 1e-6
    static let minimumSegment = 64

    struct Params {
        var epsilon: Float
        var radius: UInt32
        var coefficientRadius: UInt32
        var segment: UInt32

        init(_ parameters: ToneBaseParameters, fieldLong: Int) {
            let radius = parameters.radius(fieldLong: fieldLong)
            epsilon = parameters.epsilon
            self.radius = UInt32(radius)
            coefficientRadius = UInt32(parameters.coefficientRadius(fieldLong: fieldLong))
            segment = UInt32(max(ToneBaseField.minimumSegment, 2 * radius + 1))
        }
    }

    struct Pass {
        var columns: UInt32
        var stage: UInt32
    }

    struct Kernels {
        let guide: MTLComputePipelineState
        let guideRows: MTLComputePipelineState
        let box: MTLComputePipelineState

        init(library: MTLLibrary, device: MTLDevice) throws {
            func pipeline(_ name: String) throws -> MTLComputePipelineState {
                guard let function = library.makeFunction(name: name) else { throw GPUError.shaderFunctionMissing(name) }
                return try device.makeComputePipelineState(function: function)
            }
            guide = try pipeline("tone_base_guide")
            guideRows = try pipeline("tone_base_guide_rows")
            box = try pipeline("tone_base_box")
        }

        func encodeGuide(_ encoder: MTLComputeCommandEncoder, frame: MTLTexture, into guide: MTLTexture) {
            var maxRows = UInt32((frame.height + guide.height - 1) / guide.height + 1)
            let memory = (32 * Int(maxRows) * 4 + 15) / 16 * 16
            if guideRows.maxTotalThreadsPerThreadgroup >= 256, memory <= 16384 {
                encoder.setComputePipelineState(guideRows)
                encoder.setTexture(frame, index: 0)
                encoder.setTexture(guide, index: 1)
                encoder.setBytes(&maxRows, length: 4, index: 0)
                encoder.setThreadgroupMemoryLength(memory, index: 0)
                encoder.dispatchThreadgroups(MTLSize(width: (guide.width + 7) / 8, height: (guide.height + 3) / 4, depth: 1),
                                             threadsPerThreadgroup: MTLSize(width: 8, height: 4, depth: 8))
                return
            }
            encoder.setComputePipelineState(self.guide)
            encoder.setTexture(frame, index: 0)
            encoder.setTexture(guide, index: 1)
            encoder.dispatchPixels(self.guide, width: guide.width, height: guide.height)
        }

        func encodeBox(_ encoder: MTLComputeCommandEncoder, _ params: Params, _ pass: Pass, input: MTLTexture, output: MTLTexture) {
            var params = params, pass = pass
            let (lines, length) = pass.columns == 0 ? (input.height, input.width) : (input.width, input.height)
            encoder.setComputePipelineState(box)
            encoder.setBytes(&params, length: MemoryLayout<Params>.stride, index: 0)
            encoder.setBytes(&pass, length: MemoryLayout<Pass>.stride, index: 1)
            encoder.setTexture(input, index: 0)
            encoder.setTexture(output, index: 1)
            encoder.dispatchPixels(box, width: lines, height: (length + Int(params.segment) - 1) / Int(params.segment))
        }

        func encodeBoxes(_ encoder: MTLComputeCommandEncoder, parameters: ToneBaseParameters, guide: MTLTexture, scratch: MTLTexture,
                         output: MTLTexture) {
            let params = Params(parameters, fieldLong: max(guide.width, guide.height))
            encodeBox(encoder, params, Pass(columns: 0, stage: 0), input: guide, output: scratch)
            encodeBox(encoder, params, Pass(columns: 1, stage: 0), input: scratch, output: output)
            encodeBox(encoder, params, Pass(columns: 0, stage: 1), input: output, output: scratch)
            encodeBox(encoder, params, Pass(columns: 1, stage: 1), input: scratch, output: output)
        }
    }

    private let gpu: GPU
    let kernels: Kernels
    let map: MTLComputePipelineState
    private let timing = NSLock()
    private var gpuSeconds: Double = 0
    private let cacheLock = NSLock()
    private var cached: (image: PooledTexture, parameters: ToneBaseParameters, field: PooledTexture)?
    private var builds = 0
    private var cacheGeneration: UInt64 = 0
    var buildCount: Int { cacheLock.withLock { builds } }

    var lastGPUSeconds: Double { timing.withLock { gpuSeconds } }

    public init(gpu: GPU) throws {
        let pipelines = try gpu.filmPipelines()
        self.gpu = gpu
        kernels = pipelines.toneBase
        map = pipelines.toneBaseMap
    }

    public func removeAll() {
        cacheLock.withLock {
            cached = nil
            cacheGeneration &+= 1
        }
    }

    public func field(for frame: LinearFrame, parameters: ToneBaseParameters, reuse: Bool = false) throws -> PooledTexture {
        let (hit, generation) = cacheLock.withLock { () -> (PooledTexture?, UInt64) in
            if reuse, let cached, cached.image === frame.image, cached.parameters == parameters {
                return (cached.field, cacheGeneration)
            }
            return (nil, cacheGeneration)
        }
        if let hit { return hit }
        let size = parameters.fieldSize(width: frame.width, height: frame.height)
        func texture() throws -> PooledTexture {
            try gpu.texturePool.acquire(width: size.width, height: size.height, pixelFormat: .rg32Float)
        }
        let first = try texture(), second = try texture(), output = try texture()

        guard let commandBuffer = gpu.queue.makeCommandBuffer() else { throw GPUError.noCommandQueue }
        guard let encoder = commandBuffer.makeComputeCommandEncoder() else { throw GPUError.noEncoder }
        kernels.encodeGuide(encoder, frame: frame.texture, into: first.texture)
        kernels.encodeBoxes(encoder, parameters: parameters, guide: first.texture, scratch: second.texture, output: output.texture)
        encoder.endEncoding()
        commandBuffer.commit()
        withExtendedLifetime((frame, first, second)) { commandBuffer.waitUntilCompleted() }
        if let error = commandBuffer.error { throw error }
        timing.withLock { gpuSeconds = commandBuffer.gpuEndTime - commandBuffer.gpuStartTime }
        cacheLock.withLock {
            builds += 1
            if reuse, generation == cacheGeneration { cached = (frame.image, parameters, output) }
        }
        return output
    }

    func encodeOrReuse(for frame: LinearFrame, parameters: ToneBaseParameters, reuse: Bool,
                       into commandBuffer: MTLCommandBuffer) throws -> (field: PooledTexture, keepAlive: [PooledTexture], commitCache: () -> Void) {
        let (hit, generation) = cacheLock.withLock { () -> (PooledTexture?, UInt64) in
            if reuse, let cached, cached.image === frame.image, cached.parameters == parameters {
                return (cached.field, cacheGeneration)
            }
            return (nil, cacheGeneration)
        }
        if let hit { return (hit, [], {}) }
        let size = parameters.fieldSize(width: frame.width, height: frame.height)
        func texture() throws -> PooledTexture {
            try gpu.texturePool.acquire(width: size.width, height: size.height, pixelFormat: .rg32Float)
        }
        let first = try texture(), second = try texture(), output = try texture()
        guard let encoder = commandBuffer.makeComputeCommandEncoder() else { throw GPUError.noEncoder }
        kernels.encodeGuide(encoder, frame: frame.texture, into: first.texture)
        kernels.encodeBoxes(encoder, parameters: parameters, guide: first.texture, scratch: second.texture, output: output.texture)
        encoder.endEncoding()
        let commit: () -> Void = { [weak self] in
            guard let self else { return }
            self.cacheLock.withLock {
                self.builds += 1
                if reuse, generation == self.cacheGeneration { self.cached = (frame.image, parameters, output) }
            }
        }
        return (output, [first, second], commit)
    }

    func baseMap(for frame: LinearFrame, field: PooledTexture) throws -> [Float] {
        let width = frame.width, height = frame.height
        let out = try gpu.texturePool.acquire(width: width, height: height, pixelFormat: .rg32Float)
        guard let commandBuffer = gpu.queue.makeCommandBuffer() else { throw GPUError.noCommandQueue }
        guard let encoder = commandBuffer.makeComputeCommandEncoder() else { throw GPUError.noEncoder }
        encoder.setComputePipelineState(map)
        encoder.setTexture(frame.texture, index: 0)
        encoder.setTexture(field.texture, index: 1)
        encoder.setTexture(out.texture, index: 2)
        encoder.dispatchPixels(map, width: width, height: height)
        encoder.endEncoding()
        commandBuffer.commit()
        withExtendedLifetime((frame, field)) { commandBuffer.waitUntilCompleted() }
        if let error = commandBuffer.error { throw error }
        return Self.coefficients(of: out).map(\.x)
    }

    static func coefficients(of field: PooledTexture) -> [SIMD2<Float>] {
        let width = field.width, height = field.height
        var values = [SIMD2<Float>](repeating: .zero, count: width * height)
        values.withUnsafeMutableBytes { buffer in
            field.texture.getBytes(buffer.baseAddress!, bytesPerRow: width * 8,
                                   from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
        }
        return values
    }

    static func luminance(_ rgb: SIMD3<Float>) -> Float { (rgb * Rec2020.luma).sum() }

    static func guide(_ rgb: SIMD3<Float>) -> Float {
        let y = luminance(rgb)
        return limited(log2(sqrt(y * y + guideEpsilon * guideEpsilon)))
    }

    /// No finite light comes near it; it keeps a non-finite pixel from spreading through the
    /// filters' running sums (IEEE minimum and maximum take the number over a NaN).
    static let guideLimit: Float = 40
    static func limited(_ g: Float) -> Float { .maximum(.minimum(g, guideLimit), -guideLimit) }

    public static func reference(pixels: [SIMD3<Float>], width: Int, height: Int,
                                 parameters: ToneBaseParameters) -> [Float] {
        precondition(pixels.count == width * height, "pixels must be width by height")
        let (fieldWidth, fieldHeight, coefficients) = referenceField(luminance: pixels.map(luminance), width: width,
                                                                     height: height, parameters: parameters)
        var base = [Float](repeating: 0, count: width * height)
        for y in 0..<height {
            for x in 0..<width {
                let uv = SIMD2<Float>((Float(x) + 0.5) / Float(width), (Float(y) + 0.5) / Float(height))
                let ab = interpolated(coefficients, width: fieldWidth, height: fieldHeight, uv: uv)
                base[y * width + x] = ab.x * guide(pixels[y * width + x]) + ab.y
            }
        }
        return base
    }

    static func referenceField(luminance: [Float], width: Int, height: Int,
                               parameters: ToneBaseParameters) -> (width: Int, height: Int, coefficients: [SIMD2<Float>]) {
        let (fw, fh) = parameters.fieldSize(width: width, height: height)
        let radius = parameters.radius(fieldLong: max(fw, fh))
        let coefficientRadius = parameters.coefficientRadius(fieldLong: max(fw, fh))
        let floor = Double(guideEpsilon) * Double(guideEpsilon)
        var g = [Double](repeating: 0, count: fw * fh)
        for oy in 0..<fh {
            let y0 = oy * height, y1 = y0 + height
            for ox in 0..<fw {
                let x0 = ox * width, x1 = x0 + width
                var sum = 0.0
                for y in (y0 / fh)..<min((y1 + fh - 1) / fh, height) {
                    let wy = Double(min((y + 1) * fh, y1) - max(y * fh, y0))
                    var row = 0.0
                    for x in (x0 / fw)..<min((x1 + fw - 1) / fw, width) {
                        row += Double(min((x + 1) * fw, x1) - max(x * fw, x0)) * Double(luminance[y * width + x])
                    }
                    sum += wy * row
                }
                let mean = sum / (Double(width) * Double(height))
                let limit = Double(guideLimit)
                g[oy * fw + ox] = .maximum(.minimum(log2((mean * mean + floor).squareRoot()), limit), -limit)
            }
        }
        let mu = box(g, width: fw, height: fh, radius: radius)
        let square = box(g.map { $0 * $0 }, width: fw, height: fh, radius: radius)
        let epsilon = Double(parameters.epsilon)
        var a = [Double](repeating: 0, count: fw * fh), b = a
        for i in 0..<(fw * fh) {
            let variance = max(square[i] - mu[i] * mu[i], 0)
            a[i] = variance / (variance + epsilon)
            b[i] = mu[i] - a[i] * mu[i]
        }
        let meanA = box(a, width: fw, height: fh, radius: coefficientRadius)
        let meanB = box(b, width: fw, height: fh, radius: coefficientRadius)
        return (fw, fh, (0..<(fw * fh)).map { SIMD2(Float(meanA[$0]), Float(meanB[$0])) })
    }

    static func box(_ values: [Double], width: Int, height: Int, radius: Int) -> [Double] {
        func line(_ v: [Double]) -> [Double] {
            let n = v.count
            var prefix = [Double](repeating: 0, count: n + 1)
            for i in 0..<n { prefix[i + 1] = prefix[i] + v[i] }
            return (0..<n).map { i in
                let lo = i - radius, hi = i + radius
                let inside = prefix[min(hi, n - 1) + 1] - prefix[max(lo, 0)]
                let edges = Double(max(0, -lo)) * v[0] + Double(max(0, hi - (n - 1))) * v[n - 1]
                return (inside + edges) / Double(2 * radius + 1)
            }
        }
        var across = [Double](repeating: 0, count: width * height)
        for y in 0..<height {
            let row = line(Array(values[(y * width)..<((y + 1) * width)]))
            for x in 0..<width { across[y * width + x] = row[x] }
        }
        var out = across
        for x in 0..<width {
            let column = line((0..<height).map { across[$0 * width + x] })
            for y in 0..<height { out[y * width + x] = column[y] }
        }
        return out
    }

    static func interpolated(_ coefficients: [SIMD2<Float>], width: Int, height: Int, uv: SIMD2<Float>) -> SIMD2<Float> {
        let s = uv * SIMD2(Float(width), Float(height)) - 0.5
        let cell = s.rounded(.down)
        let t = s - cell
        let x0 = min(max(Int(cell.x), 0), width - 1), x1 = min(max(Int(cell.x) + 1, 0), width - 1)
        let y0 = min(max(Int(cell.y), 0), height - 1), y1 = min(max(Int(cell.y) + 1, 0), height - 1)
        func at(_ x: Int, _ y: Int) -> SIMD2<Float> { coefficients[y * width + x] }
        let top = at(x0, y0) + (at(x1, y0) - at(x0, y0)) * t.x
        let bottom = at(x0, y1) + (at(x1, y1) - at(x0, y1)) * t.x
        return top + (bottom - top) * t.y
    }
}

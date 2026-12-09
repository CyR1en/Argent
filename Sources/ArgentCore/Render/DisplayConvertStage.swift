import CoreGraphics
import CoreImage
import CoreVideo
import Foundation
import Metal
import simd

/// Bounded pool of shared `MTLBuffer`s backing zero-copy `CGDataProvider` images (`rgba8` previews and `rgba16` TIFFs).
/// Respects `TexturePool.maxIdleBytes`: when idle bytes are 0 (memory-gate tests), returned buffers are released immediately.
final class SharedDisplayBufferPool: @unchecked Sendable {
    private final class ReleaseBox {
        let buffer: MTLBuffer
        weak var pool: SharedDisplayBufferPool?
        init(buffer: MTLBuffer, pool: SharedDisplayBufferPool) {
            self.buffer = buffer
            self.pool = pool
        }
    }

    private let device: MTLDevice
    private let maxIdleBytes: () -> Int
    private let lock = NSLock()
    private var idle: [MTLBuffer] = []
    private var idleBytes = 0

    init(device: MTLDevice, maxIdleBytes: @escaping () -> Int) {
        self.device = device
        self.maxIdleBytes = maxIdleBytes
    }

    func acquire(length: Int) throws -> MTLBuffer {
        if let reused = lock.withLock({ () -> MTLBuffer? in
            if let idx = idle.lastIndex(where: { $0.length == length }) {
                let buf = idle.remove(at: idx)
                idleBytes -= buf.length
                return buf
            }
            return nil
        }) {
            return reused
        }
        guard let buffer = device.makeBuffer(length: length, options: .storageModeShared) else {
            throw GPUError.textureAllocation
        }
        return buffer
    }

    func recycle(_ buffer: MTLBuffer) {
        let limit = min(maxIdleBytes(), 320 << 20)
        guard limit > 0, buffer.length <= limit else { return }
        lock.withLock {
            while idleBytes + buffer.length > limit, !idle.isEmpty {
                let evicted = idle.removeFirst()
                idleBytes -= evicted.length
            }
            if idleBytes + buffer.length <= limit {
                idle.append(buffer)
                idleBytes += buffer.length
            }
        }
    }

    func removeAll() {
        lock.withLock {
            idle.removeAll()
            idleBytes = 0
        }
    }

    /// Wraps `buffer` in a zero-copy `CGDataProvider` that recycles `buffer` back into this pool when the `CGImage` drops.
    func makeDataProvider(for buffer: MTLBuffer, size: Int) -> CGDataProvider? {
        let box = ReleaseBox(buffer: buffer, pool: self)
        let info = Unmanaged.passRetained(box).toOpaque()
        return CGDataProvider(dataInfo: info, data: buffer.contents(), size: size) { info, _, _ in
            guard let info else { return }
            let box = Unmanaged<ReleaseBox>.fromOpaque(info).takeRetainedValue()
            box.pool?.recycle(box.buffer)
        }
    }
}

/// A BGRA8 IOSurface picture's pixel buffer and the texture the GPU writes it through. `mapping` keeps the texture cache's entry
/// alive until the GPU is done with it.
struct DisplaySurface {
    let pixelBuffer: CVPixelBuffer
    let texture: MTLTexture
    let mapping: CVMetalTexture?
}

/// Bounded cache of `CVPixelBufferPool`s for BGRA8 IOSurface outputs (JPEG, HEIC), and a Metal texture cache over their buffers:
/// a texture made afresh over an IOSurface of a full frame costs its first command buffer 1.4 to 4 ms of mapping (measured on an
/// M5 Pro at 7008 by 4672), which the cache's texture for a pooled buffer it has seen does not.
final class DisplaySurfacePool: @unchecked Sendable {
    private struct Key: Hashable {
        let width: Int
        let height: Int
    }

    private let device: MTLDevice
    private let maxIdleBytes: () -> Int
    private let lock = NSLock()
    private var pools: [Key: CVPixelBufferPool] = [:]
    private var order: [Key] = []
    private var textureCache: CVMetalTextureCache?

    init(device: MTLDevice, maxIdleBytes: @escaping () -> Int) {
        self.device = device
        self.maxIdleBytes = maxIdleBytes
    }

    func acquire(width: Int, height: Int) throws -> DisplaySurface {
        guard maxIdleBytes() > 0 else {
            var buffer: CVPixelBuffer?
            let attributes: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary]
            guard CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA,
                                      attributes as CFDictionary, &buffer) == kCVReturnSuccess, let buffer,
                  let surface = CVPixelBufferGetIOSurface(buffer)?.takeUnretainedValue()
            else { throw EncodeError.imageCreation }
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: width, height: height,
                                                                      mipmapped: false)
            descriptor.usage = [.shaderWrite]
            guard let texture = device.makeTexture(descriptor: descriptor, iosurface: surface, plane: 0) else {
                throw EncodeError.imageCreation
            }
            return DisplaySurface(pixelBuffer: buffer, texture: texture, mapping: nil)
        }
        let key = Key(width: width, height: height)
        let (pool, cache): (CVPixelBufferPool, CVMetalTextureCache) = try lock.withLock {
            if textureCache == nil {
                var made: CVMetalTextureCache?
                guard CVMetalTextureCacheCreate(nil, nil, device, nil, &made) == kCVReturnSuccess, let made else {
                    throw EncodeError.imageCreation
                }
                textureCache = made
            }
            let cache = textureCache!
            // Lets go of the mappings of buffers no longer handed out.
            CVMetalTextureCacheFlush(cache, 0)
            if let existing = pools[key] {
                if let idx = order.firstIndex(of: key) { order.remove(at: idx) }
                order.append(key)
                return (existing, cache)
            }
            var created: CVPixelBufferPool?
            let poolAttrs: [CFString: Any] = [
                kCVPixelBufferPoolMinimumBufferCountKey: 0,
                kCVPixelBufferPoolMaximumBufferAgeKey: 10.0,
            ]
            let pixelAttrs: [CFString: Any] = [
                kCVPixelBufferWidthKey: width,
                kCVPixelBufferHeightKey: height,
                kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
                kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
            ]
            guard CVPixelBufferPoolCreate(nil, poolAttrs as CFDictionary, pixelAttrs as CFDictionary, &created) == kCVReturnSuccess,
                  let created
            else { throw EncodeError.imageCreation }
            while order.count >= 3 {
                let oldest = order.removeFirst()
                if let removed = pools.removeValue(forKey: oldest) {
                    CVPixelBufferPoolFlush(removed, .excessBuffers)
                }
            }
            pools[key] = created
            order.append(key)
            return (created, cache)
        }
        var buffer: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer) == kCVReturnSuccess, let buffer else {
            throw EncodeError.imageCreation
        }
        var mapping: CVMetalTexture?
        guard CVMetalTextureCacheCreateTextureFromImage(nil, cache, buffer, nil, .bgra8Unorm, width, height, 0, &mapping) == kCVReturnSuccess,
              let mapping, let texture = CVMetalTextureGetTexture(mapping)
        else { throw EncodeError.imageCreation }
        return DisplaySurface(pixelBuffer: buffer, texture: texture, mapping: mapping)
    }

    func removeAll() {
        lock.withLock {
            for pool in pools.values { CVPixelBufferPoolFlush(pool, .excessBuffers) }
            pools.removeAll()
            order.removeAll()
            if let textureCache { CVMetalTextureCacheFlush(textureCache, 0) }
            textureCache = nil
        }
    }
}

extension ShaderSource {
    /// Fused display conversion kernels: optional inline Oklab gamut mapping (`outputGamutCore`, as `OutputGamutStage` maps), then
    /// Core Image's own conversion of display-linear working light into the output space (its matrix, probed, and the space's
    /// transfer curve), written top-down into an 8-bit unorm texture: an IOSurface's `bgra8Unorm` (JPEG, HEIC) or a shared buffer's
    /// `rgba8Unorm` (previews). The texture write converts to 8 bits as Core Image's render does.
    static let displayConvert = """
    #include <metal_stdlib>
    using namespace metal;

    \(outputGamutCore)

    struct DisplayConvertParams {
        float3x3 spaceFromWorking;
        uint isAdobe;
        uint roundMappedHalf;
    };

    // Core Image's transfer curves, computed as precisely as its render computes them.
    static inline float3 display_encode(float3 x, uint isAdobe) {
        if (isAdobe != 0u) {
            // Core Image's curve for Adobe RGB (1998): a power of 2.2, not the profile's 563 / 256 (measured against its renders).
            return clamp(precise::pow(max(x, 0.0f), float3(1.0f / 2.2f)), 0.0f, 1.0f);
        }
        float3 lo = 12.92f * x;
        float3 hi = 1.055f * precise::pow(max(x, 0.0031308f), float3(1.0f / 2.4f)) - 0.055f;
        return clamp(select(hi, lo, x <= 0.0031308f), 0.0f, 1.0f);
    }

    // The same curves to well within a code, at a quarter of the cost.
    static inline float3 display_encode_fast(float3 x, uint isAdobe) {
        if (isAdobe != 0u) {
            return clamp(fast::pow(max(x, 0.0f), float3(1.0f / 2.2f)), 0.0f, 1.0f);
        }
        float3 lo = 12.92f * x;
        float3 hi = 1.055f * fast::pow(max(x, 0.0031308f), float3(1.0f / 2.4f)) - 0.055f;
        return clamp(select(hi, lo, x <= 0.0031308f), 0.0f, 1.0f);
    }

    // The 8-bit code the precise curve and the texture write's conversion give `x`, as a value the write converts back to it: the
    // fast curve's code, moved to the neighbour whose interval holds `x`. `codeStarts[k]` is the least value the precise curve gives
    // code `k` (`DisplayConvertStage.codeStarts`), -inf and +inf around them.
    static inline float3 display_quantize(float3 x, uint isAdobe, device const float* codeStarts) {
        device const float* starts = codeStarts + (isAdobe != 0u ? 257u : 0u);
        int3 k = clamp(int3(rint(display_encode_fast(x, isAdobe) * 255.0f)), 0, 255);
        float3 lower = float3(starts[k.x], starts[k.y], starts[k.z]);
        float3 upper = float3(starts[k.x + 1], starts[k.y + 1], starts[k.z + 1]);
        k += select(int3(0), int3(1), x >= upper) - select(int3(0), int3(1), x < lower);
        return float3(clamp(k, 0, 255)) * (1.0f / 255.0f);
    }

    // The mapped light as the gamut stage leaves it in a texture of the source's format: a half texture's write rounds toward zero.
    static inline float3 display_mapped(float3 mapped, constant DisplayConvertParams& dc) {
        if (dc.roundMappedHalf == 0u) { return mapped; }
        return float3(output_gamut_rtz_half(mapped.x), output_gamut_rtz_half(mapped.y), output_gamut_rtz_half(mapped.z));
    }

    // Each row's candidates through the precise curve and an 8-bit write, for `codeStarts`: rows 0 to 254 the sRGB curve's codes 1
    // to 255, rows 255 to 509 Adobe RGB's.
    kernel void display_convert_probe(texture2d<float, access::write> dst [[texture(0)]],
                                      device const float* candidates [[buffer(0)]],
                                      uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= dst.get_width() || gid.y >= dst.get_height()) { return; }
        float x = candidates[gid.y * dst.get_width() + gid.x];
        dst.write(float4(display_encode(float3(x), gid.y >= 255u ? 1u : 0u), 1.0f), gid);
    }

    kernel void display_convert_clip(texture2d<float, access::read> src [[texture(0)]],
                                     texture2d<float, access::write> dst [[texture(1)]],
                                     constant DisplayConvertParams& dc [[buffer(0)]],
                                     device const float* codeStarts [[buffer(1)]],
                                     uint2 gid [[thread_position_in_grid]]) {
        uint w = src.get_width(), h = src.get_height();
        if (gid.x >= w || gid.y >= h) { return; }
        float3 rgb = src.read(uint2(gid.x, h - 1u - gid.y)).rgb;
        dst.write(float4(display_quantize(dc.spaceFromWorking * rgb, dc.isAdobe, codeStarts), 1.0f), gid);
    }

    kernel void display_convert_gamut(texture2d<float, access::read> src [[texture(0)]],
                                      texture2d<float, access::write> dst [[texture(1)]],
                                      constant DisplayConvertParams& dc [[buffer(0)]],
                                      device const float* codeStarts [[buffer(1)]],
                                      constant OutputGamutParameters& p [[buffer(2)]],
                                      constant OutputGamutExtra& ex [[buffer(3)]],
                                      constant float2* cuspTable [[buffer(4)]],
                                      uint2 gid [[thread_position_in_grid]]) {
        uint w = src.get_width(), h = src.get_height();
        if (gid.x >= w || gid.y >= h) { return; }
        float3 rgb = src.read(uint2(gid.x, h - 1u - gid.y)).rgb;
        bool changed;
        float3 mapped = output_gamut_map(rgb, p, ex, cuspTable, changed);
        if (changed) { rgb = display_mapped(mapped, dc); }
        dst.write(float4(display_quantize(dc.spaceFromWorking * rgb, dc.isAdobe, codeStarts), 1.0f), gid);
    }

    // As display_convert_gamut, and the mapped light written back into a source the caller has given up, as a consumed develop's is.
    kernel void display_convert_gamut_in_place(texture2d<float, access::read_write> src [[texture(0)]],
                                               texture2d<float, access::write> dst [[texture(1)]],
                                               constant DisplayConvertParams& dc [[buffer(0)]],
                                               device const float* codeStarts [[buffer(1)]],
                                               constant OutputGamutParameters& p [[buffer(2)]],
                                               constant OutputGamutExtra& ex [[buffer(3)]],
                                               constant float2* cuspTable [[buffer(4)]],
                                               uint2 gid [[thread_position_in_grid]]) {
        uint w = src.get_width(), h = src.get_height();
        if (gid.x >= w || gid.y >= h) { return; }
        uint2 at = uint2(gid.x, h - 1u - gid.y);
        float4 pixel = src.read(at);
        float3 rgb = pixel.rgb;
        bool changed;
        float3 mapped = output_gamut_map(rgb, p, ex, cuspTable, changed);
        if (changed) {
            src.write(float4(mapped, pixel.a), at);
            rgb = display_mapped(mapped, dc);
        }
        dst.write(float4(display_quantize(dc.spaceFromWorking * rgb, dc.isAdobe, codeStarts), 1.0f), gid);
    }
    """
}

/// The fused 8-bit output conversion shared by `ImageEncoder.picture` (JPEG, HEIC) and `GPU.displayImage` (previews), and the 16-bit
/// TIFF render beside it: an optional area resize, the output gamut mapping and the conversion into the output space, in one command
/// buffer, into memory a `CGImage` reads where it lies. The 8-bit conversion is Core Image's: its matrix from linear Rec. 2020 to each
/// space, probed from Core Image itself, and the space's transfer curve, so a picture's bytes are those Core Image's conversion of the
/// same mapped light makes (`OutputStagesParityTests`).
final class DisplayConvertStage: @unchecked Sendable {
    /// Mirrors `DisplayConvertParams` in `ShaderSource.displayConvert`.
    private struct ConvertParams {
        var spaceFromWorking: simd_float3x3
        var isAdobe: UInt32
        var roundMappedHalf: UInt32
    }

    private struct Pipelines {
        let clip: MTLComputePipelineState
        let gamut: MTLComputePipelineState
        let gamutInPlace: MTLComputePipelineState
        let probe: MTLComputePipelineState
    }

    private static let cacheLock = NSLock()
    nonisolated(unsafe) private static var cachedPipelines: [ObjectIdentifier: (Pipelines, MTLBuffer)] = [:]

    private let device: MTLDevice
    private let queue: MTLCommandQueue
    private let pipelines: Pipelines
    /// `codeStarts(device:queue:probe:)`, read by every conversion.
    let codeStarts: MTLBuffer
    private let matrices: [OutputSpace: simd_float3x3]
    let bufferPool: SharedDisplayBufferPool
    let surfacePool: DisplaySurfacePool

    init(gpu: GPU) throws {
        let device = gpu.device
        self.device = device
        self.queue = gpu.queue
        let key = ObjectIdentifier(device)
        (pipelines, codeStarts) = try Self.cacheLock.withLock {
            if let cached = Self.cachedPipelines[key] { return cached }
            let library = try device.makeLibrary(source: ShaderSource.displayConvert, options: nil)
            func pipeline(_ name: String) throws -> MTLComputePipelineState {
                guard let function = library.makeFunction(name: name) else { throw GPUError.shaderFunctionMissing(name) }
                return try device.makeComputePipelineState(function: function)
            }
            let made = Pipelines(clip: try pipeline("display_convert_clip"), gamut: try pipeline("display_convert_gamut"),
                                 gamutInPlace: try pipeline("display_convert_gamut_in_place"),
                                 probe: try pipeline("display_convert_probe"))
            let starts = try Self.codeStarts(device: device, queue: gpu.queue, probe: made.probe)
            Self.cachedPipelines[key] = (made, starts)
            return (made, starts)
        }
        matrices = try Self.probeMatrices(gpu: gpu)
        let pool = gpu.texturePool, maxIdle = gpu.maxIdlePoolBytes
        // Kept between uses only as the texture pool keeps its own, so a develop's or a memory gate's policy holds for these too.
        let idleLimit = { pool.keepsIdleTextures ? maxIdle : 0 }
        bufferPool = SharedDisplayBufferPool(device: device, maxIdleBytes: idleLimit)
        surfacePool = DisplaySurfacePool(device: device, maxIdleBytes: idleLimit)
    }

    /// The least linear value each 8-bit code starts at under each curve, through the precise curve and this GPU's own conversion
    /// of a write into an 8-bit texture: 257 floats a curve, sRGB's (Display P3's too) then Adobe RGB's, each -inf, codes 1 to 255's
    /// starts, +inf. Searched over the bit patterns of the floats in [0, 1], which order as their values, 256 candidates a code a
    /// pass (four passes), so a conversion can take the fast curve's code and move it to the neighbour whose interval holds the
    /// value: the precise curve's code at a quarter of its cost (3.2 ms against 0.8 for a 7008 by 4672 frame), for every float in
    /// [0, 1] but four, single floats where the precise curve's code dips back by one, one under sRGB's curve and three under
    /// Adobe RGB's (each float checked on an M5 Pro).
    private static func codeStarts(device: MTLDevice, queue: MTLCommandQueue, probe: MTLComputePipelineState) throws -> MTLBuffer {
        let rows = 510, columns = 256
        // Per row (code), a pattern whose code is below the row's and one whose code is the row's or above.
        var lower = [UInt32](repeating: 0, count: rows), upper = [UInt32](repeating: 0x3F80_0000, count: rows)
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: columns, height: rows, mipmapped: false)
        descriptor.usage = [.shaderWrite]
        descriptor.storageMode = .shared
        guard let candidates = device.makeBuffer(length: rows * columns * 4, options: .storageModeShared),
              let codes = device.makeTexture(descriptor: descriptor)
        else { throw GPUError.textureAllocation }
        let patterns = candidates.contents().bindMemory(to: UInt32.self, capacity: rows * columns)
        var read = [UInt8](repeating: 0, count: rows * columns * 4)
        while zip(lower, upper).contains(where: { $1 - $0 > 1 }) {
            for row in 0..<rows {
                let low = lower[row], span = upper[row] - lower[row]
                for column in 0..<columns {
                    // Spread evenly between the two, or every pattern between them and then the upper one.
                    let step = Int(span) - 1 <= columns ? min(UInt32(column + 1), span)
                        : UInt32(UInt64(span) * UInt64(column + 1) / UInt64(columns + 1))
                    patterns[row * columns + column] = low + step
                }
            }
            guard let commandBuffer = queue.makeCommandBuffer(), let encoder = commandBuffer.makeComputeCommandEncoder() else {
                throw GPUError.noCommandQueue
            }
            encoder.setComputePipelineState(probe)
            encoder.setTexture(codes, index: 0)
            encoder.setBuffer(candidates, offset: 0, index: 0)
            encoder.dispatchThreads(MTLSize(width: columns, height: rows, depth: 1),
                                    threadsPerThreadgroup: MTLSize(width: 32, height: 8, depth: 1))
            encoder.endEncoding()
            commandBuffer.commit()
            commandBuffer.waitUntilCompleted()
            if let error = commandBuffer.error { throw error }
            codes.getBytes(&read, bytesPerRow: columns * 4, from: MTLRegionMake2D(0, 0, columns, rows), mipmapLevel: 0)
            for row in 0..<rows {
                let code = UInt8(row % 255 + 1)
                for column in 0..<columns {
                    let pattern = patterns[row * columns + column]
                    if read[(row * columns + column) * 4] >= code {
                        upper[row] = min(upper[row], pattern)
                        break
                    }
                    lower[row] = max(lower[row], pattern)
                }
            }
        }
        var starts: [Float] = []
        for curve in 0..<2 {
            starts.append(-.infinity)
            starts += upper[(curve * 255)..<(curve * 255 + 255)].map { Float(bitPattern: $0) }
            starts.append(.infinity)
        }
        guard let buffer = device.makeBuffer(bytes: starts, length: starts.count * 4, options: .storageModeShared) else {
            throw GPUError.textureAllocation
        }
        return buffer
    }

    /// Core Image's matrix from linear light in the working space to each space's linear light: the basis rendered into the space's
    /// extended linear form, once, so the fused conversion multiplies by the numbers Core Image does on this system.
    private static func probeMatrices(gpu: GPU) throws -> [OutputSpace: simd_float3x3] {
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba32Float, width: 3, height: 1, mipmapped: false)
        desc.usage = [.shaderRead]
        desc.storageMode = .shared
        guard let basis = gpu.device.makeTexture(descriptor: desc),
              let image = CIImage(mtlTexture: basis, options: [.colorSpace: gpu.workingColorSpace])
        else { throw GPUError.textureAllocation }
        let unit: [SIMD4<Float>] = [SIMD4(1, 0, 0, 1), SIMD4(0, 1, 0, 1), SIMD4(0, 0, 1, 1)]
        unit.withUnsafeBytes {
            basis.replace(region: MTLRegionMake2D(0, 0, 3, 1), mipmapLevel: 0, withBytes: $0.baseAddress!, bytesPerRow: 48)
        }
        var result: [OutputSpace: simd_float3x3] = [:]
        for space in OutputSpace.allCases {
            guard let linear = CGColorSpaceCreateExtendedLinearized(space.colorSpace) else { throw EncodeError.imageCreation }
            var out = [Float](repeating: 0, count: 12)
            gpu.ciContext.render(image, toBitmap: &out, rowBytes: 48, bounds: image.extent, format: .RGBAf, colorSpace: linear)
            result[space] = simd_float3x3(SIMD3(out[0], out[1], out[2]), SIMD3(out[4], out[5], out[6]), SIMD3(out[8], out[9], out[10]))
        }
        return result
    }

    /// Encodes `source`'s conversion into `destination` (an 8-bit unorm texture of its size, written top-down), mapped by `gamut`
    /// first; with `writeBack` the mapped light also goes back into `source`.
    private func encodeConversion(_ source: MTLTexture, into destination: MTLTexture, space: OutputSpace, gamut: OutputGamut,
                                          writeBack: Bool, gpu: GPU, commandBuffer: MTLCommandBuffer) throws {
        guard let matrix = matrices[space] else { throw EncodeError.imageCreation }
        var dc = ConvertParams(spaceFromWorking: matrix, isAdobe: space == .adobeRGB ? 1 : 0,
                               roundMappedHalf: source.pixelFormat == .rgba16Float ? 1 : 0)
        var prepared: OutputGamutStage.Prepared?
        if gamut != .clip {
            guard let made = try gpu.outputGamutStage().prepared(for: space, gamut: gamut) else { throw EncodeError.imageCreation }
            prepared = made
        }
        guard let encoder = commandBuffer.makeComputeCommandEncoder() else { throw GPUError.noEncoder }
        let inPlace = writeBack && source.usage.contains(.shaderWrite) && source.usage.contains(.shaderRead)
            && device.readWriteTextureSupport == .tier2
        encoder.setComputePipelineState(prepared == nil ? pipelines.clip : (inPlace ? pipelines.gamutInPlace : pipelines.gamut))
        encoder.setTexture(source, index: 0)
        encoder.setTexture(destination, index: 1)
        encoder.setBytes(&dc, length: MemoryLayout<ConvertParams>.stride, index: 0)
        encoder.setBuffer(codeStarts, offset: 0, index: 1)
        if var prepared {
            encoder.setBytes(&prepared.parameters, length: MemoryLayout<OutputGamut.Parameters>.stride, index: 2)
            encoder.setBytes(&prepared.extra, length: MemoryLayout<OutputGamutStage.Extra>.stride, index: 3)
            encoder.setBuffer(prepared.cuspTable, offset: 0, index: 4)
        }
        encoder.dispatchThreads(MTLSize(width: destination.width, height: destination.height, depth: 1),
                                threadsPerThreadgroup: MTLSize(width: 32, height: 8, depth: 1))
        encoder.endEncoding()
    }

    /// The size `texture` comes to with its longer side at most `longEdge` (`AreaResize.size`), and a pooled texture of it to resize
    /// into, or `texture`'s own size and `nil` where it is no larger.
    private func resizeTarget(_ texture: MTLTexture, longEdge: Int?, gpu: GPU) throws -> (width: Int, height: Int, resized: PooledTexture?) {
        guard let longEdge, longEdge > 0 else { return (texture.width, texture.height, nil) }
        let scale = Double(longEdge) / Double(max(texture.width, texture.height))
        guard scale < 1 else { return (texture.width, texture.height, nil) }
        let size = AreaResize.size(width: texture.width, height: texture.height, scale: scale)
        return (size.width, size.height, try gpu.texturePool.acquire(width: size.width, height: size.height))
    }

    /// A JPEG's or HEIC's picture of `texture` (display-linear light in the working space): resized, mapped and converted into a
    /// pooled BGRA8 IOSurface in one command buffer, as `ImageEncoder.surfacePicture` renders the mapped light, the same bytes.
    func surfacePicture(_ texture: MTLTexture, gpu: GPU, resize: AreaResize, space: OutputSpace, longEdge: Int?, gamut: OutputGamut,
                        consumingTexture: Bool) throws -> CGImage {
        let (width, height, resized) = try resizeTarget(texture, longEdge: longEdge, gpu: gpu)
        let surface = try surfacePool.acquire(width: width, height: height)
        guard let commandBuffer = queue.makeCommandBuffer() else { throw GPUError.noCommandQueue }
        if let resized { try resize.encode(texture, to: resized.texture, into: commandBuffer) }
        try encodeConversion(resized?.texture ?? texture, into: surface.texture, space: space, gamut: gamut,
                             writeBack: consumingTexture && resized == nil, gpu: gpu, commandBuffer: commandBuffer)
        commandBuffer.commit()
        withExtendedLifetime((texture, resized, surface)) { commandBuffer.waitUntilCompleted() }
        if let error = commandBuffer.error { throw error }

        let image = CIImage(cvPixelBuffer: surface.pixelBuffer, options: [.colorSpace: space.colorSpace])
        guard let picture = gpu.ciContext.createCGImage(image, from: image.extent, format: .RGBA8, colorSpace: space.colorSpace,
                                                        deferred: true)
        else { throw EncodeError.imageCreation }
        return picture
    }

    /// A preview's picture of `texture`: resized, mapped and converted into a pooled shared buffer in one command buffer, read where
    /// it lies by an RGBX `CGImage` that gives the buffer back when it goes. Its bytes are `createCGImage`'s of the mapped light.
    func displayImage(_ texture: MTLTexture, gpu: GPU, space: OutputSpace, gamut: OutputGamut, maxPixelSize: Int,
                      resize: AreaResize) throws -> CGImage {
        let (width, height, resized) = try resizeTarget(texture, longEdge: maxPixelSize, gpu: gpu)
        let align = max(4, device.minimumLinearTextureAlignment(for: .rgba8Unorm))
        let bytesPerRow = (width * 4 + align - 1) / align * align
        let length = bytesPerRow * height
        let buffer = try bufferPool.acquire(length: length)
        var handedOver = false
        defer { if !handedOver { bufferPool.recycle(buffer) } }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: width, height: height, mipmapped: false)
        descriptor.usage = [.shaderWrite]
        descriptor.storageMode = .shared
        guard let destination = buffer.makeTexture(descriptor: descriptor, offset: 0, bytesPerRow: bytesPerRow) else {
            throw EncodeError.imageCreation
        }
        guard let commandBuffer = queue.makeCommandBuffer() else { throw GPUError.noCommandQueue }
        if let resized { try resize.encode(texture, to: resized.texture, into: commandBuffer) }
        try encodeConversion(resized?.texture ?? texture, into: destination, space: space, gamut: gamut, writeBack: false, gpu: gpu,
                             commandBuffer: commandBuffer)
        commandBuffer.commit()
        withExtendedLifetime((texture, resized, destination)) { commandBuffer.waitUntilCompleted() }
        if let error = commandBuffer.error { throw error }

        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)
        guard let provider = bufferPool.makeDataProvider(for: buffer, size: length),
              let picture = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: bytesPerRow,
                                    space: space.colorSpace, bitmapInfo: bitmapInfo, provider: provider, decode: nil,
                                    shouldInterpolate: false, intent: .defaultIntent)
        else { throw EncodeError.imageCreation }
        handedOver = true
        return picture
    }

    func removeAllCached() {
        bufferPool.removeAll()
        surfacePool.removeAll()
    }

    /// 16-bit TIFF `CGImage` (`.noneSkipLast`, 64bpp RGBX16) rendered directly into a zero-copy pooled shared `MTLBuffer`
    /// via a linear `rgba16Unorm` texture view, bit-for-bit identical to `CIContext.createCGImage(..., format: .RGBA16)`.
    /// Encodes optional area resize + optional output gamut mapping + color conversion in ONE Metal command buffer.
    func memoryPicture16(_ texture: MTLTexture, colorSpace: CGColorSpace, gpu: GPU, resize: AreaResize,
                         space: OutputSpace, longEdge: Int?, gamut: OutputGamut,
                         consumingTexture: Bool, linearize: ((MTLTexture, CGColorSpace) throws -> PooledTexture)?) throws -> CGImage {
        var source = texture, sourceSpace = colorSpace
        var resized: PooledTexture?
        var linearized: PooledTexture?
        var needsResizeEncode = false
        if let longEdge {
            let scale = Double(longEdge) / Double(max(texture.width, texture.height))
            if scale < 1 {
                let sz = AreaResize.size(width: texture.width, height: texture.height, scale: scale)
                if colorSpace.name == gpu.workingColorSpace.name {
                    resized = try gpu.texturePool.acquire(width: sz.width, height: sz.height)
                    needsResizeEncode = true
                } else if let linearize {
                    let lin = try linearize(texture, colorSpace)
                    linearized = lin
                    sourceSpace = gpu.workingColorSpace
                    resized = try gpu.texturePool.acquire(width: sz.width, height: sz.height)
                    needsResizeEncode = true
                }
            }
        }

        let width = resized?.width ?? source.width
        let height = resized?.height ?? source.height
        let align = max(8, device.minimumLinearTextureAlignment(for: .rgba16Unorm))
        let bytesPerRow = ((width * 8) + align - 1) & ~(align - 1)
        let totalBytes = bytesPerRow * height
        let buffer = try bufferPool.acquire(length: totalBytes)
        let outDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Unorm, width: width, height: height, mipmapped: false)
        outDesc.usage = [.shaderWrite, .renderTarget]
        outDesc.storageMode = .shared
        guard let outTex = buffer.makeTexture(descriptor: outDesc, offset: 0, bytesPerRow: bytesPerRow) else {
            bufferPool.recycle(buffer)
            throw EncodeError.imageCreation
        }

        guard let commandBuffer = queue.makeCommandBuffer() else {
            bufferPool.recycle(buffer)
            throw GPUError.noCommandQueue
        }

        if needsResizeEncode, let resized {
            let resizeSrc = linearized?.texture ?? texture
            try resize.encode(resizeSrc, to: resized.texture, into: commandBuffer)
            source = resized.texture
        }

        var mapped: PooledTexture?
        if sourceSpace.name == gpu.workingColorSpace.name, gamut != .clip {
            let gamutStage = try gpu.outputGamutStage()
            mapped = try gamutStage.encode(source, into: space, gamut: gamut,
                                           inPlace: resized != nil || consumingTexture,
                                           commandBuffer: commandBuffer)
            if let mapped { source = mapped.texture }
        }

        guard let ciImage = CIImage(mtlTexture: source, options: [.colorSpace: sourceSpace]) else {
            bufferPool.recycle(buffer)
            throw EncodeError.imageCreation
        }
        let flipped = ciImage.transformed(by: CGAffineTransform(scaleX: 1, y: -1).translatedBy(x: 0, y: -ciImage.extent.height))
        gpu.ciContext.render(flipped, to: outTex, commandBuffer: commandBuffer, bounds: flipped.extent, colorSpace: space.colorSpace)
        commandBuffer.commit()
        withExtendedLifetime((texture, linearized, resized, mapped, outTex)) {
            commandBuffer.waitUntilCompleted()
        }
        if let error = commandBuffer.error {
            bufferPool.recycle(buffer)
            throw error
        }

        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder16Little.rawValue)
        guard let provider = bufferPool.makeDataProvider(for: buffer, size: totalBytes),
              let cgImage = CGImage(width: width, height: height, bitsPerComponent: 16, bitsPerPixel: 64,
                                    bytesPerRow: bytesPerRow, space: space.colorSpace, bitmapInfo: bitmapInfo,
                                    provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
        else {
            throw EncodeError.imageCreation
        }
        return cgImage
    }

    /// Renders a `CIImage` into a zero-copy 16-bit `CGImage` (`ImageEncoder.memoryPicture` fast path).
    func memoryPicture16(from image: CIImage, gpu: GPU, space: OutputSpace) throws -> CGImage {
        let width = Int(image.extent.width), height = Int(image.extent.height)
        guard width > 0, height > 0 else { throw EncodeError.imageCreation }
        let align = max(8, device.minimumLinearTextureAlignment(for: .rgba16Unorm))
        let bytesPerRow = ((width * 8) + align - 1) & ~(align - 1)
        let totalBytes = bytesPerRow * height
        let buffer = try bufferPool.acquire(length: totalBytes)
        let outDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Unorm, width: width, height: height, mipmapped: false)
        outDesc.usage = [.shaderWrite, .renderTarget]
        outDesc.storageMode = .shared
        guard let outTex = buffer.makeTexture(descriptor: outDesc, offset: 0, bytesPerRow: bytesPerRow) else {
            bufferPool.recycle(buffer)
            throw EncodeError.imageCreation
        }
        guard let commandBuffer = queue.makeCommandBuffer() else {
            bufferPool.recycle(buffer)
            throw GPUError.noCommandQueue
        }
        let shifted = image.extent.origin == .zero ? image : image.transformed(by: CGAffineTransform(translationX: -image.extent.origin.x, y: -image.extent.origin.y))
        let flipped = shifted.transformed(by: CGAffineTransform(scaleX: 1, y: -1).translatedBy(x: 0, y: -CGFloat(height)))
        gpu.ciContext.render(flipped, to: outTex, commandBuffer: commandBuffer, bounds: CGRect(x: 0, y: 0, width: width, height: height),
                             colorSpace: space.colorSpace)
        commandBuffer.commit()
        withExtendedLifetime(outTex) { commandBuffer.waitUntilCompleted() }
        if let error = commandBuffer.error {
            bufferPool.recycle(buffer)
            throw error
        }
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder16Little.rawValue)
        guard let provider = bufferPool.makeDataProvider(for: buffer, size: totalBytes),
              let cgImage = CGImage(width: width, height: height, bitsPerComponent: 16, bitsPerPixel: 64,
                                    bytesPerRow: bytesPerRow, space: space.colorSpace, bitmapInfo: bitmapInfo,
                                    provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
        else { throw EncodeError.imageCreation }
        return cgImage
    }
}

import Foundation
import Metal

/// Puts back what Apple's RAW 8 noise stage takes from a lossless M or S raw.
///
/// With any of moire, luminance or colour noise reduction above 0, the stage holds the smooth part of a YCbCr raw
/// under a ceiling well below the clip: about 0.46 of a clip at 1.13 on the samples, and elsewhere by the camera's
/// white balance (measured on macOS 27.2.1). A flat area above it comes out as the ceiling, and a dark pixel beside a
/// blown one loses what the area round it lost, so it goes under black. Bayer raws are not affected.
///
/// The same decode without noise reduction has no ceiling, so what a pixel lost is the smooth part of the difference
/// between the two. A difference that averages to nothing is noise and stays out; one that changes from pixel to pixel
/// as much as it does on average is an edge of the loss, and is put back whole. Only pixels near something bright can
/// have lost anything, and every other pixel is the noise-reduced decode's to the bit.
final class NoiseCeilingRepair {
    /// How far a pixel's answer looks, in pixels of a full-size decode.
    static let reach = 8
    /// The most of a side one pass takes: four working textures of a whole Medium frame are 450 MB, of this 136.
    static let longestTile = 2048

    /// Radii in the decode's own pixels.
    struct Radii: Equatable {
        var near: Int
        var loss: Int
        var smooth: Int

        init(scale: Float) {
            func radius(_ full: Float, atLeast least: Int) -> Int { max(least, Int((full * min(1, scale)).rounded(.up))) }
            near = radius(Float(NoiseCeilingRepair.reach), atLeast: 2)
            loss = radius(4, atLeast: 1)
            smooth = radius(2, atLeast: 1)
        }
    }

    /// The two decodes of a tile and what is worked out from them, one set for every tile of a frame.
    struct Workspace {
        let reduced: PooledTexture
        let plain: PooledTexture
        fileprivate let means: PooledTexture
        fileprivate let differences: PooledTexture

        init(width: Int, height: Int, pool: TexturePool) throws {
            func texture() throws -> PooledTexture { try pool.acquire(width: width, height: height) }
            (reduced, plain, means, differences) = (try texture(), try texture(), try texture(), try texture())
        }
    }

    private struct Parameters {
        var near: Int32
        var loss: Int32
        var smooth: Int32
        var gain: Float
        var seen: SIMD2<UInt32>
        var from: SIMD2<UInt32>
        var to: SIMD2<UInt32>
        var size: SIMD2<UInt32>
    }

    private struct Pipelines {
        let rows: MTLComputePipelineState
        let columns: MTLComputePipelineState
    }

    private static let cacheLock = NSLock()
    nonisolated(unsafe) private static var cachedByDevice: [ObjectIdentifier: Pipelines] = [:]

    private let gpu: GPU
    private let pipelines: Pipelines

    init(gpu: GPU) throws {
        self.gpu = gpu
        pipelines = try Self.cacheLock.withLock {
            let key = ObjectIdentifier(gpu.device)
            if let made = Self.cachedByDevice[key] { return made }
            let library = try gpu.device.makeLibrary(source: Self.source, options: nil)
            func pipeline(_ name: String) throws -> MTLComputePipelineState {
                guard let function = library.makeFunction(name: name) else { throw GPUError.shaderFunctionMissing(name) }
                return try gpu.device.makeComputePipelineState(function: function)
            }
            let made = Pipelines(rows: try pipeline("noise_ceiling_rows"), columns: try pipeline("noise_ceiling_columns"))
            Self.cachedByDevice[key] = made
            return made
        }
    }

    /// `workspace` holds the decodes of a tile and the pixels round it, `seen` across; the part of it from `origin`, `size`
    /// across, goes into `output` at `place`. `gain` is what the decode multiplies the sensor's light by.
    func apply(_ workspace: Workspace, seen: (width: Int, height: Int), origin: (x: Int, y: Int), size: (width: Int, height: Int),
               scale: Float, gain: Float, to output: MTLTexture, at place: (x: Int, y: Int)) throws {
        func pair(_ a: Int, _ b: Int) -> SIMD2<UInt32> { SIMD2(UInt32(a), UInt32(b)) }
        let radii = Radii(scale: scale)
        var parameters = Parameters(near: Int32(radii.near), loss: Int32(radii.loss), smooth: Int32(radii.smooth), gain: gain,
                                    seen: pair(seen.width, seen.height), from: pair(origin.x, origin.y), to: pair(place.x, place.y),
                                    size: pair(size.width, size.height))
        guard let commands = gpu.queue.makeCommandBuffer(), let encoder = commands.makeComputeCommandEncoder() else {
            throw GPUError.noCommandQueue
        }
        encoder.setBytes(&parameters, length: MemoryLayout<Parameters>.stride, index: 0)
        encoder.setTextures([workspace.reduced.texture, workspace.plain.texture, workspace.means.texture, workspace.differences.texture,
                             output], range: 0..<5)
        for (pipeline, area) in [(pipelines.rows, seen), (pipelines.columns, size)] {
            encoder.setComputePipelineState(pipeline)
            let across = pipeline.threadExecutionWidth
            encoder.dispatchThreads(MTLSize(width: area.width, height: area.height, depth: 1), threadsPerThreadgroup:
                MTLSize(width: across, height: max(1, pipeline.maxTotalThreadsPerThreadgroup / across), depth: 1))
        }
        encoder.endEncoding()
        commands.commit()
        withExtendedLifetime(workspace) { commands.waitUntilCompleted() }
        if let error = commands.error { throw error }
    }

    private static let source = #"""
    #include <metal_stdlib>
    using namespace metal;

    struct Parameters {
        int near, loss, smooth;
        float gain;
        uint2 seen, from, to, size;
    };
    constant float3 luma = float3(0.2627f, 0.6780f, 0.0593f);
    // Keeps a small difference's square within half precision.
    constant float squares = 256.0f;

    // Along each row: the difference's and the clean picture's mean over `loss`, the clean picture's greatest over `near`
    // and the difference's mean square over `smooth`; then the difference's mean over `smooth`.
    kernel void noise_ceiling_rows(texture2d<float, access::read> reduced [[texture(0)]],
                                   texture2d<float, access::read> plain [[texture(1)]],
                                   texture2d<float, access::write> means [[texture(2)]],
                                   texture2d<float, access::write> differences [[texture(3)]],
                                   constant Parameters& p [[buffer(0)]], uint2 at [[thread_position_in_grid]]) {
        int last = int(p.seen.x) - 1;
        float4 mean = float4(0.0f, 0.0f, -INFINITY, 0.0f);
        float3 difference = 0.0f;
        for (int k = -p.near; k <= p.near; k++) {
            uint2 q = uint2(clamp(int(at.x) + k, 0, last), at.y);
            float3 clean = plain.read(q).rgb / p.gain;
            float level = dot(clean, luma);
            mean.z = max(mean.z, level);
            if (abs(k) > p.loss) { continue; }
            float3 d = clean - reduced.read(q).rgb / p.gain;
            float dl = dot(d, luma);
            mean.xy += float2(dl, level);
            if (abs(k) > p.smooth) { continue; }
            mean.w += dl * dl * squares;
            difference += d;
        }
        mean.xy /= float(2 * p.loss + 1);
        mean.w /= float(2 * p.smooth + 1);
        means.write(mean, at);
        differences.write(float4(difference / float(2 * p.smooth + 1), 0.0f), at);
    }

    kernel void noise_ceiling_columns(texture2d<float, access::read> reduced [[texture(0)]],
                                      texture2d<float, access::read> plain [[texture(1)]],
                                      texture2d<float, access::read> means [[texture(2)]],
                                      texture2d<float, access::read> differences [[texture(3)]],
                                      texture2d<float, access::write> out [[texture(4)]],
                                      constant Parameters& p [[buffer(0)]], uint2 at [[thread_position_in_grid]]) {
        uint2 here = at + p.from;
        int last = int(p.seen.y) - 1;
        float4 mean = float4(0.0f, 0.0f, -INFINITY, 0.0f);
        float3 smooth = 0.0f;
        for (int k = -p.near; k <= p.near; k++) {
            uint2 q = uint2(here.x, clamp(int(here.y) + k, 0, last));
            float4 row = means.read(q);
            mean.z = max(mean.z, row.z);
            if (abs(k) <= p.loss) { mean.xy += row.xy; }
            if (abs(k) <= p.smooth) { mean.w += row.w; smooth += differences.read(q).rgb; }
        }
        float4 kept = reduced.read(here);
        // The ceiling is at 0.42 or above for every white balance tried.
        if (mean.z < 0.3f) { out.write(kept, at + p.to); return; }
        mean.xy /= float(2 * p.loss + 1);
        mean.w /= float(2 * p.smooth + 1) * squares;
        smooth /= float(2 * p.smooth + 1);
        float3 d = (plain.read(here).rgb - kept.rgb) / p.gain;
        float dl = dot(d, luma), level = max(0.1f, mean.y);
        // Noise averages to under 1 percent of the level over the wide window; a pixel alone that lost far more than
        // noise could is a glint or a gap too small to move the average.
        float lost = max(smoothstep(0.01f, 0.03f, abs(mean.x) / level), smoothstep(0.15f, 0.35f, abs(dl) / level));
        if (lost == 0.0f) { out.write(kept, at + p.to); return; }
        float centre = dot(smooth, luma), square = centre * centre;
        float spread = max(mean.w - square, (dl - centre) * (dl - centre));
        float edge = smoothstep(0.1f, 0.4f, spread / (square + 1e-6f));
        out.write(float4(kept.rgb + p.gain * lost * mix(smooth, d, edge), kept.a), at + p.to);
    }
    """#
}

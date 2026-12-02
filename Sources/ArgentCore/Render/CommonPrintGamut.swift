import Metal

/// Maps Common Print into the delivery gamut while keeping the target's own print toe.
struct CommonPrintGamut {
    static let version = "1"
    private let gpu: GPU
    private let resize: AreaResize
    private let pipeline: MTLComputePipelineState

    init(gpu: GPU) throws {
        self.gpu = gpu
        resize = try AreaResize(gpu: gpu)
        let library = try gpu.device.makeLibrary(source: Self.source, options: nil)
        guard let kernel = library.makeFunction(name: "common_print_gamut") else {
            throw GPUError.shaderFunctionMissing("common_print_gamut")
        }
        pipeline = try gpu.device.makeComputePipelineState(function: kernel)
    }

    func apply(detail: MTLTexture, to print: MTLTexture) throws -> Double {
        let scale = min(1, Double(CommonPrintDetail.guideLongSide) / Double(max(detail.width, detail.height)))
        let size = AreaResize.size(width: detail.width, height: detail.height, scale: scale)
        let guide = try gpu.texturePool.acquire(width: size.width, height: size.height)
        guard let commands = gpu.queue.makeCommandBuffer() else { throw GPUError.noCommandQueue }
        try resize.encode(detail, to: guide.texture, into: commands)
        guard let encoder = commands.makeComputeCommandEncoder() else { throw GPUError.noEncoder }
        encoder.setComputePipelineState(pipeline)
        encoder.setTexture(detail, index: 0)
        encoder.setTexture(print, index: 1)
        encoder.setTexture(guide.texture, index: 2)
        encoder.dispatchPixels(pipeline, width: print.width, height: print.height)
        encoder.endEncoding()
        commands.commit()
        withExtendedLifetime(guide) { commands.waitUntilCompleted() }
        if let error = commands.error { throw error }
        return commands.gpuEndTime - commands.gpuStartTime
    }

    private static let source = """
    #include <metal_stdlib>
    using namespace metal;

    static float3 to_srgb(float3 rec) {
        return float3(dot(rec, float3( 1.660491f, -0.587641f, -0.072850f)),
                      dot(rec, float3(-0.124550f,  1.132900f, -0.008349f)),
                      dot(rec, float3(-0.018151f, -0.100579f,  1.118730f)));
    }

    static float3 to_rec2020(float3 rgb) {
        return float3(dot(rgb, float3(0.627404f, 0.329283f, 0.043313f)),
                      dot(rgb, float3(0.069097f, 0.919541f, 0.011362f)),
                      dot(rgb, float3(0.016392f, 0.088013f, 0.895595f)));
    }

    kernel void common_print_gamut(texture2d<half, access::read> detail [[texture(0)]],
                                  texture2d<half, access::read_write> print [[texture(1)]],
                                  texture2d<float, access::sample> guide [[texture(2)]],
                                  uint2 p [[thread_position_in_grid]]) {
        constexpr float3 luma = float3(0.212639f, 0.715169f, 0.072192f);
        half4 ordinary = detail.read(p), common = print.read(p);
        float3 base = to_srgb(float3(ordinary.rgb)), target = to_srgb(float3(common.rgb));
        float baseY = dot(base, luma), targetY = dot(target, luma);
        constexpr float toe = 0.0025f, toeEnd = 0.032f;
        if (baseY <= toe || targetY <= 0.0f || (baseY >= 0.99f && targetY >= 0.98f)) {
            print.write(ordinary, p);
            return;
        }

        // Use the ordinary print's local light level for the toe, so adjacent texture
        // samples follow the same transition. The pixel itself anchors true blacks.
        constexpr sampler smooth(coord::normalized, address::clamp_to_edge, filter::linear);
        float2 uv = (float2(p) + 0.5f) / float2(detail.get_width(), detail.get_height());
        float2 pitch = 1.0f / float2(guide.get_width(), guide.get_height());
        float3 local = (4.0f * guide.sample(smooth, uv).rgb
                        + guide.sample(smooth, uv - float2(pitch.x, 0.0f)).rgb
                        + guide.sample(smooth, uv + float2(pitch.x, 0.0f)).rgb
                        + guide.sample(smooth, uv - float2(0.0f, pitch.y)).rgb
                        + guide.sample(smooth, uv + float2(0.0f, pitch.y)).rgb) * 0.125f;
        float guideY = clamp(dot(local, float3(0.262700f, 0.677998f, 0.059302f)), 0.5f * baseY, 2.0f * baseY);
        float weight = smoothstep(log2(toe), log2(toeEnd), log2(guideY))
                     * smoothstep(log2(toe), log2(0.006f), log2(baseY));
        float y = exp2(mix(log2(baseY), log2(targetY), weight));
        float3 chroma = y * mix(base / baseY - 1.0f, target / targetY - 1.0f, weight);
        if (y > 0.92f) {
            float over = y - 0.92f;
            y = 0.92f + 0.08f * over / (0.08f + over);
        }

        // Compress along a constant-luminance ray. The low bound depends on the ordinary
        // signal and print luminance so fully out-of-gamut pixels still carry variation.
        // Leave headroom for half-float working storage and the subsequent color transform.
        float3 low = min(0.05f * y, 0.5f * max(base, 0.0f));
        float3 high = 1.0f - min(0.006f, 0.4f * max(1.0f - base, 0.0f));
        float3 room = select(y - low, max(high - y, 0.25f * (1.0f - y)), chroma > 0.0f);
        float3 fractions = abs(chroma) / max(room, 1e-7f);
        float used = max(fractions.r, max(fractions.g, fractions.b));
        constexpr float knee = 0.98f, width = 1.0f - knee;
        if (used > knee) {
            float over = used - knee;
            chroma *= (knee + width * over / (width + over)) / used;
        } else if (weight == 1.0f && y <= 0.92f) {
            return;
        }
        print.write(half4(half3(to_rec2020(y + chroma)), common.a), p);
    }
    """
}

import Metal

struct LocalPrintCastPass {
    private let gpu: GPU
    private let resize: AreaResize
    private let pipeline: MTLComputePipelineState

    init(gpu: GPU) throws {
        self.gpu = gpu
        resize = try AreaResize(gpu: gpu)
        let library = try gpu.device.makeLibrary(source: Self.source, options: nil)
        guard let kernel = library.makeFunction(name: "apply_local_print_cast") else {
            throw GPUError.shaderFunctionMissing("apply_local_print_cast")
        }
        pipeline = try gpu.device.makeComputePipelineState(function: kernel)
    }

    func encode(detail: MTLTexture, common: MTLTexture, output: MTLTexture,
                into commands: MTLCommandBuffer) throws -> PooledTexture {
        let scale = min(1, Double(LocalPrintCast.guideLongSide) / Double(max(detail.width, detail.height)))
        let size = AreaResize.size(width: detail.width, height: detail.height, scale: scale)
        let guide = try gpu.texturePool.acquire(width: size.width, height: size.height)
        try resize.encode(detail, to: guide.texture, into: commands)

        guard let encoder = commands.makeComputeCommandEncoder() else { throw GPUError.noEncoder }
        encoder.setComputePipelineState(pipeline)
        encoder.setTexture(detail, index: 0)
        encoder.setTexture(common, index: 1)
        encoder.setTexture(guide.texture, index: 2)
        encoder.setTexture(output, index: 3)
        encoder.dispatchPixels(pipeline, width: detail.width, height: detail.height)
        encoder.endEncoding()
        return guide
    }

    static let source = """
    #include <metal_stdlib>
    using namespace metal;

    constant float3 print_luma = float3(0.2627f, 0.6780f, 0.0593f);

    static float3 linear_srgb(float3 rgb) {
        return float3(dot(rgb, float3( 1.660491f, -0.587641f, -0.072850f)),
                      dot(rgb, float3(-0.124550f,  1.132900f, -0.008349f)),
                      dot(rgb, float3(-0.018151f, -0.100579f,  1.118730f)));
    }

    static float largest(float3 x) { return max(x.r, max(x.g, x.b)); }
    static float smallest(float3 x) { return min(x.r, min(x.g, x.b)); }

    kernel void apply_local_print_cast(texture2d<half, access::read> detail [[texture(0)]],
                                       texture2d<half, access::read> common [[texture(1)]],
                                       texture2d<float, access::sample> guide [[texture(2)]],
                                       texture2d<half, access::write> output [[texture(3)]],
                                       uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= detail.get_width() || gid.y >= detail.get_height()) return;
        half4 original = detail.read(gid);
        float3 rgb = float3(original.rgb);
        float3 target = float3(common.read(gid).rgb);
        float y = dot(rgb, print_luma), targetY = dot(target, print_luma);
        float3 srgb = linear_srgb(rgb);
        // Linear sRGB headroom includes margin for working half-float storage and the output transform.
        constexpr float low = 0.0009f, high = 0.9955f;
        if (y <= 0.025f || targetY <= 0.005f || smallest(srgb) <= low || largest(srgb) >= high) {
            output.write(original, gid);
            return;
        }

        constexpr sampler smooth(coord::normalized, address::clamp_to_edge, filter::linear);
        float2 uv = (float2(gid) + 0.5f) / float2(detail.get_width(), detail.get_height());
        float2 pitch = 1.0f / float2(guide.get_width(), guide.get_height());
        float2 dx = float2(pitch.x, 0.0f), dy = float2(0.0f, pitch.y);
        float3 center = guide.sample(smooth, uv).rgb;
        float3 left = guide.sample(smooth, uv - dx).rgb, right = guide.sample(smooth, uv + dx).rgb;
        float3 up = guide.sample(smooth, uv - dy).rgb, down = guide.sample(smooth, uv + dy).rgb;
        float guideY = dot(center, print_luma);
        float3 extent = max(max(left, right), max(up, down)) - min(min(left, right), min(up, down));
        float activity = largest(max(extent, 2.0f * abs(rgb - center))) / (0.05f + max(guideY, 0.0f));
        float strength = smoothstep(0.025f, 0.13f, min(y, guideY))
                       * smoothstep(0.005f, 0.02f, targetY)
                       * (1.0f - smoothstep(0.70f, 0.94f, max(y, guideY)))
                       * (1.0f - smoothstep(0.10f, 0.42f, activity));
        strength *= smoothstep(low, 0.003f, smallest(srgb)) * smoothstep(1.0f - high, 0.02f, 1.0f - largest(srgb));

        // Scale the stock's common-cast color to Detail's luminance. Every applied step then lies
        // in the same luminance plane, and no neighboring pixel supplies any of the color movement.
        float3 movement = strength * (target * (y / targetY) - rgb);
        float3 step = linear_srgb(movement);
        float3 room = select(srgb - low, high - srgb, step >= 0.0f);
        float permitted = smallest(room / max(abs(step), 1e-6f));
        // A smooth minimum around the limit stays below both the requested and safe strengths.
        float knee = max(0.0f, 0.25f - abs(1.0f - permitted));
        float safe = max(0.0f, min(1.0f, permitted) - knee * knee);
        output.write(half4(half3(rgb + safe * movement), original.a), gid);
    }
    """
}

import Metal

/// Calibrated input scaling and the selected-pair chroma counterfactual.
package struct CommonRecipePass {
    static let scaleVersion = "1"
    private let gpu: GPU
    private let scaleInput: MTLComputePipelineState
    private let transfer: MTLComputePipelineState

    package init(gpu: GPU) throws {
        self.gpu = gpu
        let library = try gpu.device.makeLibrary(source: Self.source, options: nil)
        guard let scale = library.makeFunction(name: "common_recipe_scale"),
              let transfer = library.makeFunction(name: "common_recipe_transfer") else {
            throw GPUError.shaderFunctionMissing("common recipe")
        }
        scaleInput = try gpu.device.makeComputePipelineState(function: scale)
        self.transfer = try gpu.device.makeComputePipelineState(function: transfer)
    }

    package func exposed(_ frame: LinearFrame, stops: Float, into scratch: PooledTexture? = nil) throws -> LinearFrame {
        guard stops != 0 else { return frame }
        let image = try scratch ?? gpu.texturePool.acquire(width: frame.width, height: frame.height)
        try run(scaleInput, textures: [frame.texture, image.texture]) { encoder in
            var gain = exp2(stops)
            encoder.setBytes(&gain, length: MemoryLayout<Float>.size, index: 0)
        }
        return LinearFrame(image: image, decoderVersion: frame.decoderVersion, scale: frame.scale,
                           pins: frame.pins, readback: frame.readback, picture: frame.picture, lens: frame.lens)
    }

    package func carryingChroma(finished: PooledTexture, nativeClean: PooledTexture,
                                commonClean: PooledTexture) throws -> PooledTexture {
        let output = try gpu.texturePool.acquire(width: finished.width, height: finished.height)
        try run(transfer, textures: [finished.texture, nativeClean.texture, commonClean.texture, output.texture])
        return output
    }

    private func run(_ pipeline: MTLComputePipelineState, textures: [MTLTexture],
                     configure: (MTLComputeCommandEncoder) -> Void = { _ in }) throws {
        guard let commands = gpu.queue.makeCommandBuffer() else { throw GPUError.noCommandQueue }
        guard let encoder = commands.makeComputeCommandEncoder() else { throw GPUError.noEncoder }
        encoder.setComputePipelineState(pipeline)
        for (index, texture) in textures.enumerated() { encoder.setTexture(texture, index: index) }
        configure(encoder)
        encoder.dispatchPixels(pipeline, width: textures[0].width, height: textures[0].height)
        encoder.endEncoding()
        commands.commit()
        commands.waitUntilCompleted()
        if let error = commands.error { throw error }
    }

    private static let source = """
    #include <metal_stdlib>
    using namespace metal;

    kernel void common_recipe_scale(texture2d<half, access::read> source [[texture(0)]],
                                    texture2d<half, access::write> output [[texture(1)]],
                                    constant float &gain [[buffer(0)]],
                                    uint2 p [[thread_position_in_grid]]) {
        half4 rgba = source.read(p);
        output.write(half4(half3(float3(rgba.rgb) * gain), rgba.a), p);
    }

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

    kernel void common_recipe_transfer(texture2d<half, access::read> finished [[texture(0)]],
                                       texture2d<half, access::read> native_clean [[texture(1)]],
                                       texture2d<half, access::read> common_clean [[texture(2)]],
                                       texture2d<half, access::write> output [[texture(3)]],
                                       uint2 p [[thread_position_in_grid]]) {
        constexpr float3 luma = float3(0.212639f, 0.715169f, 0.072192f);
        half4 original = finished.read(p);
        float3 native = to_srgb(float3(native_clean.read(p).rgb));
        float3 common = to_srgb(float3(common_clean.read(p).rgb));
        float nativeY = dot(native, luma), commonY = dot(common, luma);
        if (nativeY <= 0.0f || commonY <= 0.0f || all(native == common)) {
            output.write(original, p);
            return;
        }

        float3 base = clamp(to_srgb(float3(original.rgb)), 0.0f, 1.0f);
        float3 delta = dot(base, luma) * (common / commonY - native / nativeY);
        // Follow the measured color direction only as far as the linear output gamut allows.
        float3 room = select(base, 1.0f - base, delta > 0.0f);
        float3 limit = select(float3(1.0f), room / max(abs(delta), 1e-12f), delta != 0.0f);
        float fraction = clamp(min(limit.r, min(limit.g, limit.b)), 0.0f, 1.0f);
        output.write(fraction == 0.0f ? original : half4(half3(to_rec2020(base + fraction * delta)), original.a), p);
    }
    """
}

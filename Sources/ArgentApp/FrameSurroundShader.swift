import ArgentCore
import CoreGraphics
import Metal

struct FrameSurroundDrawState: Equatable {
    var viewSize: CGSize
    var workspaceSize: CGSize
    var photoRect: CGRect?
    var previousPhotoRect: CGRect?
    var palette: ThemePalette
    var outputSpace: OutputSpace
    var intensity: Float
    var blend: Float
    var hasCurrent: Bool
    var hasPrevious: Bool
    var showsShadow = true
    /// How far across the photograph a comparison's divider stands.
    var divider: CGFloat?
}

@MainActor final class FrameSurroundTextureSet {
    /// The rows, columns and field of a photograph to blend, or the near and broad blur of one that glows.
    struct Photo {
        let textures: [MTLTexture]
        let blends: Bool
    }

    private(set) var current: Photo?
    private(set) var previous: Photo?
    /// The photograph left of a comparison's divider.
    var left: Photo?

    func clear() {
        current = nil
        previous = nil
        left = nil
    }

    func push(_ photo: Photo, keepPrevious: Bool) {
        previous = keepPrevious && current?.blends == photo.blends ? current : nil
        current = photo
    }
}

@MainActor final class FrameSurroundRenderer {
    nonisolated static let pixelFormat: MTLPixelFormat = .bgra8Unorm
    nonisolated static let maxDrawableSide = 4096
    nonisolated static let glowSide = 48

    let device: MTLDevice
    let shaderUniformsSize: Int
    let shaderUniformOffsets: [String: Int]

    private let queue: MTLCommandQueue
    private let blendPipeline: MTLRenderPipelineState
    private let glowPipeline: MTLRenderPipelineState
    private let blurPipeline: MTLRenderPipelineState
    private let blank: MTLTexture

    /// The display's own pixels when the surround blends. It meets the photograph at full sharpness, so a coarser
    /// drawable would show the join. A glow has no detail to lose and takes a scale of 1.
    nonisolated static func drawableSize(for size: CGSize, backingScale: CGFloat) -> (width: Int, height: Int) {
        guard size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0 else { return (1, 1) }
        let longest = max(size.width, size.height)
        let scale = min(max(1, backingScale), CGFloat(maxDrawableSide) / longest)
        let width = max(1, Int((size.width * scale).rounded(.up)))
        let height = max(1, Int((size.height * scale).rounded(.up)))
        return (width, height)
    }

    init(device: MTLDevice) throws {
        self.device = device
        guard let queue = device.makeCommandQueue() else { throw GPUError.noCommandQueue }
        self.queue = queue

        let library = try device.makeLibrary(source: Self.source, options: nil)
        guard let vertex = library.makeFunction(name: Self.vertexName) else {
            throw GPUError.shaderFunctionMissing(Self.vertexName)
        }
        func pipeline(
            _ name: String, _ format: MTLPixelFormat
        ) throws -> (MTLRenderPipelineState, MTLRenderPipelineReflection?) {
            guard let fragment = library.makeFunction(name: name) else { throw GPUError.shaderFunctionMissing(name) }
            let desc = MTLRenderPipelineDescriptor()
            desc.label = name
            desc.vertexFunction = vertex
            desc.fragmentFunction = fragment
            desc.colorAttachments[0].pixelFormat = format
            desc.colorAttachments[0].isBlendingEnabled = false
            return try device.makeRenderPipelineState(descriptor: desc, options: .bindingInfo)
        }
        let (blend, reflection) = try pipeline(Self.blendFragmentName, Self.pixelFormat)
        blendPipeline = blend
        glowPipeline = try pipeline(Self.glowFragmentName, Self.pixelFormat).0
        blurPipeline = try pipeline(Self.blurFragmentName, .rgba16Float).0

        let binding = reflection?.fragmentBindings
            .first { $0.type == .buffer && $0.index == Self.uniformsIndex } as? MTLBufferBinding
        shaderUniformsSize = binding?.bufferDataSize ?? 0
        shaderUniformOffsets = Dictionary(
            uniqueKeysWithValues: (binding?.bufferStructType?.members ?? []).map { ($0.name, $0.offset) }
        )

        let empty = FrameSurroundSample.Raster(width: 1, height: 1, pixels: [0])
        guard let blank = Self.texture(empty, label: "Frame surround fallback", mipmapped: false, on: device) else {
            throw GPUError.textureAllocation
        }
        self.blank = blank
    }

    private static func texture(
        _ raster: FrameSurroundSample.Raster, label: String, format: MTLPixelFormat = .rgba8Unorm_srgb,
        mipmapped: Bool, on device: MTLDevice
    ) -> MTLTexture? {
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: format, width: raster.width, height: raster.height, mipmapped: mipmapped
        )
        desc.usage = [.shaderRead]
        desc.storageMode = .shared
        guard let texture = device.makeTexture(descriptor: desc) else { return nil }
        texture.label = label
        raster.pixels.withUnsafeBytes { pixels in
            texture.replace(region: MTLRegionMake2D(0, 0, raster.width, raster.height), mipmapLevel: 0,
                            withBytes: pixels.baseAddress!, bytesPerRow: raster.width * 4)
        }
        return texture
    }

    func upload(
        _ sample: FrameSurroundSample,
        into textures: FrameSurroundTextureSet,
        keepPrevious: Bool
    ) -> MTLCommandBuffer? {
        guard let buffer = queue.makeCommandBuffer(), let photo = photo(of: sample, on: buffer) else { return nil }
        textures.push(photo, keepPrevious: keepPrevious)
        return buffer
    }

    func uploadLeft(
        _ sample: FrameSurroundSample,
        into textures: FrameSurroundTextureSet,
        on existingBuffer: MTLCommandBuffer? = nil
    ) -> MTLCommandBuffer? {
        // If this fails, the last comparison's picture must not stand beside a new film.
        textures.left = nil
        guard let buffer = existingBuffer ?? queue.makeCommandBuffer(), let photo = photo(of: sample, on: buffer) else { return nil }
        textures.left = photo
        return buffer
    }

    private func photo(of sample: FrameSurroundSample, on buffer: MTLCommandBuffer) -> FrameSurroundTextureSet.Photo? {
        // Filtering an sRGB format happens in linear light, so a blend mixes colors as a lens would. A glow averages the
        // stored values, which keeps bright specks from lifting it.
        let format: MTLPixelFormat = sample.blends ? .rgba8Unorm_srgb : .rgba8Unorm
        let rasters = (sample.rim.map { [($0.rows, "rows"), ($0.columns, "columns")] } ?? []) + [(sample.field, "field")]
        // Fresh textures let earlier command buffers finish reading their own mip levels.
        var photo: [MTLTexture] = []
        for (raster, label) in rasters {
            guard let texture = Self.texture(raster, label: "Frame surround \(label)", format: format,
                                             mipmapped: true, on: device) else { return nil }
            photo.append(texture)
        }
        guard let blit = buffer.makeBlitCommandEncoder() else { return nil }
        buffer.label = "Frame surround upload"
        for texture in photo where texture.mipmapLevelCount > 1 {
            blit.generateMipmaps(for: texture)
        }
        blit.endEncoding()
        if !sample.blends {
            guard let glow = glow(of: photo[0], sample: sample, on: buffer) else { return nil }
            photo = glow
        }
        return .init(textures: photo, blends: sample.blends)
    }

    /// Two wide Gaussian blurs of the photograph at thumbnail size, the second made from the first.
    private func glow(of field: MTLTexture, sample: FrameSurroundSample, on buffer: MTLCommandBuffer) -> [MTLTexture]? {
        let photo = SIMD2(Float(sample.width), Float(sample.height))
        let size = (photo * min(1, Float(Self.glowSide) / photo.max())).rounded(.toNearestOrAwayFromZero)
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba16Float, width: max(1, Int(size.x)), height: max(1, Int(size.y)), mipmapped: false
        )
        desc.usage = [.renderTarget, .shaderRead]
        desc.storageMode = .private
        guard let near = device.makeTexture(descriptor: desc), let broad = device.makeTexture(descriptor: desc),
              let scratch = device.makeTexture(descriptor: desc) else { return nil }
        near.label = "Frame surround near glow"
        broad.label = "Frame surround broad glow"
        scratch.label = "Frame surround glow scratch"

        let across = SIMD2(1 / Float(desc.width), 0), down = SIMD2(0, 1 / Float(desc.height))
        let mip = max(0, log2(Float(max(field.width, field.height)) / Float(max(desc.width, desc.height))))
        let nearBlur: (Float, Float) = (4.2, 10), broadBlur: (Float, Float) = (14.4, 20)
        let passes = [(field, scratch, across, nearBlur), (scratch, near, down, nearBlur),
                      (near, scratch, across, broadBlur), (scratch, broad, down, broadBlur)]
        for (source, target, step, (sigma, radius)) in passes {
            let pass = MTLRenderPassDescriptor()
            pass.colorAttachments[0].texture = target
            pass.colorAttachments[0].loadAction = .dontCare
            pass.colorAttachments[0].storeAction = .store
            guard let encoder = buffer.makeRenderCommandEncoder(descriptor: pass) else { return nil }
            let isField = source === field
            var blur = BlurUniforms(step: step, sigma: sigma, radius: radius, mip: isField ? mip : 0,
                                    decodes: isField ? 1 : 0, transferMode: sample.space == .adobeRGB ? 1 : 0)
            encoder.setRenderPipelineState(blurPipeline)
            encoder.setFragmentBytes(&blur, length: MemoryLayout<BlurUniforms>.stride, index: Self.uniformsIndex)
            encoder.setFragmentTexture(source, index: 0)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            encoder.endEncoding()
        }
        return [near, broad]
    }

    func draw(
        _ state: FrameSurroundDrawState,
        textures: FrameSurroundTextureSet,
        to target: MTLTexture,
        on existingBuffer: MTLCommandBuffer? = nil
    ) -> MTLCommandBuffer? {
        guard let buffer = existingBuffer ?? queue.makeCommandBuffer() else { return nil }
        if existingBuffer == nil { buffer.label = "Frame surround composite" }

        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = target
        pass.colorAttachments[0].loadAction = .dontCare
        pass.colorAttachments[0].storeAction = .store

        guard let encoder = buffer.makeRenderCommandEncoder(descriptor: pass) else { return nil }
        var uniforms = Self.uniforms(for: state)
        encoder.setRenderPipelineState(textures.current?.blends == false ? glowPipeline : blendPipeline)
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<Uniforms>.size, index: Self.uniformsIndex)
        // A comparison never fades from one photograph to the next, so the two share a slot.
        for (slot, photo) in [textures.current, state.divider == nil ? textures.previous : textures.left].enumerated() {
            for index in 0..<3 {
                let texture = photo.flatMap { index < $0.textures.count ? $0.textures[index] : nil }
                encoder.setFragmentTexture(texture ?? blank, index: 3 * slot + index)
            }
        }
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        encoder.endEncoding()
        return buffer
    }

    private struct BlurUniforms {
        var step: SIMD2<Float>
        var sigma: Float
        var radius: Float
        var mip: Float
        var decodes: Float
        var transferMode: Float
    }

    struct Uniforms {
        var viewSize: SIMD2<Float>
        var workspaceSize: SIMD2<Float>
        var photoRect: SIMD4<Float>
        var prevPhotoRect: SIMD4<Float>
        var baseColor: SIMD4<Float>
        var intensity: Float
        var blend: Float
        var hasCurrent: Float
        var hasPrevious: Float
        var transferMode: Float
        var showsShadow: Float
        var divider: Float
        var pad: Float = 0
    }

    nonisolated static func uniforms(for state: FrameSurroundDrawState) -> Uniforms {
        func rectVec(_ r: CGRect?) -> SIMD4<Float> {
            guard let r, r.width > 0, r.height > 0 else { return .zero }
            return SIMD4(Float(r.minX), Float(r.minY), Float(r.width), Float(r.height))
        }
        let hex = state.palette.photoSurround
        let base = SIMD4<Float>(
            Float((hex >> 16) & 0xff) / 255,
            Float((hex >> 8) & 0xff) / 255,
            Float(hex & 0xff) / 255,
            state.palette.isDark ? 1 : 0
        )
        let wsWidth = state.workspaceSize.width > 0 ? state.workspaceSize.width : state.viewSize.width
        let wsHeight = state.workspaceSize.height > 0 ? state.workspaceSize.height : state.viewSize.height
        let hasValidPhoto = state.photoRect.map { $0.width > 0 && $0.height > 0 } ?? false
        let currRect = rectVec(state.photoRect)
        let prevRect = rectVec(state.previousPhotoRect ?? state.photoRect)
        return Uniforms(
            viewSize: SIMD2(Float(max(1, state.viewSize.width)), Float(max(1, state.viewSize.height))),
            workspaceSize: SIMD2(Float(max(1, wsWidth)), Float(max(1, wsHeight))),
            photoRect: currRect,
            prevPhotoRect: prevRect,
            baseColor: base,
            intensity: min(max(state.intensity, 0), 1),
            blend: min(max(state.blend, 0), 1),
            hasCurrent: (state.hasCurrent && hasValidPhoto) ? 1 : 0,
            hasPrevious: (state.hasPrevious && state.divider == nil && hasValidPhoto) ? 1 : 0,
            transferMode: state.outputSpace == .adobeRGB ? 1 : 0,
            showsShadow: state.showsShadow ? 1 : 0,
            divider: state.divider.map { Float(min(max($0, 0), 1)) } ?? -1
        )
    }

    nonisolated static let uniformsIndex = 0
    nonisolated static let vertexName = "frame_surround_vertex"
    nonisolated static let blendFragmentName = "frame_surround_blend_fragment"
    nonisolated static let glowFragmentName = "frame_surround_glow_fragment"
    nonisolated static let blurFragmentName = "frame_surround_blur_fragment"

    nonisolated static let source = """
    #include <metal_stdlib>
    using namespace metal;

    struct FrameSurroundVertex {
        float4 position [[position]];
        float2 uv;
    };

    struct FrameSurroundUniforms {
        float2 viewSize;
        float2 workspaceSize;
        float4 photoRect;
        float4 prevPhotoRect;
        float4 baseColor;
        float intensity;
        float blend;
        float hasCurrent;
        float hasPrevious;
        float transferMode;
        float showsShadow;
        float divider;
        float pad;
    };

    // Fullscreen triangle covering the render target; uv = (0,0) at top-left, (1,1) at bottom-right.
    vertex FrameSurroundVertex frame_surround_vertex(uint id [[vertex_id]]) {
        float2 corner = float2(float((id << 1) & 2), float(id & 2));
        FrameSurroundVertex out;
        out.position = float4(corner.x * 2.0 - 1.0, 1.0 - corner.y * 2.0, 0.0, 1.0);
        out.uv = corner;
        return out;
    }

    static inline float srgbToLinear(float c) {
        c = max(c, 0.0);
        return c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4);
    }

    static inline float3 srgbToLinear(float3 c) {
        return float3(srgbToLinear(c.x), srgbToLinear(c.y), srgbToLinear(c.z));
    }

    static inline float linearToSrgb(float c) {
        c = clamp(c, 0.0, 1.0);
        return c <= 0.0031308 ? c * 12.92 : 1.055 * pow(c, 1.0 / 2.4) - 0.055;
    }

    static inline float3 linearToSrgb(float3 c) {
        return float3(linearToSrgb(c.x), linearToSrgb(c.y), linearToSrgb(c.z));
    }

    static inline float3 decodeToLinear(float3 c, float transferMode) {
        return transferMode > 0.5 ? pow(max(c, float3(0.0)), float3(2.19921875)) : srgbToLinear(c);
    }

    static inline float3 encodeFromLinear(float3 c, float transferMode) {
        if (transferMode > 0.5) return pow(clamp(c, float3(0.0), float3(1.0)), float3(1.0 / 2.19921875));
        return linearToSrgb(c);
    }

    constant float3 lumaW = float3(0.2126, 0.7152, 0.0722);

    // A photograph as FrameSurroundSample keeps it. Every texture mirrors at its borders, which is what
    // continues the picture: a point just outside reads the pixel just inside.
    struct Photo {
        texture2d<float, access::sample> rows;
        texture2d<float, access::sample> columns;
        texture2d<float, access::sample> field;
    };

    // A cubic B-spline over one mip level in four bilinear taps. Plain bilinear shows the texels of a coarse level.
    static inline float3 sampleCubic(texture2d<float, access::sample> image, float2 uv, float mip) {
        constexpr sampler mirrored(filter::linear, mip_filter::nearest, address::mirrored_repeat);
        float2 size = max(floor(float2(image.get_width(), image.get_height()) * exp2(-mip)), 1.0);
        float2 texel = uv * size - 0.5;
        float2 base = floor(texel), f = texel - base, f2 = f * f, f3 = f2 * f;
        float2 w0 = (1.0 - 3.0 * f + 3.0 * f2 - f3) / 6.0;
        float2 w1 = (4.0 - 6.0 * f2 + 3.0 * f3) / 6.0;
        float2 w3 = f3 / 6.0;
        float2 near = w0 + w1, far = 1.0 - near;
        float2 a = (base - 0.5 + w1 / near) / size;
        float2 b = (base + 1.5 + w3 / far) / size;
        return near.y * (near.x * image.sample(mirrored, a, level(mip)).rgb
                         + far.x * image.sample(mirrored, float2(b.x, a.y), level(mip)).rgb)
             + far.y * (near.x * image.sample(mirrored, float2(a.x, b.y), level(mip)).rgb
                        + far.x * image.sample(mirrored, b, level(mip)).rgb);
    }

    // A round blur with a standard deviation of `sigma` texels, from none at all upward.
    static inline float3 sampleBlurred(texture2d<float, access::sample> image, float2 uv, float sigma) {
        constexpr sampler mirrored(filter::linear, mip_filter::nearest, address::mirrored_repeat);
        constexpr float cubicSigma = 0.645;
        float spread = sigma / cubicSigma;
        if (spread < 1.0) {
            return mix(image.sample(mirrored, uv, level(0.0)).rgb, sampleCubic(image, uv, 0.0), spread * spread);
        }
        float mip = min(log2(spread), float(image.get_num_mip_levels() - 1));
        float lower = floor(mip);
        float3 fine = sampleCubic(image, uv, lower);
        if (mip == lower) return fine;
        // Variances add, so weigh the two levels by the square of their size or the blur grows in steps.
        return mix(fine, sampleCubic(image, uv, lower + 1.0), (exp2(2.0 * (mip - lower)) - 1.0) / 3.0);
    }

    // The photograph carried past its edges by reflection and thrown out of focus by `sigma` points.
    // `margin` is the distance in from the nearer edge along each axis, negative outside the picture.
    static inline float3 continuedPhoto(Photo photo, float2 local, float2 size, float2 margin, float sigma) {
        float2 uv = local / size;
        float2 rimSize = float2(photo.rows.get_width(), photo.columns.get_height());
        float fieldSigma = sigma * float(photo.field.get_width()) / size.x;
        float inset = min(margin.x, margin.y);
        if (inset > 4.0) {
            // The photograph covers this part of the surround, so one coarse tap will do.
            constexpr sampler hidden(filter::linear, mip_filter::linear, address::clamp_to_edge);
            return photo.field.sample(hidden, uv, level(log2(max(2.0 * fieldSigma, 1.0)))).rgb;
        }

        bool beside = margin.x < margin.y;
        float kept = beside ? float(photo.columns.get_width()) : float(photo.rows.get_height());
        float depth = abs(inset) * rimSize.x / size.x / (0.5 * kept);
        // The small copy takes over once the blur hides its resolution, or where the rim runs out.
        float wide = max(smoothstep(0.6, 1.1, fieldSigma), smoothstep(0.55, 0.85, depth));
        if (float(photo.field.get_width()) == rimSize.x) wide = 1.0;

        float3 broad = wide > 0.0 ? sampleBlurred(photo.field, uv, fieldSigma) : float3(0.0);
        if (wide == 1.0) return broad;
        // Past the middle of the picture, count back from the far border over the part that was cut out.
        float2 rimUV = uv;
        float2 texel = uv * rimSize;
        if (beside) rimUV.x = uv.x < 0.5 ? texel.x / kept : 1.0 + (texel.x - rimSize.x) / kept;
        else rimUV.y = uv.y < 0.5 ? texel.y / kept : 1.0 + (texel.y - rimSize.y) / kept;
        float rimSigma = sigma * rimSize.x / size.x;
        float3 sharp = beside ? sampleBlurred(photo.columns, rimUV, rimSigma) : sampleBlurred(photo.rows, rimUV, rimSigma);
        return mix(sharp, broad, wide);
    }

    // How much of the light at `x` comes from left of the divider once the two pictures blur together by `sigma`.
    // The photograph mirrors at its borders, and the divider with it.
    static inline float shareLeft(float x, float divider, float width, float sigma) {
        float from = abs(x - 2.0 * width * round(x / (2.0 * width)));
        float3 z = float3(divider - from, -divider - from, 2.0 * width - divider - from) / max(sigma, 0.25);
        z = clamp(z, -5.0, 5.0);
        // Page's approximation of the normal distribution.
        float3 below = 0.5 + 0.5 * tanh(z * (0.7988 + 0.03528 * z * z));
        float share = below.x - below.y + 1.0 - below.z;
        return share < 0.002 ? 0.0 : share > 0.998 ? 1.0 : share;
    }

    // The color a photograph lends the workspace, held to the theme's own brightness and restraint.
    static inline float3 themed(
        float3 rgb, float distNorm, float2 p, float3 baseLin, constant FrameSurroundUniforms& u
    ) {
        bool isDark = u.baseColor.w > 0.5;
        // Theme-polarity luminance anchoring & chroma restraint in linear RGB.
        float baseY = dot(baseLin, lumaW);
        float yLin = dot(rgb, lumaW);

        float satFactor = isDark ? 0.72 : 0.48;
        float3 diff = (rgb - float3(yLin)) * satFactor;
        float chroma = length(diff);
        float maxChroma = isDark ? 0.14 : 0.11;
        if (chroma > maxChroma) {
            diff *= (maxChroma + (chroma - maxChroma) * 0.22) / chroma;
        }

        float yNorm = pow(clamp(yLin, 0.0, 1.0), 0.72);
        float targetY;
        if (isDark) {
            // Mid-luminance dark themes (e.g. Middle gray Dark at 0x777777, baseY ≈ 0.184) smoothly
            // transition toward the gentler relative range so bright frames never blow out near-white,
            // while true dark-gallery bases (baseY <= 0.06) keep the full dark curve unchanged.
            float midBlend = smoothstep(0.06, 0.16, baseY);
            float nearLift = 1.0 + mix(0.28, 0.10, midBlend) * (1.0 - smoothstep(0.0, 0.22, distNorm));
            float lowY = max(0.007, baseY * mix(0.62, 0.76, midBlend));
            float baseHighY = mix(baseY * 2.6 + 0.065, min(0.86, baseY * 1.24 + 0.06), midBlend);
            float highY = baseHighY * nearLift;
            targetY = mix(lowY, highY, yNorm);
        } else {
            float lowY = baseY * 0.76;
            float highY = min(0.86, baseY * 1.24 + 0.06);
            targetY = mix(lowY, highY, yNorm);
        }

        float chromaScale = isDark ? (0.48 + 0.64 * min(1.0, targetY / 0.06)) : 0.78;
        float3 ambient = max(float3(0.0), float3(targetY) + diff * chromaScale);

        // Gentle atmospheric falloff toward workspace perimeter; overscan clamps cleanly.
        float2 normWs = clamp(p / max(u.workspaceSize, float2(1.0)), float2(0.0), float2(1.0)) * 2.0 - 1.0;
        float edgeVignette = smoothstep(0.38, 1.40, length(float2(normWs.x * 0.9, normWs.y)));
        float distFalloff = smoothstep(0.0, 0.75, distNorm);
        float k = clamp(u.intensity * (1.0 - 0.30 * distFalloff - 0.18 * edgeVignette), 0.0, 1.0);

        return mix(baseLin, ambient, k);
    }

    static inline float3 surroundColor(
        float2 p, float4 rect, float diagonal, float3 baseLin, Photo photo, Photo left, constant FrameSurroundUniforms& u
    ) {
        bool isDark = u.baseColor.w > 0.5;
        float2 size = max(rect.zw, float2(1.0));
        float2 local = p - rect.xy;
        float2 margin = min(local, size - local);
        float distance = length(max(-margin, 0.0)) + max(min(margin.x, margin.y), 0.0);

        // Brightness falls away over the widest margin, so a photograph that nearly fills the workspace and one
        // with room on every side fade along the same curve.
        float2 room = max(rect.xy, u.workspaceSize - rect.xy - size);
        float span = max(24.0, max(room.x, room.y));
        // The first point stays sharp to meet the photograph exactly. Then focus goes quickly, however wide the
        // margin, or leaves and poles last long enough to read as a mirror image.
        float past = max(distance - 1.0, 0.0);
        float sigma = min(past * (0.18 + 0.25 * past / min(span, 80.0)), 0.12 * min(size.x, size.y));
        float share = u.divider < 0.0 ? 0.0 : shareLeft(local.x, u.divider * size.x, size.x, sigma);
        float3 rgb = share < 1.0 ? continuedPhoto(photo, local, size, margin, sigma) : float3(0.0);
        if (share > 0.0) rgb = mix(rgb, continuedPhoto(left, local, size, margin, sigma), share);
        // The texture unit decodes the sRGB curve. Adobe RGB has its own.
        if (u.transferMode > 0.5) rgb = decodeToLinear(linearToSrgb(rgb), u.transferMode);
        float3 ambient = themed(rgb, distance / diagonal, p, baseLin, u);

        // Mix in brightness as the eye judges it, or a bright edge holds its glow and then drops.
        float3 near = sqrt(max(rgb, 0.0)), far = sqrt(ambient);
        // A frame far from the theme's own brightness lets go sooner, so snow leaves a dark workspace dark.
        float gap = abs(sqrt(max(dot(rgb, lumaW), 0.0)) - sqrt(dot(ambient, lumaW)));
        float reach = 0.33 * span * mix(1.0, 0.45, smoothstep(0.30, 0.75, gap)) * saturate(0.4 + 0.88 * u.intensity);
        // (1 + t) exp(-t) leaves the photograph level and trails off without a visible end.
        float t = distance / reach;
        float edge = (1.0 + t) * exp(-t);
        float3 color = mix(far, near, edge);
        float shadow = u.showsShadow * (isDark ? 0.14 : 0.09) * 4.0 * edge * (1.0 - edge);
        return color * color * (1.0 - shadow);
    }

    static inline float4 finished(float3 color, float2 position, float transferMode) {
        // Interleaved Gradient Noise anti-banding dither (±0.5 LSB) before 8-bit quantization.
        float ign = fract(52.9829189 * fract(dot(floor(position), float2(0.06711056, 0.00583715)))) - 0.5;
        float3 encoded = encodeFromLinear(color, transferMode) + float3(ign / 255.0);
        return float4(clamp(encoded, float3(0.0), float3(1.0)), 1.0);
    }

    fragment float4 frame_surround_blend_fragment(
        FrameSurroundVertex in [[stage_in]],
        constant FrameSurroundUniforms& u [[buffer(\(uniformsIndex))]],
        array<texture2d<float, access::sample>, 3> current [[texture(0)]],
        array<texture2d<float, access::sample>, 3> previousOrLeft [[texture(3)]]
    ) {
        float3 baseLin = srgbToLinear(u.baseColor.rgb);

        if (u.hasCurrent < 0.5 || u.intensity <= 0.001) {
            return float4(encodeFromLinear(baseLin, u.transferMode), 1.0);
        }

        float2 p = in.uv * u.viewSize;
        float diagonal = max(length(u.workspaceSize), 1.0);

        Photo photo { current[0], current[1], current[2] };
        Photo other { previousOrLeft[0], previousOrLeft[1], previousOrLeft[2] };
        float3 color = surroundColor(p, u.photoRect, diagonal, baseLin, photo, other, u);
        if (u.hasPrevious > 0.5 && u.blend < 0.999) {
            float3 prior = surroundColor(p, u.prevPhotoRect, diagonal, baseLin, other, other, u);
            color = mix(prior, color, u.blend);
        }

        return finished(color, in.position.xy, u.transferMode);
    }

    struct FrameSurroundBlurUniforms {
        float2 step;
        float sigma;
        float radius;
        float mip;
        float decodes;
        float transferMode;
    };

    fragment float4 frame_surround_blur_fragment(
        FrameSurroundVertex in [[stage_in]],
        constant FrameSurroundBlurUniforms& u [[buffer(\(uniformsIndex))]],
        texture2d<float, access::sample> source [[texture(0)]]
    ) {
        constexpr sampler clamped(filter::linear, mip_filter::linear, address::clamp_to_edge);
        float3 sum = float3(0.0);
        float weights = 0.0;
        for (float k = -u.radius; k <= u.radius; k += 1.0) {
            float weight = exp(-0.5 * k * k / (u.sigma * u.sigma));
            float2 uv = clamp(in.uv + u.step * k, float2(0.0), float2(1.0));
            float3 rgb = source.sample(clamped, uv, level(u.mip)).rgb;
            if (u.decodes > 0.5) rgb = decodeToLinear(rgb, u.transferMode);
            sum += weight * rgb;
            weights += weight;
        }
        return float4(sum / weights, 1.0);
    }

    static inline float3 glowColor(
        float2 p, float4 rect, float diagonal, array<texture2d<float, access::sample>, 2> photo, thread float& distNorm
    ) {
        constexpr sampler clamped(filter::linear, address::clamp_to_edge);
        distNorm = length(p - clamp(p, rect.xy, rect.xy + rect.zw)) / diagonal;
        // Softly inset from photo border so corner vignetting doesn't bleed dark streaks.
        float2 uv = clamp((p - rect.xy) / max(rect.zw, float2(1.0)), float2(0.05), float2(0.95));
        float3 near = photo[0].sample(clamped, uv).rgb;
        // Pull broad sample gently toward centre as distance grows, preventing clamp stripes.
        float2 pulled = mix(uv, float2(0.5), smoothstep(0.0, 0.55, distNorm) * 0.35);
        return mix(near, photo[1].sample(clamped, pulled).rgb, smoothstep(0.02, 0.42, distNorm));
    }

    fragment float4 frame_surround_glow_fragment(
        FrameSurroundVertex in [[stage_in]],
        constant FrameSurroundUniforms& u [[buffer(\(uniformsIndex))]],
        array<texture2d<float, access::sample>, 2> current [[texture(0)]],
        array<texture2d<float, access::sample>, 2> previous [[texture(3)]]
    ) {
        float3 baseLin = srgbToLinear(u.baseColor.rgb);
        if (u.hasCurrent < 0.5 || u.intensity <= 0.001) {
            return float4(encodeFromLinear(baseLin, u.transferMode), 1.0);
        }

        float2 p = in.uv * u.viewSize;
        float diagonal = max(length(u.workspaceSize), 1.0);
        float distNorm;
        float3 rgb = glowColor(p, u.photoRect, diagonal, current, distNorm);
        if (u.hasPrevious > 0.5 && u.blend < 0.999) {
            float priorDist;
            float3 prior = glowColor(p, u.prevPhotoRect, diagonal, previous, priorDist);
            rgb = mix(prior, rgb, u.blend);
            distNorm = mix(priorDist, distNorm, u.blend);
        }
        return finished(themed(rgb, distNorm, p, baseLin, u), in.position.xy, u.transferMode);
    }
    """
}

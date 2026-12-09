import Metal

/// How a render holds the film's dye amounts between the Negative LUT pass and the print pass.
///
/// Every preview and every 8-bit develop holds them in half floats, which is all an 8-bit file can show. A 16-bit TIFF
/// holds them in 32-bit floats: dye amounts lie between 0 and 1, where a half float keeps 11 significant bits and its
/// exponent is wasted, so a shallow ramp printed through half-float dye amounts kept 97 to 375 distinct values over
/// 5,900 to 6,800 codes, steps of up to 105 codes (colour audit 2026-12-08, finding A3). The kernels that write and read
/// them in 32-bit floats are made from today's own text (`ShaderSource.floatDyeLibrary`), so the half-float kernels keep
/// their bytes and every preview and 8-bit develop its pixels.
public enum DyeStorage: Sendable, Hashable {
    case half
    case float32

    /// The density texture's format: `rgba16Float`, or `rgba32Float`, twice the bytes (16 a pixel).
    public var pixelFormat: MTLPixelFormat { self == .half ? .rgba16Float : .rgba32Float }

    /// The bytes a pixel of the density texture.
    public var bytesPerPixel: Int { self == .half ? 8 : 16 }

    /// What the render graph's version adds for a render that holds its dye amounts so (`RenderGraph.version`): nothing for
    /// half floats, so a develop made before keeps its version.
    public var versionSuffix: String { self == .half ? "" : "+float-dyes-1" }
}

/// A kernel text the 32-bit dye-amount kernels are made from no longer reads as the edits expect. It fails the first 16-bit
/// render, in every test that renders one, rather than develop a frame through half floats or through a kernel half edited.
public enum FloatDyeShaderError: Error, Equatable, CustomStringConvertible {
    case kernelMissing(String)
    case editDidNotApply(kernel: String, text: String, count: Int)
    /// An edit left a half-float store of the dye amounts in the kernel.
    case halfStoreLeft(kernel: String)

    public var description: String {
        switch self {
        case .kernelMissing(let name): return "The kernel \(name) is not in the shader source."
        case .editDidNotApply(let kernel, let text, let count):
            return "The kernel \(kernel) should have one \"\(text)\" and has \(count)."
        case .halfStoreLeft(let kernel): return "The 32-bit dye kernel \(kernel) still stores its dye amounts in half floats."
        }
    }
}

extension ShaderSource {
    /// The Negative LUT kernels, which write the dye amounts, with and without halation and the tone step.
    static let floatDyeNegativeKernels = ["apply_lut3d", "apply_lut3d_halation", "apply_lut3d_toned", "apply_lut3d_halation_toned"]
    /// The print kernels, which read them, with and without capture sharpening and the tone step.
    static let floatDyePrintKernels = ["apply_print_lut", "apply_print_lut_sharpened", "apply_print_lut_toned",
                                       "apply_print_lut_sharpened_toned"]
    /// The emulsion optics' two passes, which blur them in place through two strips (`EmulsionFilter`).
    static let floatDyeOpticalKernels = ["optical_horizontal", "optical_vertical"]

    /// `name` with the suffix a 32-bit dye-amount kernel has.
    static func floatDyeName(_ name: String) -> String { name + "_float_dyes" }

    /// The 32-bit dye-amount library's source: what today's kernels call, then the kernels that write, read and blur the dye amounts,
    /// each made from today's own text with its half-float stores of them taken out. The other passes on the dye amounts read and
    /// write them as floats already (`layer_develop`, `layer_balance`, `layer_restrict`, `cloud_print`), and take either texture.
    static func floatDyeLibrary() throws -> String {
        let shared = try [toneBase, lut3D, printTone].map(strippingKernels)
        var text = shared.joined(separator: "\n") + "\n"
        for name in floatDyeNegativeKernels { text += try floatDyeKernel(name, in: name.contains("toned") ? printTone : lut3D) }
        for name in floatDyePrintKernels { text += try floatDyeKernel(name, in: name.contains("toned") ? printTone : lut3D) }
        for name in floatDyeOpticalKernels { text += try floatDyeKernel(name, in: lut3D) }
        return text
    }

    /// The masked Negative LUT kernels (`localMaskKernels`) for a 16-bit render with masks: the masked library's shared text and
    /// evaluation, then each masked kernel made as `localMaskLibrary` makes it, with the same edits as the unmasked ones.
    static func floatDyeMaskLibrary() throws -> String {
        let shared = try [toneBase, lut3D, printTone].map(strippingKernels)
        var text = shared.joined(separator: "\n") + "\n" + localMaskEvaluation
        for name in floatDyeNegativeKernels {
            let masked = try localMaskKernel(name, in: name.contains("toned") ? printTone : lut3D)
            text += try floatDyeKernel(localMaskName(name), in: masked)
        }
        return text
    }

    /// `name`'s kernel from `source`, called `floatDyeName(name)`, with the edits its kind takes. Each edit must apply once.
    static func floatDyeKernel(_ name: String, in source: String) throws -> String {
        let opening = "kernel void \(name)("
        let source = source + "\n"   // the last kernel of a source has no line after it
        guard let start = source.range(of: opening), let end = source.range(of: "\n}\n", range: start.upperBound..<source.endIndex) else {
            throw FloatDyeShaderError.kernelMissing(name)
        }
        var kernel = String(source[start.lowerBound..<end.upperBound])
            .replacingOccurrences(of: opening, with: "kernel void \(floatDyeName(name))(")
        let base = name.replacingOccurrences(of: "_masked", with: "")
        for (old, new) in try floatDyeEdits(base, in: kernel) {
            let count = kernel.components(separatedBy: old).count - 1
            guard count == 1 else { throw FloatDyeShaderError.editDidNotApply(kernel: name, text: old, count: count) }
            kernel = kernel.replacingOccurrences(of: old, with: new)
        }
        // A store through `half3` or `half4(half3(` is the rounding these kernels exist to leave out.
        let left = floatDyeNegativeKernels.contains(base) ? ["half4(half3(", "texture2d<half, access::write>"]
            : floatDyePrintKernels.contains(base) ? ["texture2d<half, access::read> inTexture", "half4 pixel"]
            : ["half3("]
        guard !left.contains(where: kernel.contains) else { throw FloatDyeShaderError.halfStoreLeft(kernel: name) }
        return kernel + "\n"
    }

    /// The edits each kind of kernel takes, `base` its name without the mask's suffix.
    ///
    /// The Negative LUT kernels write the dye amounts, and with the tone step each pixel's local base in their alpha, through a
    /// float texture. The base is the half float the tone step has always taken (`print_tone_base`), stored as it is, so the print
    /// pass looks up the same offset. The print kernels read them as floats; their output stays half floats, as the frame they print
    /// over is. The optics' strips and their store keep the blurred amounts as they are summed, where today's round them to the nearest
    /// half float on purpose (a hardware store rounds toward zero).
    private static func floatDyeEdits(_ base: String, in kernel: String) throws -> [(String, String)] {
        if floatDyeNegativeKernels.contains(base) {
            let alpha = base.contains("toned") ? "localBase" : "pixel.a"
            var edits = [("texture2d<half, access::write> outTexture [[texture(1)]]", "texture2d<float, access::write> outTexture [[texture(1)]]"),
                         ("outTexture.write(half4(half3(rgb), \(alpha)), gid);", "outTexture.write(float4(rgb, float(\(alpha))), gid);")]
            if !base.contains("halation") {
                // The layer-log exposure a spatial render stores for the optics and the halo, in its storage scale.
                edits.append(("outTexture.write(half4(half3(encoded), \(alpha)), gid);", "outTexture.write(float4(encoded, float(\(alpha))), gid);"))
            }
            return edits
        }
        if floatDyePrintKernels.contains(base) {
            var edits = [("texture2d<half, access::read> inTexture [[texture(0)]]", "texture2d<float, access::read> inTexture [[texture(0)]]"),
                         ("half4 pixel = inTexture.read(gid);", "float4 pixel = inTexture.read(gid);")]
            if base.contains("toned") {
                // The base was stored from a half float, so it reads back as it was written.
                edits.append(("print_tone_amounts(pixel, toneTable, toneInfo)", "print_tone_amounts(half4(pixel), toneTable, toneInfo)"))
            } else {
                edits.append(("silver_storage(stored, params), pixel.a), gid);", "silver_storage(stored, params), half(pixel.a)), gid);"))
            }
            return edits
        }
        switch base {
        case "optical_horizontal":
            return [("threadgroup half4 *tgRow [[threadgroup(0)]],", "threadgroup float4 *tgRow [[threadgroup(0)]],"),
                    ("tgRow[tid.x] = half4(input.read(uint2(sx, y)));", "tgRow[tid.x] = input.read(uint2(sx, y));"),
                    ("tgRow[gx] = half4(input.read(uint2(sx, y)));", "tgRow[gx] = input.read(uint2(sx, y));"),
                    ("small.write(float4(half4(half3(a),1.h)),at); large.write(float4(half4(half3(b),1.h)),at);",
                     "small.write(float4(a,1.f),at); large.write(float4(b,1.f),at);")]
        case "optical_vertical":
            return [("threadgroup half4 *tg [[threadgroup(0)]],", "threadgroup float4 *tg [[threadgroup(0)]],"),
                    ("inX ? half4(small.read(uint2(x, sy))) : half4(0.h);", "inX ? small.read(uint2(x, sy)) : float4(0.f);"),
                    ("inX ? half4(large.read(uint2(x, sy))) : half4(0.h);", "inX ? large.read(uint2(x, sy)) : float4(0.f);"),
                    ("surface.write(float4(half4(half3(v),half(orig.a))),at);", "surface.write(float4(v,orig.a),at);")]
        default:
            throw FloatDyeShaderError.kernelMissing(base)
        }
    }
}

/// The 32-bit dye-amount kernels' pipelines, compiled in a library of their own the first time a 16-bit render asks
/// (`GPU.floatDyePipelines()`), so `shaderLibrary()`'s source does not change and a preview or an 8-bit develop compiles and
/// binds nothing of them.
struct FloatDyePipelines {
    let negative: MTLComputePipelineState
    let negativeHalation: MTLComputePipelineState
    let negativeToned: MTLComputePipelineState
    let negativeTonedHalation: MTLComputePipelineState
    let print: MTLComputePipelineState
    let printSharpened: MTLComputePipelineState
    let printToned: MTLComputePipelineState
    let printTonedSharpened: MTLComputePipelineState
    let opticalHorizontal, opticalVertical: MTLComputePipelineState

    init(device: MTLDevice) throws {
        let library = try device.makeLibrary(source: try ShaderSource.floatDyeLibrary(), options: nil)
        func pipeline(_ name: String) throws -> MTLComputePipelineState {
            let name = ShaderSource.floatDyeName(name)
            guard let function = library.makeFunction(name: name) else { throw GPUError.shaderFunctionMissing(name) }
            return try device.makeComputePipelineState(function: function)
        }
        negative = try pipeline("apply_lut3d")
        negativeHalation = try pipeline("apply_lut3d_halation")
        negativeToned = try pipeline("apply_lut3d_toned")
        negativeTonedHalation = try pipeline("apply_lut3d_halation_toned")
        print = try pipeline("apply_print_lut")
        printSharpened = try pipeline("apply_print_lut_sharpened")
        printToned = try pipeline("apply_print_lut_toned")
        printTonedSharpened = try pipeline("apply_print_lut_sharpened_toned")
        opticalHorizontal = try pipeline("optical_horizontal")
        opticalVertical = try pipeline("optical_vertical")
    }

    func negative(halation: Bool, toned: Bool) -> MTLComputePipelineState {
        toned ? (halation ? negativeTonedHalation : negativeToned) : (halation ? negativeHalation : negative)
    }
}

/// The masked Negative LUT kernels' 32-bit dye-amount pipelines, compiled the first time a 16-bit render has masks
/// (`GPU.floatDyeMaskPipelines()`). They bind what `LocalMaskPipelines`' do.
struct FloatDyeMaskPipelines {
    let negative: MTLComputePipelineState
    let negativeHalation: MTLComputePipelineState
    let negativeToned: MTLComputePipelineState
    let negativeHalationToned: MTLComputePipelineState

    init(device: MTLDevice) throws {
        let library = try device.makeLibrary(source: try ShaderSource.floatDyeMaskLibrary(), options: nil)
        func pipeline(_ name: String) throws -> MTLComputePipelineState {
            let name = ShaderSource.floatDyeName(ShaderSource.localMaskName(name))
            guard let function = library.makeFunction(name: name) else { throw GPUError.shaderFunctionMissing(name) }
            return try device.makeComputePipelineState(function: function)
        }
        negative = try pipeline("apply_lut3d")
        negativeHalation = try pipeline("apply_lut3d_halation")
        negativeToned = try pipeline("apply_lut3d_toned")
        negativeHalationToned = try pipeline("apply_lut3d_halation_toned")
    }

    func negative(halation: Bool, toned: Bool) -> MTLComputePipelineState {
        toned ? (halation ? negativeHalationToned : negativeToned) : (halation ? negativeHalation : negative)
    }
}

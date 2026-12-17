import Metal

public enum DyeStorage: Sendable, Hashable {
    case half
    case float32

    public var pixelFormat: MTLPixelFormat { self == .half ? .rgba16Float : .rgba32Float }

    public var bytesPerPixel: Int { self == .half ? 8 : 16 }

    public var versionSuffix: String { self == .half ? "" : "+float-dyes-1" }
}

public enum FloatDyeShaderError: Error, Equatable, CustomStringConvertible {
    case kernelMissing(String)
    case editDidNotApply(kernel: String, text: String, count: Int)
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
    static let floatDyeNegativeKernels = ["apply_lut3d", "apply_lut3d_halation", "apply_lut3d_toned", "apply_lut3d_halation_toned"]
    static let floatDyePrintKernels = ["apply_print_lut", "apply_print_lut_sharpened", "apply_print_lut_toned",
                                       "apply_print_lut_sharpened_toned"]
    static let floatDyeOpticalKernels = ["optical_horizontal", "optical_vertical", "optical_horizontal_tile", "optical_vertical_tile"]

    static func floatDyeName(_ name: String) -> String { name + "_float_dyes" }

    static func floatDyeLibrary() throws -> String {
        let shared = try [toneBase, lut3D, printTone].map(strippingKernels)
        var text = shared.joined(separator: "\n") + "\n"
        for name in floatDyeNegativeKernels { text += try floatDyeKernel(name, in: name.contains("toned") ? printTone : lut3D) }
        for name in floatDyePrintKernels { text += try floatDyeKernel(name, in: name.contains("toned") ? printTone : lut3D) }
        for name in floatDyeOpticalKernels { text += try floatDyeKernel(name, in: lut3D) }
        return text
    }

    static func floatDyeMaskLibrary() throws -> String {
        let shared = try [toneBase, lut3D, printTone].map(strippingKernels)
        var text = shared.joined(separator: "\n") + "\n" + localMaskEvaluation
        for name in floatDyeNegativeKernels {
            let masked = try localMaskKernel(name, in: name.contains("toned") ? printTone : lut3D)
            text += try floatDyeKernel(localMaskName(name), in: masked)
        }
        return text
    }

    static func floatDyeKernel(_ name: String, in source: String) throws -> String {
        let opening = "kernel void \(name)("
        let source = source + "\n"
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
        let left = floatDyeNegativeKernels.contains(base) ? ["half4(half3(", "texture2d<half, access::write>"]
            : floatDyePrintKernels.contains(base) ? ["texture2d<half, access::read> inTexture", "half4 pixel"]
            : ["half3("]
        guard !left.contains(where: kernel.contains) else { throw FloatDyeShaderError.halfStoreLeft(kernel: name) }
        return kernel + "\n"
    }

    /// The optics' strips and their store keep the blurred amounts as they are summed, where today's round them to the nearest
    /// half float on purpose (a hardware store rounds toward zero).
    private static func floatDyeEdits(_ base: String, in kernel: String) throws -> [(String, String)] {
        if floatDyeNegativeKernels.contains(base) {
            let alpha = base.contains("toned") ? "localBase" : "pixel.a"
            var edits = [("texture2d<half, access::write> outTexture [[texture(1)]]", "texture2d<float, access::write> outTexture [[texture(1)]]"),
                         ("outTexture.write(half4(half3(rgb), \(alpha)), gid);", "outTexture.write(float4(rgb, float(\(alpha))), gid);")]
            if !base.contains("halation") {
                edits.append(("outTexture.write(half4(half3(encoded), \(alpha)), gid);", "outTexture.write(float4(encoded, float(\(alpha))), gid);"))
            }
            return edits
        }
        if floatDyePrintKernels.contains(base) {
            var edits = [("texture2d<half, access::read> inTexture [[texture(0)]]", "texture2d<float, access::read> inTexture [[texture(0)]]"),
                         ("half4 pixel = inTexture.read(gid);", "float4 pixel = inTexture.read(gid);")]
            if base.contains("toned") {
                edits.append(("print_tone_amounts(pixel, toneTable, toneInfo)", "print_tone_amounts(half4(pixel), toneTable, toneInfo)"))
            } else {
                edits.append(("silver_storage(stored, params), pixel.a), gid);", "silver_storage(stored, params), half(pixel.a)), gid);"))
            }
            return edits
        }
        switch base {
        case "optical_horizontal", "optical_horizontal_tile":
            return [("small.write(float4(half4(half3(a),1.h)),at); large.write(float4(half4(half3(b),1.h)),at);",
                     "small.write(float4(a,1.f),at); large.write(float4(b,1.f),at);")]
        case "optical_vertical", "optical_vertical_tile":
            return [("surface.write(float4(half4(half3(v),half(orig.a))),at);", "surface.write(float4(v,orig.a),at);")]
        default:
            throw FloatDyeShaderError.kernelMissing(base)
        }
    }
}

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
    let opticalHorizontalTile, opticalVerticalTile: MTLComputePipelineState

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
        opticalHorizontalTile = try pipeline("optical_horizontal_tile")
        opticalVerticalTile = try pipeline("optical_vertical_tile")
    }

    func negative(halation: Bool, toned: Bool) -> MTLComputePipelineState {
        toned ? (halation ? negativeTonedHalation : negativeToned) : (halation ? negativeHalation : negative)
    }
}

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

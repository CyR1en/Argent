import Metal

/// The film passes' compute pipelines, which no stock changes: a `GPU` makes them once (`GPU.filmPipelines()`) and every
/// `LUTPass`, `PrintPass`, `HalationField` and `ToneBaseField` on it shares them, so preparing each stock's renderer builds
/// only its LUTs and grain.
struct FilmPipelines {
    let negative: MTLComputePipelineState
    let negativeHalation: MTLComputePipelineState
    let negativeToned: MTLComputePipelineState
    let negativeTonedHalation: MTLComputePipelineState
    let print: MTLComputePipelineState
    let printSharpened: MTLComputePipelineState
    let printToned: MTLComputePipelineState
    let printTonedSharpened: MTLComputePipelineState
    let halationSource: MTLComputePipelineState
    let halationMix: MTLComputePipelineState
    let opticalPaper: MTLComputePipelineState
    let cloudHorizontal, cloudPrint: MTLComputePipelineState
    let cloudPrintNative, cloudPrintReduced: MTLComputePipelineState
    let cloudStripH, cloudStripV, cloudStripPrintNative, cloudStripPrintReduced: MTLComputePipelineState
    let cloudGammaLUT: MTLTexture
    let opticalHorizontal, opticalVertical: MTLComputePipelineState
    let restrictLayer, restrictLayerTile, scatterLayer, scatterLayerX, scatterLayerY, accumulateLayer, developLayer, developLayerHalf: MTLComputePipelineState
    let toneBase: ToneBaseField.Kernels
    let toneBaseMap: MTLComputePipelineState

    init(library: MTLLibrary, device: MTLDevice, queue: MTLCommandQueue) throws {
        func pipeline(_ name: String) throws -> MTLComputePipelineState {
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
        halationSource = try pipeline("halation_source")
        halationMix = try pipeline("halation_mix")
        opticalPaper = try pipeline("optical_paper")
        cloudHorizontal = try pipeline("cloud_horizontal")
        cloudPrint = try pipeline("cloud_print")
        cloudPrintNative = try pipeline("cloud_print_native")
        cloudPrintReduced = try pipeline("cloud_print_reduced")
        cloudStripH = try pipeline("cloud_strip_h")
        cloudStripV = try pipeline("cloud_strip_v")
        cloudStripPrintNative = try pipeline("cloud_strip_print_native")
        cloudStripPrintReduced = try pipeline("cloud_strip_print_reduced")
        let gammaPipe = try pipeline("cloud_gamma_lut")
        let gammaFormat: MTLPixelFormat = device.supports32BitFloatFiltering ? .r32Float : .r16Float
        let gammaTex = try GPU.makeTexture(device: device, width: 256, height: 128,
                                           usage: [.shaderRead, .shaderWrite], pixelFormat: gammaFormat)
        guard let cb = queue.makeCommandBuffer(), let enc = cb.makeComputeCommandEncoder() else { throw GPUError.noCommandQueue }
        enc.setComputePipelineState(gammaPipe)
        enc.setTexture(gammaTex, index: 0)
        enc.dispatchPixels(gammaPipe, width: 256, height: 128)
        enc.endEncoding()
        cb.commit()
        cb.waitUntilCompleted()
        if let error = cb.error { throw error }
        cloudGammaLUT = gammaTex
        opticalHorizontal = try pipeline("optical_horizontal")
        opticalVertical = try pipeline("optical_vertical")
        restrictLayer = try pipeline("layer_restrict")
        restrictLayerTile = try pipeline("layer_restrict_tile")
        scatterLayer = try pipeline("layer_scatter")
        scatterLayerX = try pipeline("layer_scatter_x")
        scatterLayerY = try pipeline("layer_scatter_y")
        accumulateLayer = try pipeline("layer_accumulate")
        developLayer = try pipeline("layer_develop")
        developLayerHalf = try pipeline("layer_develop_half")
        toneBase = try ToneBaseField.Kernels(library: library, device: device)
        toneBaseMap = try pipeline("tone_base_map")
    }
}

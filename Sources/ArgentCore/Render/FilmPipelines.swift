import Foundation
import Metal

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
    let cloudPrintNative, cloudPrintOutputTile, cloudPrintFineReduce: MTLComputePipelineState
    let cloudPrintOutputTileNarrow, cloudPrintFineReduceNarrow: MTLComputePipelineState
    let cloudStrips: CloudStripPipelines
    let cloudGammaLUT: MTLTexture
    let opticalHorizontal, opticalVertical: MTLComputePipelineState
    let opticalHorizontalTile, opticalVerticalTile: MTLComputePipelineState
    let restrictLayer, restrictLayerTile, scatterLayer, accumulateLayer, developLayer: MTLComputePipelineState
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
        cloudPrintOutputTile = try pipeline("cloud_print_output_tile")
        cloudPrintFineReduce = try pipeline("cloud_print_fine_reduce")
        cloudPrintOutputTileNarrow = try pipeline("cloud_print_output_tile_narrow")
        cloudPrintFineReduceNarrow = try pipeline("cloud_print_fine_reduce_narrow")
        cloudStrips = CloudStripPipelines(device: device)
        let gammaPipe = try pipeline("cloud_gamma_lut")
        let gammaTex = try GPU.makeTexture(device: device, width: 256, height: 128,
                                           usage: [.shaderRead, .shaderWrite], pixelFormat: .r32Float)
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
        opticalHorizontalTile = try pipeline("optical_horizontal_tile")
        opticalVerticalTile = try pipeline("optical_vertical_tile")
        restrictLayer = try pipeline("layer_restrict")
        restrictLayerTile = try pipeline("layer_restrict_tile")
        scatterLayer = try pipeline("layer_scatter")
        accumulateLayer = try pipeline("layer_accumulate")
        developLayer = try pipeline("layer_develop")
        toneBase = try ToneBaseField.Kernels(library: library, device: device)
        toneBaseMap = try pipeline("tone_base_map")
    }
}

final class CloudStripPipelines: @unchecked Sendable {
    struct Kernels {
        let horizontal, vertical: MTLComputePipelineState
        let native, outputTile, fineReduce: MTLComputePipelineState
    }

    private let device: MTLDevice
    private let lock = NSLock()
    private var made: Kernels?
    private var started = false
    private var failure: (any Error)?
    private let compileLock = NSLock()

    init(device: MTLDevice) { self.device = device }

    func kernelsIfCompiled() -> Kernels? {
        if let made = lock.withLock({ made }) { return made }
        startCompile(qos: .utility)
        return nil
    }

    func startCompile(qos: DispatchQoS.QoSClass) {
        let start: Bool = lock.withLock {
            defer { started = true }
            return made == nil && !started
        }
        if start { DispatchQueue.global(qos: qos).async { [self] in _ = try? kernels() } }
    }

    func kernels() throws -> Kernels {
        if let made = lock.withLock({ made }) { return made }
        return try compileLock.withLock {
            let (found, failed) = lock.withLock { (made, failure) }
            if let found { return found }
            if let failed { throw failed }
            do {
                let library = try device.makeLibrary(source: ShaderSource.cloudStripLibrary(), options: nil)
                func pipeline(_ name: String) throws -> MTLComputePipelineState {
                    guard let function = library.makeFunction(name: name) else { throw GPUError.shaderFunctionMissing(name) }
                    return try device.makeComputePipelineState(function: function)
                }
                let kernels = Kernels(horizontal: try pipeline("cloud_strip_horizontal"), vertical: try pipeline("cloud_strip_vertical"),
                                      native: try pipeline("cloud_strip_print_native"),
                                      outputTile: try pipeline("cloud_strip_print_output_tile"),
                                      fineReduce: try pipeline("cloud_strip_print_fine_reduce"))
                lock.withLock { made = kernels }
                return kernels
            } catch {
                lock.withLock { failure = error }
                throw error
            }
        }
    }
}

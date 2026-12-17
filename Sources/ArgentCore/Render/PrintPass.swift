import Metal
import os
import Foundation

struct ToneCurveParameters {
    var startSlope = SIMD4<Float>(repeating: 1)
    var endSlope = SIMD4<Float>(repeating: 1)
    var activeMask: UInt32 = 0
    var tableSize: UInt32 = UInt32(CompiledChannelCurve.sampleCount)
    var finiteOutput: UInt32 = 0
}

public struct PrintParams: Sendable {
    public var offsetR: Float
    public var offsetG: Float
    public var offsetB: Float
    public var lutSize: UInt32
    public var grainScale: Float = 0
    public var grainAX: UInt32 = 0
    public var grainAY: UInt32 = 0
    public var grainBX: UInt32 = 0
    public var grainBY: UInt32 = 0
    public var sigmaCount: UInt32 = 1
    public var sharpenAmount: Float = 0
    public var sharpenThreshold: Float = 0
    public var sharpenRadius: UInt32 = 0
    public var lumaR: Float = 0
    public var lumaG: Float = 0
    public var lumaB: Float = 0
    public var scalingAmount: Float = 0
    public var scalingRadius: UInt32 = 0
    var silverContrast: Float = 0
    var monochromeGrain: UInt32 = 0
    var domainMin: SIMD4<Float> = .zero
    var domainMax = SIMD4<Float>(repeating: 1)

    public init(offset: SIMD3<Float>, lutSize: Int) {
        offsetR = offset.x
        offsetG = offset.y
        offsetB = offset.z
        self.lutSize = UInt32(lutSize)
    }
}

public struct GrainInputs {
    public let tileA: MTLTexture
    public let tileB: MTLTexture
    public let sigmas: MTLTexture
}

public final class PrintPass {
    let pipeline: MTLComputePipelineState
    let sharpenedPipeline: MTLComputePipelineState
    let tonedPipeline: MTLComputePipelineState
    let tonedSharpenedPipeline: MTLComputePipelineState
    private let placeholder: MTLTexture
    private let device: MTLDevice
    private let gpu: GPU
    private let curveLock = NSLock()
    private var curveCache: (curves: ToneCurves, texture: MTLTexture, parameters: ToneCurveParameters)?
    static let sharpenTile = 16
    public let canSharpen: Bool
    private let canSharpenToned: Bool
    private static let log = Logger(subsystem: "camera.argent.Argent", category: "render")

    public init(gpu: GPU) throws {
        device = gpu.device
        self.gpu = gpu
        placeholder = try gpu.makeTexture(width: 1, height: 1, usage: .shaderRead)
        let pipelines = try gpu.filmPipelines()
        self.pipeline = pipelines.print
        self.sharpenedPipeline = pipelines.printSharpened
        self.tonedPipeline = pipelines.printToned
        self.tonedSharpenedPipeline = pipelines.printTonedSharpened
        canSharpen = sharpenedPipeline.maxTotalThreadsPerThreadgroup >= Self.sharpenTile * Self.sharpenTile
        canSharpenToned = tonedSharpenedPipeline.maxTotalThreadsPerThreadgroup >= Self.sharpenTile * Self.sharpenTile
        if !canSharpen {
            Self.log.error("capture sharpening off: this GPU allows \(self.sharpenedPipeline.maxTotalThreadsPerThreadgroup) threads per group, it needs \(Self.sharpenTile * Self.sharpenTile)")
        }
    }

    func encode(input: MTLTexture, output: MTLTexture, lut: MTLTexture, params: PrintParams,
                grain: GrainInputs? = nil, sharpening: [Float]? = nil,
                manual: ManualRenderSettings = .identity, toneTable: [SIMD4<Float>]? = nil,
                presence: PresencePrintParameters = .bypass, into commandBuffer: MTLCommandBuffer) throws {
        var refinements = try manual.parameters
        var presenceBlock = presence
        let curves = try curveInputs(manual.adjustments.curves)
        var curveParameters = curves.parameters
        let floats = input.pixelFormat == DyeStorage.float32.pixelFormat ? try gpu.floatDyePipelines() : nil
        guard let encoder = commandBuffer.makeComputeCommandEncoder() else { throw GPUError.noEncoder }
        let radii = (Int(params.sharpenRadius), Int(params.scalingRadius))
        if let sharpening {
            precondition(max(radii.0, radii.1) <= CaptureSharpening.maxRadius
                         && sharpening.count == 2 * radii.0 + 2 * radii.1 + 2,
                         "sharpening kernels do not match their radii")
        }
        let sharpened = floats.map { toneTable == nil ? $0.printSharpened : $0.printTonedSharpened }
            ?? (toneTable == nil ? sharpenedPipeline : tonedSharpenedPipeline)
        let canSharpenThis = floats == nil ? (toneTable == nil ? canSharpen : canSharpenToned)
            : sharpened.maxTotalThreadsPerThreadgroup >= Self.sharpenTile * Self.sharpenTile
        let kernel = canSharpenThis ? sharpening : nil
        let plain = floats.map { toneTable == nil ? $0.print : $0.printToned } ?? (toneTable == nil ? pipeline : tonedPipeline)
        encoder.setComputePipelineState(kernel == nil ? plain : sharpened)
        if let toneTable {
            var info = PrintToneTableInfo()
            toneTable.withUnsafeBytes { encoder.setBytes($0.baseAddress!, length: $0.count, index: 4) }
            encoder.setBytes(&info, length: MemoryLayout<PrintToneTableInfo>.stride, index: 5)
        }
        encoder.setTexture(input, index: 0)
        encoder.setTexture(output, index: 1)
        encoder.setTexture(lut, index: 2)
        encoder.setTexture(grain?.tileA ?? placeholder, index: 3)
        encoder.setTexture(grain?.tileB ?? placeholder, index: 4)
        encoder.setTexture(grain?.sigmas ?? placeholder, index: 5)
        encoder.setTexture(curves.texture, index: 6)
        var p = params
        encoder.setBytes(&p, length: MemoryLayout<PrintParams>.stride, index: 0)
        encoder.setBytes(&refinements, length: MemoryLayout<ManualCurveParameters>.stride, index: 2)
        encoder.setBytes(&curveParameters, length: MemoryLayout<ToneCurveParameters>.stride, index: 3)
        encoder.setBytes(&presenceBlock, length: MemoryLayout<PresencePrintParameters>.stride, index: PresencePrintParameters.bufferIndex)
        if let kernel {
            encoder.setBytes(kernel, length: kernel.count * MemoryLayout<Float>.stride, index: 1)
            let tile = Self.sharpenTile
            encoder.dispatchThreadgroups(MTLSize(width: (input.width + tile - 1) / tile, height: (input.height + tile - 1) / tile, depth: 1),
                                         threadsPerThreadgroup: MTLSize(width: tile, height: tile, depth: 1))
        } else {
            encoder.dispatchPixels(plain, width: input.width, height: input.height)
        }
        encoder.endEncoding()
    }

    private func curveInputs(_ curves: ToneCurves) throws -> (texture: MTLTexture, parameters: ToneCurveParameters) {
        guard curves.hasEffect else { return (placeholder, ToneCurveParameters()) }
        curveLock.lock(); defer { curveLock.unlock() }
        if let cached = curveCache, cached.curves == curves { return (cached.texture, cached.parameters) }
        let compiled = try curves.compiled()
        let count = compiled.channels[0].samples.count
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba32Float, width: count,
                                                                 height: 1, mipmapped: false)
        descriptor.storageMode = .shared; descriptor.usage = .shaderRead
        guard let texture = device.makeTexture(descriptor: descriptor) else { throw GPUError.textureAllocation }
        var values = [SIMD4<Float>](); values.reserveCapacity(count)
        for i in 0..<count {
            values.append(SIMD4(compiled.channels[0].samples[i], compiled.channels[1].samples[i],
                                compiled.channels[2].samples[i], compiled.channels[3].samples[i]))
        }
        values.withUnsafeBytes {
            texture.replace(region: MTLRegionMake2D(0, 0, count, 1), mipmapLevel: 0, withBytes: $0.baseAddress!,
                            bytesPerRow: count * MemoryLayout<SIMD4<Float>>.stride)
        }
        var parameters = ToneCurveParameters()
        parameters.tableSize = UInt32(count)
        parameters.finiteOutput = curves.version == "2026-10-09-curves-2" ? 1 : 0
        for i in 0..<4 {
            parameters.startSlope[i] = compiled.channels[i].startSlope
            parameters.endSlope[i] = compiled.channels[i].endSlope
            if compiled.channels[i].active { parameters.activeMask |= 1 << UInt32(i) }
        }
        curveCache = (curves, texture, parameters)
        return (texture, parameters)
    }
}

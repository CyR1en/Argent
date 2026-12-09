import Foundation
import Metal
import simd

/// Crop, quarter turns, flips, straighten and warp in one resample of the film model's display-linear output
/// (`ResolvedGeometry`). After the film model, so grain, halation and sharpening are made at the frame's own pitch and a crop
/// changes no tone.
public final class GeometryStage {
    /// Bumped whenever the stage changes a develop's pixels with no change to the settings (`RenderGraph.version`).
    public static let version = "2026-12-05-1"
    /// `LensStage`'s: at or below 41/9 the negative Catmull-Rom weights cannot make positive taps negative.
    static let limiterRatio: Float = LensStage.limiterRatio
    /// Above this many source texels per output texel, a pixel takes four samples.
    static let supersampleThreshold: Float = 1.5
    var bandRows = 512

    private static let pipelineLock = NSLock()
    nonisolated(unsafe) private static var pipelinesByDevice: [ObjectIdentifier: (copy: MTLComputePipelineState, warp: MTLComputePipelineState)] = [:]
    nonisolated(unsafe) private static var compiledLibraries = 0

    static var pipelineCompileCount: Int { pipelineLock.withLock { compiledLibraries } }

    private struct CopyParameters {
        var m00: Int32, m01: Int32, m10: Int32, m11: Int32, ox: Int32, oy: Int32
        var firstRow: UInt32, pad: UInt32 = 0
    }

    private struct WarpParameters {
        var row0: SIMD4<Float>, row1: SIMD4<Float>, row2: SIMD4<Float>
        var limit: Float, threshold: Float
        var firstRow: UInt32, clampEdge: UInt32 = 0
        var samples: UInt32 = 0
    }

    /// How many samples every output texel of an affine map takes, 1 or 4, when its one Jacobian is clear of `threshold` by more
    /// than any rounding of the kernel's own measure of it; 0, each texel measures its own, for a perspective map or one near it.
    static func uniformSamples(_ m: simd_float3x3, threshold: Float) -> UInt32 {
        guard m[0][2] == 0, m[1][2] == 0, m[2][2] == 1 else { return 0 }
        let a = Double(m[0][0]), b = Double(m[1][0]), c = Double(m[0][1]), d = Double(m[1][1])
        let largest = 0.5 * ((a + d) * (a + d) + (c - b) * (c - b)).squareRoot() + 0.5 * ((a - d) * (a - d) + (c + b) * (c + b)).squareRoot()
        if largest < Double(threshold) * 0.999 { return 1 }
        if largest > Double(threshold) * 1.001 { return 4 }
        return 0
    }

    private let gpu: GPU
    private let copyPipeline: MTLComputePipelineState
    private let warpPipeline: MTLComputePipelineState

    public init(gpu: GPU) throws {
        let device = gpu.device
        let key = ObjectIdentifier(device)
        let pipelines = try Self.pipelineLock.withLock {
            if let cached = Self.pipelinesByDevice[key] { return cached }
            let library = try device.makeLibrary(source: ShaderSource.geometryStage, options: nil)
            Self.compiledLibraries += 1
            func pipeline(_ name: String) throws -> MTLComputePipelineState {
                guard let function = library.makeFunction(name: name) else { throw GPUError.shaderFunctionMissing(name) }
                return try device.makeComputePipelineState(function: function)
            }
            let made = (copy: try pipeline("geometry_copy"), warp: try pipeline("geometry_warp"))
            Self.pipelinesByDevice[key] = made
            return made
        }
        copyPipeline = pipelines.copy
        warpPipeline = pipelines.warp
        self.gpu = gpu
    }

    /// `input` cut, turned and warped as `resolved` says, in a new texture of the output's size; `input` itself, untouched, when
    /// `resolved` is the identity. The caller lets `input` go once this returns.
    public func apply(_ input: PooledTexture, resolved: ResolvedGeometry) throws -> PooledTexture {
        guard input.width == resolved.sourceWidth, input.height == resolved.sourceHeight else {
            throw ManualDevelopmentError.invalidGeometry("The geometry was resolved for another frame size.")
        }
        if resolved.isIdentity { return input }
        guard input.texture.pixelFormat == .rgba16Float else {
            throw NSError(domain: "GeometryStage", code: 1, userInfo: [NSLocalizedDescriptionKey: "GeometryStage requires rgba16Float."])
        }
        let output = try gpu.texturePool.acquire(width: resolved.outputWidth, height: resolved.outputHeight)
        guard let commandBuffer = gpu.queue.makeCommandBuffer() else { throw GPUError.noCommandQueue }
        // The bands write rows of their own, so they may run at once.
        guard let encoder = commandBuffer.makeComputeCommandEncoder(dispatchType: .concurrent) else { throw GPUError.noEncoder }
        encoder.setTexture(input.texture, index: 0)
        encoder.setTexture(output.texture, index: 1)
        let height = resolved.outputHeight, width = resolved.outputWidth
        if let map = resolved.pixelMap {
            encoder.setComputePipelineState(copyPipeline)
            var parameters = CopyParameters(m00: map.m00, m01: map.m01, m10: map.m10, m11: map.m11, ox: map.ox, oy: map.oy, firstRow: 0)
            for first in stride(from: 0, to: height, by: bandRows) {
                parameters.firstRow = UInt32(first)
                encoder.setBytes(&parameters, length: MemoryLayout<CopyParameters>.stride, index: 0)
                encoder.dispatchThreads(MTLSize(width: width, height: min(bandRows, height - first), depth: 1),
                                        threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1))
            }
        } else {
            encoder.setComputePipelineState(warpPipeline)
            let m = resolved.inverseHomography
            func row(_ r: Int) -> SIMD4<Float> { SIMD4(m[0][r], m[1][r], m[2][r], 0) }
            var parameters = WarpParameters(row0: row(0), row1: row(1), row2: row(2),
                                            limit: (Self.limiterRatio - 1) / (Self.limiterRatio + 1),
                                            threshold: Self.supersampleThreshold, firstRow: 0,
                                            clampEdge: resolved.clampEdgeCoverage ? 1 : 0,
                                            samples: Self.uniformSamples(m, threshold: Self.supersampleThreshold))
            for first in stride(from: 0, to: height, by: bandRows) {
                parameters.firstRow = UInt32(first)
                encoder.setBytes(&parameters, length: MemoryLayout<WarpParameters>.stride, index: 0)
                encoder.dispatchThreads(MTLSize(width: width, height: min(bandRows, height - first), depth: 1),
                                        threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1))
            }
        }
        encoder.endEncoding()
        commandBuffer.commit()
        withExtendedLifetime(input) { commandBuffer.waitUntilCompleted() }
        if let error = commandBuffer.error { throw error }
        return output
    }
}

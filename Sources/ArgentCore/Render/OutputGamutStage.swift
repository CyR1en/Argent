import Foundation
import Metal
import simd

/// The output gamut mapping on the GPU (`OutputGamut`): the last stage before Core Image converts a picture's display-linear
/// light into its output space, shared by a develop's picture (`ImageEncoder.picture`) and every preview's
/// (`FilmPreviews.displayImage`), so the file, the frame view, the sheet's thumbnails and an agent's previews map alike. It reads
/// and writes floats, so it takes a texture in half or in full floats as it comes. `GPU.outputGamutStage()` makes one, shared.
public final class OutputGamutStage: @unchecked Sendable {
    /// Mirrors `OutputGamutExtra` in `ShaderSource.outputGamutCore`.
    struct Extra {
        var spaceFromWorking: simd_float3x3
        var absSpaceFromLMS: simd_float3x3
        var tanSlope: SIMD3<Float>
        var tanIntercept: SIMD3<Float>
        var reach: Float
        var reach3: Float
        var cuspInvStep: Float
        var cuspMask: UInt32
    }

    struct Prepared {
        var parameters: OutputGamut.Parameters
        var extra: Extra
        let cuspTable: MTLBuffer
    }

    private struct CacheKey: Hashable {
        let gamut: OutputGamut
        let space: OutputSpace
    }

    private static let cuspTableSize = 4096

    private let device: MTLDevice
    private let queue: MTLCommandQueue
    private let pool: TexturePool
    private let inPlacePipeline: MTLComputePipelineState
    private let copyPipeline: MTLComputePipelineState
    private let preparedByKey: [CacheKey: Prepared]

    init(device: MTLDevice, queue: MTLCommandQueue, pool: TexturePool) throws {
        self.device = device
        self.queue = queue
        self.pool = pool
        let library = try device.makeLibrary(source: ShaderSource.outputGamut, options: nil)
        func pipeline(_ name: String) throws -> MTLComputePipelineState {
            guard let function = library.makeFunction(name: name) else { throw GPUError.shaderFunctionMissing(name) }
            return try device.makeComputePipelineState(function: function)
        }
        inPlacePipeline = try pipeline("output_gamut_in_place")
        copyPipeline = try pipeline("output_gamut_copy")
        var cache: [CacheKey: Prepared] = [:]
        for gamut in OutputGamut.allCases where gamut != .clip {
            for space in OutputSpace.allCases {
                if let params = gamut.parameters(for: space) {
                    cache[CacheKey(gamut: gamut, space: space)] = try Self.makePrepared(device: device, parameters: params)
                }
            }
        }
        preparedByKey = cache
    }

    func prepared(for space: OutputSpace, gamut: OutputGamut) -> Prepared? {
        preparedByKey[CacheKey(gamut: gamut, space: space)]
    }

    private static func makePrepared(device: MTLDevice, parameters p: OutputGamut.Parameters) throws -> Prepared {
        let spaceFromWorking = p.spaceFromLMS * p.lmsFromWorking
        let absM = simd_float3x3(abs(p.spaceFromLMS.columns.0), abs(p.spaceFromLMS.columns.1), abs(p.spaceFromLMS.columns.2))
        let reach = 1.0 / Double(p.threshold)
        let white = p.rootsFromLab.columns.0
        let wMax = Double(max(white.x, max(white.y, white.z)))
        let d = (reach - 1.0) * wMax
        let knots: [Double] = [0.015, 0.16, 0.65]
        var slopes = SIMD3<Float>.zero
        var intercepts = SIMD3<Float>.zero
        for (i, x0) in knots.enumerated() {
            let u0 = Foundation.cbrt(x0)
            let diff = reach * u0 - d
            let g0 = diff * diff * diff
            let slope = reach * (reach - d / u0) * (reach - d / u0)
            // Small safety margin below the exact tangent so float32 FMA rounding stays strictly conservative.
            slopes[i] = Float(slope)
            intercepts[i] = Float(g0 - slope * x0 - 2e-5)
        }
        let n = cuspTableSize
        let steps = Int(p.marchSteps), halvings = Int(p.halvings)
        func exactCusp(_ angle: Double) -> (cuspL: Float, sCusp: Float) {
            let hueA = Float(cos(angle)), hueB = Float(sin(angle))
            let step = p.rootsFromLab.columns.1 * hueA + p.rootsFromLab.columns.2 * hueB
            func saturated(_ s: Float) -> SIMD3<Float> {
                let r = white + s * step
                return p.spaceFromLMS * (r * r * r)
            }
            var lo: Float = 0, hi = p.saturationReach
            for i in 1...steps {
                let s = p.saturationReach * Float(i) / Float(steps)
                if saturated(s).min() < 0 { hi = s; break }
                lo = s
            }
            for _ in 0..<halvings {
                let mid = (lo + hi) * 0.5
                if saturated(mid).min() < 0 { hi = mid } else { lo = mid }
            }
            let top = saturated(lo)
            return (Foundation.cbrt(1 / top.max()), lo)
        }
        let raw = (0..<n).map { k in exactCusp(-Double.pi + (2.0 * Double.pi * Double(k)) / Double(n)) }
        var table = [SIMD2<Float>](repeating: .zero, count: n)
        for k in 0..<n {
            let next = (k + 1) & (n - 1)
            let l0 = raw[k].cuspL, l1 = raw[next].cuspL
            var maxErr: Float = 0
            for frac in [0.25, 0.5, 0.75] {
                let angle = -Double.pi + (2.0 * Double.pi * (Double(k) + frac)) / Double(n)
                let exact = exactCusp(angle).cuspL
                let est = l0 + (l1 - l0) * Float(frac)
                maxErr = max(maxErr, abs(est - exact))
            }
            // Negative y marks bins where linear cuspL interpolation is exact to < 5e-7; positive y supplies Newton start sCusp.
            table[k] = SIMD2(l0, maxErr < 5e-7 ? -1.0 : 0.5 * (raw[k].sCusp + raw[next].sCusp))
        }
        guard let cuspBuffer = table.withUnsafeBytes({
            device.makeBuffer(bytes: $0.baseAddress!, length: $0.count, options: .storageModeShared)
        }) else { throw GPUError.textureAllocation }
        let extra = Extra(spaceFromWorking: spaceFromWorking, absSpaceFromLMS: absM,
                          tanSlope: slopes, tanIntercept: intercepts,
                          reach: Float(reach), reach3: Float(reach * reach * reach),
                          cuspInvStep: Float(Double(n) / (2.0 * Double.pi)), cuspMask: UInt32(n - 1))
        return Prepared(parameters: p, extra: extra, cuspTable: cuspBuffer)
    }

    /// Encodes output gamut mapping into `commandBuffer` without waiting. Returns `nil` when mapped in place or clipped.
    func encode(_ texture: MTLTexture, into space: OutputSpace, gamut: OutputGamut, inPlace: Bool,
                commandBuffer: MTLCommandBuffer) throws -> PooledTexture? {
        guard var prepared = prepared(for: space, gamut: gamut) else { return nil }
        let writable = inPlace && texture.usage.contains(.shaderWrite) && texture.usage.contains(.shaderRead)
            && device.readWriteTextureSupport == .tier2
        let output: PooledTexture? = writable ? nil : try copyTarget(like: texture)
        guard let encoder = commandBuffer.makeComputeCommandEncoder() else { throw GPUError.noEncoder }
        let pipeline = output == nil ? inPlacePipeline : copyPipeline
        encoder.setComputePipelineState(pipeline)
        encoder.setTexture(texture, index: 0)
        if let output { encoder.setTexture(output.texture, index: 1) }
        encoder.setBytes(&prepared.parameters, length: MemoryLayout<OutputGamut.Parameters>.stride, index: 0)
        encoder.setBytes(&prepared.extra, length: MemoryLayout<Extra>.stride, index: 1)
        encoder.setBuffer(prepared.cuspTable, offset: 0, index: 2)
        encoder.dispatchThreads(MTLSize(width: texture.width, height: texture.height, depth: 1),
                                threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1))
        encoder.endEncoding()
        return output
    }

    /// `texture`, display-linear light in the working space, mapped into `space` by `gamut`, run now. With `inPlace` it maps
    /// the texture itself where the texture can be written so, and returns `nil`; otherwise, or where it cannot be, it maps
    /// into a texture of `texture`'s format and size and returns it, for the caller to read and hold until Core Image has
    /// rendered it. The clip runs nothing and returns `nil`: Core Image clips `texture` as it always has.
    public func map(_ texture: MTLTexture, into space: OutputSpace, gamut: OutputGamut, inPlace: Bool) throws -> PooledTexture? {
        guard gamut != .clip else { return nil }
        guard let commandBuffer = queue.makeCommandBuffer() else { throw GPUError.noCommandQueue }
        let output = try encode(texture, into: space, gamut: gamut, inPlace: inPlace, commandBuffer: commandBuffer)
        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()
        if let error = commandBuffer.error { throw error }
        return output
    }

    /// A texture to map `texture` into: the pool's where it is in half floats, as the render's are, else one of its own format.
    private func copyTarget(like texture: MTLTexture) throws -> PooledTexture {
        if texture.pixelFormat == .rgba16Float {
            return try pool.acquire(width: texture.width, height: texture.height)
        }
        return PooledTexture(unpooled: try GPU.makeTexture(device: device, width: texture.width, height: texture.height,
                                                            usage: [.shaderRead, .shaderWrite], pixelFormat: texture.pixelFormat))
    }
}

extension GPU {
    /// `OutputGamutStage.map` on this GPU's stage, which the clip neither runs nor compiles: `texture`'s display-linear light
    /// mapped into `space` by `gamut`, in place where `inPlace` allows (then `nil`), else into a texture of its own returned.
    public func mapOutputGamut(_ texture: MTLTexture, into space: OutputSpace, gamut: OutputGamut, inPlace: Bool) throws -> PooledTexture? {
        guard gamut != .clip else { return nil }
        return try outputGamutStage().map(texture, into: space, gamut: gamut, inPlace: inPlace)
    }
}

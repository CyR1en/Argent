import Metal

/// The output gamut mapping on the GPU (`OutputGamut`): the last stage before Core Image converts a picture's display-linear
/// light into its output space, shared by a develop's picture (`ImageEncoder.picture`) and every preview's
/// (`FilmPreviews.displayImage`), so the file, the frame view, the sheet's thumbnails and an agent's previews map alike. It reads
/// and writes floats, so it takes a texture in half or in full floats as it comes. `GPU.outputGamutStage()` makes one, shared.
public final class OutputGamutStage: @unchecked Sendable {
    private let device: MTLDevice
    private let queue: MTLCommandQueue
    private let pool: TexturePool
    private let inPlacePipeline: MTLComputePipelineState
    private let copyPipeline: MTLComputePipelineState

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
    }

    /// `texture`, display-linear light in the working space, mapped into `space` by `gamut`, run now. With `inPlace` it maps
    /// the texture itself where the texture can be written so, and returns `nil`; otherwise, or where it cannot be, it maps
    /// into a texture of `texture`'s format and size and returns it, for the caller to read and hold until Core Image has
    /// rendered it. The clip runs nothing and returns `nil`: Core Image clips `texture` as it always has.
    public func map(_ texture: MTLTexture, into space: OutputSpace, gamut: OutputGamut, inPlace: Bool) throws -> PooledTexture? {
        guard var parameters = gamut.parameters(for: space) else { return nil }
        let writable = inPlace && texture.usage.contains(.shaderWrite) && texture.usage.contains(.shaderRead)
            && device.readWriteTextureSupport == .tier2
        let output: PooledTexture? = writable ? nil : try copyTarget(like: texture)
        guard let commandBuffer = queue.makeCommandBuffer() else { throw GPUError.noCommandQueue }
        guard let encoder = commandBuffer.makeComputeCommandEncoder() else { throw GPUError.noEncoder }
        let pipeline = output == nil ? inPlacePipeline : copyPipeline
        encoder.setComputePipelineState(pipeline)
        encoder.setTexture(texture, index: 0)
        if let output { encoder.setTexture(output.texture, index: 1) }
        encoder.setBytes(&parameters, length: MemoryLayout<OutputGamut.Parameters>.stride, index: 0)
        encoder.dispatchPixels(pipeline, width: texture.width, height: texture.height)
        encoder.endEncoding()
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

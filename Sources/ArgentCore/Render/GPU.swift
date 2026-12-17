import CoreImage
import Metal

public enum GPUError: Error, CustomStringConvertible {
    case noDevice
    case noCommandQueue
    case noColorSpace
    case textureAllocation
    case shaderFunctionMissing(String)
    case noEncoder

    public var description: String {
        switch self {
        case .noDevice: return "No Metal device is available."
        case .noCommandQueue: return "Could not create a Metal command queue."
        case .noColorSpace: return "Could not create the working color space."
        case .textureAllocation: return "Could not allocate a Metal texture."
        case .shaderFunctionMissing(let name): return "Shader function \(name) is missing."
        case .noEncoder: return "Could not create a Metal compute encoder."
        }
    }
}

public enum Rec2020 {
    public static let luma = SIMD3<Float>(0.2627, 0.6780, 0.0593)
}

public final class GPU {
    public let device: MTLDevice
    public let queue: MTLCommandQueue
    public var ciContext: CIContext { contextLock.withLock { context } }
    private var context: CIContext
    private var learned: CIContext?
    private let contextLock = NSLock()
    public let workingColorSpace: CGColorSpace
    /// The working space Apple's RAW 9 decodes run in: extended linear sRGB. RAW 9 renders wrong colour
    /// in a wide working space (linear Rec. 2020 collapses red and turns a frame cyan; linear Display P3
    /// is wrong too) and right in Core Image's default, extended linear sRGB, where RAW 8 is right in
    /// every space (measured, docs/decoder.md section 18). So a RAW 9 decode works in extended linear
    /// sRGB in half floats and is converted to `workingColorSpace` as it is written: colours outside
    /// sRGB are negative there and come through the conversion.
    public let learnedWorkingColorSpace: CGColorSpace
    public let outputColorSpace: CGColorSpace
    public let texturePool: TexturePool
    let maxIdlePoolBytes: Int
    public let grainField: GrainField
    public let maskFields: MaskFieldCache
    public let maskRefiner: MaskRefiner
    public let presenceAnalyses: PresenceAnalyses
    private let libraryLock = NSLock()
    private var compiledLibrary: MTLLibrary?
    private let filmPipelineLock = NSLock()
    private var filmPipelineSet: FilmPipelines?
    private let localMaskLock = NSLock()
    private var localMask: LocalMaskPipelines?
    private let floatDyeLock = NSLock()
    private var floatDyeSet: FloatDyePipelines?
    private var floatDyeMaskSet: FloatDyeMaskPipelines?
    private let outputGamutLock = NSLock()
    private var outputGamut: OutputGamutStage?
    private let displayConvertLock = NSLock()
    private var displayConvert: DisplayConvertStage?

    public init(maxIdlePoolBytes: Int = 800_000_000) throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw GPUError.noDevice }
        guard let queue = device.makeCommandQueue() else { throw GPUError.noCommandQueue }
        guard let working = CGColorSpace(name: CGColorSpace.extendedLinearITUR_2020),
              let learned = CGColorSpace(name: CGColorSpace.extendedLinearSRGB),
              let output = CGColorSpace(name: CGColorSpace.sRGB)
        else { throw GPUError.noColorSpace }

        self.device = device
        self.queue = queue
        self.workingColorSpace = working
        self.learnedWorkingColorSpace = learned
        self.outputColorSpace = output
        self.maxIdlePoolBytes = maxIdlePoolBytes
        self.texturePool = TexturePool(device: device, maxIdleBytes: maxIdlePoolBytes)
        self.grainField = GrainField(device: device, queue: queue)
        self.maskFields = MaskFieldCache(device: device, queue: queue)
        self.maskRefiner = MaskRefiner(device: device, queue: queue, pool: texturePool)
        self.presenceAnalyses = PresenceAnalyses(builder: PresenceAnalysisBuilder(device: device, queue: queue))
        self.context = Self.makeContext(device: device, workingColorSpace: working)
    }

    /// Replaces `ciContext` with a new one. Core Image keeps working surfaces in a context for the
    /// sizes it has rendered, and neither `clearCaches` nor `reclaimResources` gives them back; they go
    /// with the context, once work under way with it has let it go.
    public func renewContext() {
        let made = Self.makeContext(device: device, workingColorSpace: workingColorSpace)
        contextLock.withLock {
            context = made
            learned = nil
        }
        displayConvertLock.withLock {
            displayConvert?.removeAllCached()
        }
    }

    public func makeContext() -> CIContext {
        Self.makeContext(device: device, workingColorSpace: workingColorSpace)
    }

    public var learnedContext: CIContext {
        contextLock.withLock {
            if let learned { return learned }
            let made = Self.makeContext(device: device, workingColorSpace: learnedWorkingColorSpace)
            learned = made
            return made
        }
    }

    public func makeLearnedContext() -> CIContext {
        Self.makeContext(device: device, workingColorSpace: learnedWorkingColorSpace)
    }

    private static func makeContext(device: MTLDevice, workingColorSpace: CGColorSpace) -> CIContext {
        CIContext(mtlDevice: device, options: [
            .workingColorSpace: workingColorSpace,
            .workingFormat: NSNumber(value: CIFormat.RGBAh.rawValue),
            .cacheIntermediates: false,
            .name: "Argent",
        ])
    }

    public func shaderLibrary() throws -> MTLLibrary {
        try libraryLock.withLock {
            if let compiledLibrary { return compiledLibrary }
            let library = try device.makeLibrary(source: [ShaderSource.toneBase, ShaderSource.lut3D, ShaderSource.printTone].joined(separator: "\n"),
                                                 options: nil)
            compiledLibrary = library
            return library
        }
    }

    func filmPipelines() throws -> FilmPipelines {
        try filmPipelineLock.withLock {
            if let filmPipelineSet { return filmPipelineSet }
            let made = try FilmPipelines(library: try shaderLibrary(), device: device, queue: queue)
            filmPipelineSet = made
            return made
        }
    }

    var hasFilmPipelines: Bool { filmPipelineLock.withLock { filmPipelineSet != nil } }

    func localMaskPipelines() throws -> LocalMaskPipelines {
        try localMaskLock.withLock {
            if let localMask { return localMask }
            let made = try LocalMaskPipelines(device: device)
            localMask = made
            return made
        }
    }

    var hasLocalMaskPipelines: Bool { localMaskLock.withLock { localMask != nil } }

    func floatDyePipelines() throws -> FloatDyePipelines {
        try floatDyeLock.withLock {
            if let floatDyeSet { return floatDyeSet }
            let made = try FloatDyePipelines(device: device)
            floatDyeSet = made
            return made
        }
    }

    func floatDyeMaskPipelines() throws -> FloatDyeMaskPipelines {
        try floatDyeLock.withLock {
            if let floatDyeMaskSet { return floatDyeMaskSet }
            let made = try FloatDyeMaskPipelines(device: device)
            floatDyeMaskSet = made
            return made
        }
    }

    var hasFloatDyePipelines: Bool { floatDyeLock.withLock { floatDyeSet != nil } }

    public func outputGamutStage() throws -> OutputGamutStage {
        try outputGamutLock.withLock {
            if let outputGamut { return outputGamut }
            let made = try OutputGamutStage(device: device, queue: queue, pool: texturePool)
            outputGamut = made
            return made
        }
    }

    func displayConvertStage() throws -> DisplayConvertStage {
        try displayConvertLock.withLock {
            if let displayConvert { return displayConvert }
            let made = try DisplayConvertStage(gpu: self)
            displayConvert = made
            return made
        }
    }

    public func displayImage(_ texture: MTLTexture, space: OutputSpace, gamut: OutputGamut,
                             maxPixelSize: Int, resize: AreaResize, ownsTexture: Bool = false,
                             context: CIContext? = nil) throws -> CGImage {
        try displayConvertStage().displayImage(texture, gpu: self, space: space, gamut: gamut, maxPixelSize: maxPixelSize,
                                               resize: resize, ownsTexture: ownsTexture, context: context)
    }

    public func makeTexture(width: Int, height: Int,
                            usage: MTLTextureUsage = [.shaderRead, .shaderWrite]) throws -> MTLTexture {
        try Self.makeTexture(device: device, width: width, height: height, usage: usage)
    }

    static func makeTexture(device: MTLDevice, width: Int, height: Int, usage: MTLTextureUsage,
                            pixelFormat: MTLPixelFormat = .rgba16Float) throws -> MTLTexture {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: pixelFormat, width: width, height: height, mipmapped: false)
        descriptor.usage = usage
        descriptor.storageMode = .shared
        guard let texture = device.makeTexture(descriptor: descriptor) else { throw GPUError.textureAllocation }
        return texture
    }
}

extension MTLComputeCommandEncoder {
    func dispatchPixels(_ pipeline: MTLComputePipelineState, width: Int, height: Int) {
        let threadWidth = pipeline.threadExecutionWidth
        let threadHeight = max(1, pipeline.maxTotalThreadsPerThreadgroup / threadWidth)
        dispatchThreads(MTLSize(width: width, height: height, depth: 1),
                        threadsPerThreadgroup: MTLSize(width: threadWidth, height: threadHeight, depth: 1))
    }
}

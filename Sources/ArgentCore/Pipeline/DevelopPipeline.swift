import CoreGraphics
import Foundation
import Metal

public struct StageTimings: Sendable {
    public var decode: Double
    public var lut: Double
    public var lutGPU: Double
    public var encode: Double
    public var total: Double
    public var width: Int
    public var height: Int
    public var decoderVersion: String
    public var pins: DecodePins?
    public var readback: DecodeReadback?
    public var lens: ResolvedLensCorrection?
}

public final class DevelopPipeline {
    public let gpu: GPU
    public let decoder: RawDecoder
    public let encoder: ImageEncoder
    private let lensStage: LensStage
    private let geometryStage: GeometryStage
    private let look: Look
    private let grainStrips: FilmGrainStrips?

    private enum Look {
        case singleLUT(LUTPass, lut: MTLTexture, params: LUTParams)
        case stock(FilmRenderer, DevelopSettings)
    }

    public init(gpu: GPU, decoder: RawDecoder, lut: LUT3D) throws {
        self.gpu = gpu
        self.decoder = decoder
        self.encoder = try ImageEncoder(gpu: gpu)
        self.lensStage = try LensStage(gpu: gpu)
        self.geometryStage = try GeometryStage(gpu: gpu)
        self.look = .singleLUT(try LUTPass(gpu: gpu), lut: try lut.makeTexture(device: gpu.device), params: lut.params)
        self.grainStrips = nil
    }

    public init(gpu: GPU, decoder: RawDecoder, stock: Stock, settings: DevelopSettings = DevelopSettings()) throws {
        self.gpu = gpu
        self.decoder = decoder
        self.encoder = try ImageEncoder(gpu: gpu)
        self.lensStage = try LensStage(gpu: gpu)
        self.geometryStage = try GeometryStage(gpu: gpu)
        self.look = .stock(try FilmRenderer(gpu: gpu, stock: stock), settings)
        self.grainStrips = FilmGrainStrips(gpu: gpu)
    }

    @discardableResult
    public func develop(_ url: URL, to output: URL, options: DecodeOptions = DecodeOptions(),
                        format: OutputFormat = .jpeg(quality: 0.92), longEdge: Int? = nil,
                        settings: DevelopSettings? = nil, beforeRender: ((MTLTexture) throws -> Void)? = nil,
                        afterRender: ((MTLTexture) throws -> Void)? = nil) throws -> StageTimings {
        let clock = ContinuousClock()
        let start = clock.now

        let afterDecode: ContinuousClock.Instant, beforeLUT: ContinuousClock.Instant
        let rendered: PooledTexture
        let gpuSeconds: Double
        let encodedSpace: CGColorSpace
        let width: Int, height: Int, decoderVersion: String
        let pins: DecodePins?, readback: DecodeReadback?
        let lens: ResolvedLensCorrection?
        do {
            let lensSettings: LensSettings
            switch look {
            case .stock(_, let stored): lensSettings = (settings ?? stored).lens
            case .singleLUT: lensSettings = .default
            }
            let correction = options.lensCorrection ? LensResolver.correction(for: url, settings: lensSettings) : .identity
            var decodeOptions = options
            decodeOptions.lensCorrection = false
            let decoded = try decoder.decode(url, options: decodeOptions)
            let (frame, spare) = try lensStage.correct(decoded, with: correction, reusingDecode: true)
            afterDecode = clock.now
            width = frame.width
            height = frame.height
            decoderVersion = frame.decoderVersion
            pins = frame.pins
            readback = frame.readback
            lens = frame.lens
            try beforeRender?(frame.texture)
            beforeLUT = clock.now

            switch look {
            case .singleLUT(let pass, let lut, let params):
                (rendered, gpuSeconds) = try pass.run(input: frame.texture, lut: lut, params: params)
                encodedSpace = gpu.outputColorSpace
            case .stock(let renderer, let stored):
                let activeSettings = settings ?? stored
                let result = try renderer.render(frame, settings: activeSettings, densities: format.dyes == .half ? spare : nil,
                                                 dyes: format.dyes, grainStrips: grainStrips)
                if !activeSettings.geometry.isIdentity {
                    let resolved = try ResolvedGeometry(activeSettings.geometry, sourceWidth: result.image.width,
                                                        sourceHeight: result.image.height)
                    rendered = try geometryStage.apply(result.image, resolved: resolved)
                } else {
                    rendered = result.image
                }
                gpuSeconds = result.gpuSeconds
                encodedSpace = gpu.workingColorSpace
            }
        }
        let afterLUT = clock.now
        try afterRender?(rendered.texture)
        let beforeEncode = clock.now

        try encoder.write(rendered.texture, to: output, format: format, metadataFrom: url, colorSpace: encodedSpace,
                          longEdge: longEdge)
        let end = clock.now

        return StageTimings(
            decode: (afterDecode - start).seconds,
            lut: (afterLUT - beforeLUT).seconds,
            lutGPU: gpuSeconds,
            encode: (end - beforeEncode).seconds,
            total: (end - start - (beforeLUT - afterDecode) - (beforeEncode - afterLUT)).seconds,
            width: width,
            height: height,
            decoderVersion: decoderVersion,
            pins: pins,
            readback: readback,
            lens: lens)
    }
}

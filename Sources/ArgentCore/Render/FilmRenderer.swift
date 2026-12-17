import Foundation
import Metal

public struct RenderedFrame {
    public let image: PooledTexture
    public let gpuSeconds: Double
}

public enum RenderGraph {
    public static let version = "2026-11-19-1"

    public static func version(for settings: DevelopSettings, lens: ResolvedLensCorrection? = nil) -> String {
        var base = settings.tone.isActive ? version + "+tone-" + settings.tone.version : version
        if !settings.manual.isFilmIdentity {
            let manual = base + "+manual-" + settings.manual.version
            let curved = settings.manual.adjustments.curves.isIdentity ? manual
                : manual + "+" + settings.manual.adjustments.curves.version
            let masks = settings.manual.adjustments.masks
            base = masks.isEmpty ? curved : curved + "+masks-" + masks.version
        }
        let presence = settings.effectivePresence
        if !presence.isIdentity { base += "+presence-" + presence.version }
        if settings.halation, settings.halationAmount > 0 { base += "+halation-" + HalationField.currentVersion }
        if !settings.geometry.isIdentity { base += "+geometry-" + GeometryStage.version }
        return lens.map { base + "+lens-" + $0.digest } ?? base
    }

    public static func version(for settings: DevelopSettings, stock: Stock, lens: ResolvedLensCorrection? = nil,
                               dyes: DyeStorage = .half) -> String {
        let effective = (try? stock.resolved(processID: settings.processID, printMediumID: settings.printMediumID)) ?? stock
        let structuralGrain = settings.grain > 0 && effective.structuralGrain != nil && effective.grain != nil
            ? "+cloud-grain-2" : ""
        let legacy = version(for: settings, lens: lens)
        if stock.negativeCoordinateSpace == .layerLog { return legacy + "+layer-log-1" + structuralGrain + dyes.versionSuffix }
        if stock.monochrome != nil, settings.processID != nil || settings.printMediumID != nil
            || stock.resolvedProcessID != nil || stock.resolvedPrintMediumID != nil
            || (settings.halation && stock.manifestSchema >= 3 && stock.halation != nil) {
            return legacy + "+silver-1" + structuralGrain + dyes.versionSuffix
        }
        return legacy + structuralGrain + dyes.versionSuffix
    }

    public static func namesLens(_ version: String?) -> Bool { version?.contains("+lens-") == true }
}

/// What the scene mapping reads on the GPU, in the Negative LUT pass and the halation source: the
/// parameter block, and for a gain-table Light compiler's tone controls its tables (global
/// samples, then local, in one buffer: 4 KB, past `setBytes`' limit) and the local base field.
struct ManualSceneInputs {
    var parameters: ManualCurveParameters
    var adjustments: ManualAdjustments
    var tables: MTLBuffer?
    var base: MTLTexture?
    var maximumGain: Float = 0
    var masks: LocalMaskInputs?
    var presence = PresenceSceneInputs.bypass

    init(_ manual: ManualRenderSettings, masks: LocalMaskInputs? = nil) throws {
        precondition(!manual.needsToneTables, "\(manual.version)'s tone controls need FilmRenderer's tables")
        precondition(masks != nil || !manual.hasEffectiveMasks, "a frame's masks need FilmRenderer's inputs")
        parameters = try manual.parameters
        adjustments = manual.adjustments
        self.masks = masks
    }

    init(_ manual: ManualRenderSettings, tables: ManualToneTables, buffer: MTLBuffer, base: MTLTexture?, masks: LocalMaskInputs? = nil) throws {
        precondition(!manual.needsToneBase || base != nil, "Highlights and Shadows need the local base field")
        precondition(masks != nil || !manual.hasEffectiveMasks, "a frame's masks need FilmRenderer's inputs")
        parameters = try manual.parameters(tables: tables)
        adjustments = manual.adjustments
        self.tables = buffer
        self.base = base
        maximumGain = tables.maximumGain
        self.masks = masks
    }

    struct Placeholders {
        let base: MTLTexture
        let tables: MTLBuffer

        init(gpu: GPU) throws {
            base = try GPU.makeTexture(device: gpu.device, width: 1, height: 1, usage: .shaderRead, pixelFormat: .rg32Float)
            guard let buffer = gpu.device.makeBuffer(length: 2 * MemoryLayout<Float>.stride, options: .storageModeShared)
            else { throw GPUError.textureAllocation }
            tables = buffer
        }
    }
}

public final class FilmRenderer {
    public let stock: Stock
    private let gpu: GPU
    private let splitPrints: [String:SplitOpticalPrint]
    private let splitPaper: SplitOpticalPrint.Prepared?
    let negativePass: LUTPass
    let printPass: PrintPass
    let halationField: HalationField
    let toneBaseField: ToneBaseField
    var toneBaseBuildCount: Int { toneBaseField.buildCount }
    private let negativeTexturePlaceholder: MTLTexture
    private let negativeTexture: MTLTexture
    private let printTexture: MTLTexture
    private var layerBalancePipeline: MTLComputePipelineState?
    private var variantRenderer: FilmRenderer?
    private let sigmaTexture: MTLTexture?
    private static let sigmaCount = 256
    var sharpeningConstants = (sensor: CaptureSharpening.sensor, draftScaling: CaptureSharpening.draftScaling,
                               threshold: CaptureSharpening.threshold)
    private struct ToneKey: Equatable {
        let illuminant: String?
        let values: [Float]
        let referenceStops: Float
        let version: String
        let exposureStops: Float
        let printOffset: SIMD3<Float>
        let paperGrade: PaperGrade
    }
    private let toneLock = NSLock()
    /// The latest tables and their buffer, so a drag of Exposure or a curve, or a render of the same
    /// edit again, builds none. Command buffers retain the buffer they encode.
    private var toneCache: (key: ToneKey, tables: ManualToneTables, buffer: MTLBuffer)?
    private struct LocalTablesKey: Equatable {
        let illuminant: String?
        let referenceStops: Float
        let exposureStops: Float
        let printOffset: SIMD3<Float>
        let paperGrade: PaperGrade
    }
    private var localTables: (key: LocalTablesKey, tables: LocalMaskTables)?
    private(set) var localTablesBuilt = 0
    public var localTableBytes: Int { toneLock.withLock { localTables?.tables.buffer.length ?? 0 } }
    private struct PrintToneKey: Equatable {
        let illuminant: String?
        let tone: PrintTone
        let ratedAt: Float?
        let labBalance: SIMD3<Float>
        let printExposure: Float
        let paperGrade: PaperGrade
    }
    private var printToneCache: (key: PrintToneKey, table: [SIMD4<Float>])?
    private struct PresenceWeightsKey: Equatable {
        let illuminant: String?
        let referenceStops: Float
        let exposureStops: Float
        let printOffset: SIMD3<Float>
        let version: String
        let paperGrade: PaperGrade
    }
    private var presenceWeightsCache: (key: PresenceWeightsKey, tables: PresenceToneWeights, buffer: MTLBuffer)?
    private(set) var presenceWeightsBuilt = 0

    public init(gpu: GPU, stock: Stock, splitPrints: [String:SplitOpticalPrint] = [:]) throws {
        self.splitPrints = splitPrints
        if let id=stock.resolvedPrintMediumID,
           let split=splitPrints[id] ?? stock.printVariant(id)?.splitPrint,
           let glare=stock.printVariant(id)?.enlargerGlare, glare>0 {
            self.splitPaper = try SplitOpticalPrint.Prepared(split,glare:glare,device:gpu.device)
        } else {
            self.splitPaper = nil
        }
        self.gpu = gpu
        self.stock = stock
        self.negativePass = try LUTPass(gpu: gpu)
        self.printPass = try PrintPass(gpu: gpu)
        self.halationField = try HalationField(gpu: gpu)
        self.toneBaseField = try ToneBaseField(gpu: gpu)
        self.negativeTexturePlaceholder = try gpu.makeTexture(width: 1, height: 1, usage: .shaderRead)
        self.negativeTexture = try stock.negative.makeTexture(device: gpu.device)
        self.printTexture = try stock.silverPaper?.texture(gpu.device) ?? stock.print.makeTexture(device: gpu.device)
        try gpu.grainField.prepare(library: try gpu.shaderLibrary())
        if let grain = stock.grain {
            let texture = try gpu.makeTexture(width: Self.sigmaCount, height: 1, usage: .shaderRead)
            var values: [Float16] = []
            values.reserveCapacity(Self.sigmaCount * 4)
            for sigma in grain.sampled(count: Self.sigmaCount) {
                values += [Float16(sigma.x), Float16(sigma.y), Float16(sigma.z), Float16(1)]
            }
            values.withUnsafeBytes { texture.replace(region: MTLRegionMake2D(0, 0, Self.sigmaCount, 1), mipmapLevel: 0,
                                                     withBytes: $0.baseAddress!, bytesPerRow: Self.sigmaCount * 8) }
            sigmaTexture = texture
        } else {
            sigmaTexture = nil
        }
    }

    public func clearToneBase() { toneBaseField.removeAll() }

    public func render(_ frame: LinearFrame, settings: DevelopSettings, inPlace: Bool = false, reuseToneBase: Bool = false,
                       seeds: (any MaskSeedProvider)? = nil, densities: PooledTexture? = nil, grainWindow: FilmGrainWindow? = nil,
                       dyes: DyeStorage = .half, mayHoldGrainStrips: Bool = false,
                       grainStrips: FilmGrainStrips? = nil) throws -> RenderedFrame {
        try render(frame, settings: settings, inPlace: inPlace, reuseToneBase: reuseToneBase, seeds: seeds,
                   presence: nil, densities: densities, grainWindow: grainWindow, dyes: dyes,
                   grainStrips: grainStrips.map { DyeCloudPrint.Strips(holding: $0) }
                       ?? (mayHoldGrainStrips ? DyeCloudPrint.Strips() : nil))
    }

    public static func grainStripBytes(stock: Stock, settings: DevelopSettings, width: Int, height: Int, scale: Float = 1,
                                       picture: (width: Int, height: Int)? = nil, device: MTLDevice? = nil) -> Int? {
        let stock = (try? stock.resolved(processID: settings.processID, printMediumID: settings.printMediumID)) ?? stock
        guard let plan = DyeCloudPrint.stripPlan(stock: stock, settings: settings, width: width, height: height, scale: scale,
                                                 picture: picture, window: nil),
              let device = device ?? Self.sizingDevice else { return nil }
        return plan.allocatedBytes(on: device)
    }

    private static let sizingDevice = MTLCreateSystemDefaultDevice()

    private static func densityScratch(_ texture: PooledTexture?, for frame: LinearFrame, dyes: DyeStorage) -> PooledTexture? {
        texture.flatMap {
            $0 !== frame.image && $0.width == frame.width && $0.height == frame.height
                && $0.texture.pixelFormat == dyes.pixelFormat ? $0 : nil
        }
    }

    func render(_ input: LinearFrame, settings: DevelopSettings, inPlace: Bool = false, reuseToneBase: Bool = false, seeds: (any MaskSeedProvider)? = nil,
                presence given: PresenceRenderInputs?, densities: PooledTexture? = nil, grainWindow: FilmGrainWindow? = nil,
                dyes: DyeStorage = .half, grainStrips: DyeCloudPrint.Strips? = nil) throws -> RenderedFrame {
        if settings.processID != stock.resolvedProcessID || settings.printMediumID != stock.resolvedPrintMediumID {
            let resolved = (try? stock.resolved(processID: settings.processID, printMediumID: settings.printMediumID)) ?? stock
            if resolved.resolvedProcessID != stock.resolvedProcessID || resolved.resolvedPrintMediumID != stock.resolvedPrintMediumID {
                let renderer = try toneLock.withLock {
                    if let variantRenderer, variantRenderer.stock.resolvedProcessID == resolved.resolvedProcessID,
                       variantRenderer.stock.resolvedPrintMediumID == resolved.resolvedPrintMediumID { return variantRenderer }
                    let made = try FilmRenderer(gpu: gpu, stock: resolved, splitPrints: splitPrints)
                    made.sharpeningConstants = sharpeningConstants
                    variantRenderer = made
                    return made
                }
                return try renderer.render(input, settings: settings, inPlace: inPlace, reuseToneBase: reuseToneBase,
                                           seeds: seeds, presence: given, densities: densities, grainWindow: grainWindow, dyes: dyes,
                                           grainStrips: grainStrips)
            }
        }
        try settings.manual.validateSupportedVersion()
        if inPlace { clearToneBase() }
        let frame = input
        let offered = grainStrips
        let grainStrips = grainWindow != nil || (inPlace && offered?.held == nil) ? nil : offered
        let heldStrips = offered?.lockForRender(
            DyeCloudPrint.stripPlan(stock: stock, settings: settings, width: frame.width, height: frame.height, scale: frame.scale,
                                    picture: frame.picture.map { ($0.width, $0.height) }, window: grainWindow))
        defer { heldStrips?.lock.unlock() }
        let densities = try Self.densityScratch(densities, for: frame, dyes: dyes)
            ?? gpu.texturePool.acquire(width: frame.width, height: frame.height, pixelFormat: dyes.pixelFormat)
        let output = inPlace ? frame.image : try gpu.texturePool.acquire(width: frame.width, height: frame.height)

        var negativeParams = stock.negative.params
        negativeParams.layer = LayerExposureParameters(stock: stock, illuminantID: settings.captureIlluminantID)
        negativeParams.exposureStops = settings.exposureStops(boxSpeed: stock.boxSpeed)
        var printParams = PrintParams(offset: settings.printOffset(for: stock), lutSize: stock.print.size)
        printParams.domainMin = SIMD4(stock.print.domainMin, 0)
        printParams.domainMax = SIMD4(stock.print.domainMax, 1)
        printParams.monochromeGrain = stock.monochromeGrain ? 1 : 0
        if let monochrome = stock.monochrome {
            let weights = monochrome.weights(for: settings.monochromeFilter)
            negativeParams.silverR = weights.x
            negativeParams.silverG = weights.y
            negativeParams.silverB = weights.z
            if let paper = stock.silverPaper {
                printParams.silverContrast = Float(17+settings.paperGrade.rawValue)
                printParams.domainMin.w = stock.densityRange
                printParams.domainMax.w = paper.aim
            } else {
                printParams.silverContrast = settings.paperGrade.contrast
            }
        }
        var grain: GrainInputs?
        let clouds = settings.grain > 0 && stock.structuralGrain != nil && stock.grain != nil
        if !clouds, settings.grain > 0, let sigmas = sigmaTexture {
            let longSide = max(frame.width, frame.height)
            let (a, b, scale) = try gpu.grainField.tiles(longSide: longSide,
                                                         developLongSide: GrainModel.developLongSide(longSide: longSide, scale: frame.scale),
                                                         silver: stock.monochrome != nil || stock.monochromeGrain)
            grain = GrainInputs(tileA: a, tileB: b, sigmas: sigmas)
            let seed = settings.grainSeed
            printParams.grainScale = settings.grain * GrainModel.amount * scale
            printParams.grainAX = seed % UInt32(a.width)
            printParams.grainAY = (seed / 1024) % UInt32(a.height)
            printParams.grainBX = (seed / 7) % UInt32(b.width)
            printParams.grainBY = (seed / 8191) % UInt32(b.height)
            printParams.sigmaCount = UInt32(Self.sigmaCount)
        }

        var sharpening: [Float]?
        let optics = negativeParams.layer.mode != 0 && settings.spatialOptics ? stock.optics : nil
        if settings.sharpen && optics == nil {
            let masks = CaptureSharpening.masks(for: frame, sensor: sharpeningConstants.sensor,
                                                draftScaling: sharpeningConstants.draftScaling)
            let sensor = CaptureSharpening.kernel(sigma: masks.sensor.sigma)
            let scaling = masks.scaling.map { CaptureSharpening.kernel(sigma: $0.sigma) } ?? [1]
            if sensor.count > 1 || scaling.count > 1 {
                sharpening = sensor + scaling
                printParams.sharpenAmount = masks.sensor.amount
                printParams.sharpenRadius = UInt32(sensor.count / 2)
                printParams.scalingAmount = masks.scaling?.amount ?? 0
                printParams.scalingRadius = UInt32(scaling.count / 2)
                printParams.sharpenThreshold = sharpeningConstants.threshold
                let luma = Rec2020.luma
                printParams.lumaR = luma.x
                printParams.lumaG = luma.y
                printParams.lumaB = luma.z
            }
        }

        let toneTable = settings.tone.isActive ? try printToneTable(settings) : nil
        let toneGray = settings.tone.isActive ? settings.tone.stockGray(stock: stock, settings: settings) : nil
        guard let commandBuffer = gpu.queue.makeCommandBuffer() else { throw GPUError.noCommandQueue }
        let printOffset = SIMD3(printParams.offsetR, printParams.offsetG, printParams.offsetB)
        var (scene, toneBase, toneBaseScratch, cacheToneBase) = try sceneInputs(
            frame, settings: settings, exposureStops: negativeParams.exposureStops, seeds: seeds, printOffset: printOffset,
            reuseToneBase: reuseToneBase && !inPlace, into: commandBuffer)
        let presence = try given ?? presenceInputs(frame, settings: settings, exposureStops: negativeParams.exposureStops,
                                                   printOffset: printOffset)
        scene.presence = presence.scene

        var halation: PooledTexture?
        var halationScratch: [PooledTexture] = []
        let scalarHalo = stock.monochrome != nil && stock.manifestSchema >= 3 && stock.halation != nil && settings.halation
        let layerLog = negativeParams.layer.mode != 0 || scalarHalo
        var activeHalo = settings.halation && settings.halationAmount > 0 ? stock.halation : nil
        activeHalo?.strength *= settings.halationAmount
        if !layerLog, let h = activeHalo {
            (halation, halationScratch) = try halationField.encodeField(for: frame, exposureStops: negativeParams.exposureStops,
                                                                        halation: h, scene: scene, into: commandBuffer)
        }
        let spatial = layerLog && (activeHalo != nil || optics != nil)
        if spatial {
            if scalarHalo {
                let w = SIMD3(negativeParams.silverR,negativeParams.silverG,negativeParams.silverB)
                negativeParams.layer.matrix = .init(rows:[w,w,w])
            }
            let transform = negativeParams.layer
            var bound: Float = 1
            for row in 0..<3 {
                let weights = transform.matrix.transpose[row] / transform.cameraGray
                bound = max(bound, transform.targetGain[row] * (abs(weights.x)+abs(weights.y)+abs(weights.z)
                            + transform.epsilon / transform.cameraGray.min()))
            }
            let stops: Float
            if let masks = scene.masks {
                stops = negativeParams.exposureStops + max(0, scene.adjustments.exposureEV)
                    + masks.maximumExposure + masks.maximumGain + scene.presence.maximumGainStops
            } else {
                stops = max(negativeParams.exposureStops,
                            HalationField.storageStops(exposureStops: negativeParams.exposureStops, scene: scene))
            }
            negativeParams.layer.mode = 2
            negativeParams.layer.storageScale = exp2(-max(0, ceil(stops + log2(bound))))
        }
        try negativePass.encode(input: frame.texture, output: densities.texture, lut: negativeTexture,
                                params: negativeParams, halation: halation?.texture, scene: scene, toneTable: toneTable,
                                toneGray: toneGray, into: commandBuffer)
        if spatial {
            let pitch = settings.filmFormat.longEdgeMicrometres / Float(max(frame.width,frame.height))
            if let optics {
                try EmulsionFilter.apply(optics, adjacency: false, pitch: pitch, to: densities.texture, gpu: gpu, into: commandBuffer)
            }
            let field = try activeHalo.map {
                try halationField.returnedExposure(from: densities.texture, scale: negativeParams.layer.storageScale,
                                                   gate: settings.filmFormat.longEdgeMicrometres, halation: $0, into: commandBuffer)
            }
            if let field, optics == nil {
                negativeParams.layer.mode = 1
                negativeParams.layer.transport = field.transport
                try negativePass.encode(input:frame.texture,output:densities.texture,lut:negativeTexture,params:negativeParams,
                                        halation:field.texture,scene:scene,toneTable:toneTable,toneGray:toneGray,into:commandBuffer)
            } else {
                guard let e = commandBuffer.makeComputeCommandEncoder() else { throw GPUError.noEncoder }
                let pipeline = try gpu.filmPipelines().developLayer
                e.setComputePipelineState(pipeline)
                e.setTexture(densities.texture,index:0)
                e.setTexture(field?.texture ?? negativeTexturePlaceholder,index:1)
                e.setTexture(negativeTexture,index:2)
                var transport = field?.transport ?? .zero
                e.setBytes(&negativeParams,length:MemoryLayout<LUTParams>.stride,index:0)
                e.setBytes(&transport,length:MemoryLayout<SIMD4<Float>>.stride,index:1)
                e.dispatchPixels(pipeline,width:frame.width,height:frame.height)
                e.endEncoding()
            }
            if let optics {
                try EmulsionFilter.apply(optics, adjacency: true, pitch: pitch, to: densities.texture, gpu: gpu, into: commandBuffer)
            }
        }
        if optics != nil, stock.monochrome == nil, let masks = scene.masks, masks.parameters.balanceAny != 0 {
            let pipe = try toneLock.withLock {
                if let layerBalancePipeline { return layerBalancePipeline }
                let source = try ShaderSource.strippingKernels(ShaderSource.localMaskLibrary()) + ShaderSource.layerBalance
                let lib = try gpu.device.makeLibrary(source:source,options:nil)
                guard let f = lib.makeFunction(name:"layer_balance") else { throw GPUError.shaderFunctionMissing("layer_balance") }
                let pipe = try gpu.device.makeComputePipelineState(function:f)
                layerBalancePipeline = pipe
                return pipe
            }
            guard let e = commandBuffer.makeComputeCommandEncoder() else { throw GPUError.noEncoder }
            e.setComputePipelineState(pipe); e.setTexture(frame.texture,index:0); e.setTexture(densities.texture,index:1)
            masks.bind(to:e); e.dispatchPixels(pipe,width:frame.width,height:frame.height); e.endEncoding()
        }
        func printDyes(to target: MTLTexture, params: PrintParams) throws {
            let split = settings.spatialOptics ? splitPaper : nil
            var inputs = params, paperSettings = settings
            if let split {
                inputs.offsetR=0; inputs.offsetG=0; inputs.offsetB=0; inputs.lutSize=UInt32(split.exposureLUT.size)
                inputs.domainMin=SIMD4(split.exposureLUT.domainMin,split.storageStops)
                inputs.domainMax=SIMD4(split.exposureLUT.domainMax,-1)
                paperSettings.manual = .identity
            }
            let table = split == nil ? toneTable : nil
            let finish = split == nil ? presence.print : .bypass
            let lut = split?.exposure ?? printTexture
            if clouds {
                try DyeCloudPrint.encode(gpu: gpu, frame: frame, stock: stock, settings: paperSettings, densities: densities.texture,
                                         output: target, lut: lut, params: inputs, tone: table, presence: finish, window: grainWindow, sharpening: sharpening,
                                         strips: grainStrips, into: commandBuffer)
            } else {
                try printPass.encode(input: densities.texture, output: target, lut: lut, params: inputs,
                                     grain: grain, sharpening: sharpening, manual: paperSettings.manual, toneTable: table,
                                     presence: finish, into: commandBuffer)
            }
            if let split {
                let map=stock.printExposureMap, offset=SIMD3(params.offsetR,params.offsetG,params.offsetB)
                let stops=map.isDiagonal ? offset/map.units : map.stops(offset:offset)
                let tone=map.isDiagonal ? toneTable : toneTable.map { $0.map { SIMD4(map.stops(offset:SIMD3($0.x,$0.y,$0.z)),$0.w) } }
                let pitch=settings.filmFormat.longEdgeMicrometres/Float(max(frame.width,frame.height))
                try split.finish(target,pitch:pitch,stops:stops,units:map.isDiagonal ? map.units : .one,settings:settings,tone:tone,
                                 presence:presence.print,gpu:gpu,into:commandBuffer)
            }
        }
        try printDyes(to: output.texture, params: printParams)
        commandBuffer.commit()
        withExtendedLifetime((frame, densities, halation, halationScratch, toneBase, toneBaseScratch, scene, grainStrips)) {
            commandBuffer.waitUntilCompleted()
        }
        if let error = commandBuffer.error { throw error }
        cacheToneBase()

        return RenderedFrame(image: output, gpuSeconds: commandBuffer.gpuEndTime - commandBuffer.gpuStartTime)
    }

    func sceneInputs(_ frame: LinearFrame, settings: DevelopSettings, exposureStops: Float, seeds: (any MaskSeedProvider)? = nil,
                     printOffset: SIMD3<Float>, reuseToneBase: Bool = false) throws -> (scene: ManualSceneInputs, base: PooledTexture?) {
        var toneBase: PooledTexture?
        if settings.manual.needsToneBase || settings.tone.isActive {
            toneBase = try toneBaseField.field(for: frame, parameters: .compiler2026_10_29_1, reuse: reuseToneBase)
        }
        let tone = try toneInputs(settings, exposureStops: exposureStops, printOffset: printOffset)
        let masks = try maskInputs(frame, settings: settings, exposureStops: exposureStops, printOffset: printOffset, seeds: seeds,
                                   tone: tone?.tables)
        var scene: ManualSceneInputs
        if let tone {
            scene = try ManualSceneInputs(settings.manual, tables: tone.tables, buffer: tone.buffer, base: toneBase?.texture, masks: masks)
        } else {
            scene = try ManualSceneInputs(settings.manual, masks: masks)
        }
        scene.base = toneBase?.texture
        return (scene, toneBase)
    }

    private func sceneInputs(_ frame: LinearFrame, settings: DevelopSettings, exposureStops: Float, seeds: (any MaskSeedProvider)?,
                             printOffset: SIMD3<Float>, reuseToneBase: Bool, into commandBuffer: MTLCommandBuffer) throws
        -> (scene: ManualSceneInputs, base: PooledTexture?, scratch: [PooledTexture], cache: () -> Void) {
        var toneBase: PooledTexture?, scratch: [PooledTexture] = [], cache: () -> Void = {}
        if settings.manual.needsToneBase || settings.tone.isActive {
            (toneBase, scratch, cache) = try toneBaseField.encodeOrReuse(for: frame, parameters: .compiler2026_10_29_1,
                                                                         reuse: reuseToneBase, into: commandBuffer)
        }
        let tone = try toneInputs(settings, exposureStops: exposureStops, printOffset: printOffset)
        let masks = try maskInputs(frame, settings: settings, exposureStops: exposureStops, printOffset: printOffset, seeds: seeds,
                                   tone: tone?.tables)
        var scene: ManualSceneInputs
        if let tone {
            scene = try ManualSceneInputs(settings.manual, tables: tone.tables, buffer: tone.buffer, base: toneBase?.texture, masks: masks)
        } else {
            scene = try ManualSceneInputs(settings.manual, masks: masks)
        }
        scene.base = toneBase?.texture
        return (scene, toneBase, scratch, cache)
    }

    private func maskInputs(_ frame: LinearFrame, settings: DevelopSettings, exposureStops: Float, printOffset: SIMD3<Float>, seeds: (any MaskSeedProvider)?,
                            tone: ManualToneTables?) throws -> LocalMaskInputs? {
        let manual = settings.manual
        guard manual.hasEffectiveMasks else { return nil }
        let masks = manual.adjustments.masks, picture = try frame.maskPicture
        let refinement = masks.masks.contains(where: { $0.readsSmartSelection || $0.readsMeasuredStroke })
            ? gpu.maskRefiner.session(for: frame, picture: picture, seeds: seeds) : nil
        guard let coverage = try gpu.maskFields.coverage(for: masks, picture: picture, lens: frame.maskLens, refinement: refinement) else { return nil }
        let tables = try localMaskTables(settings, exposureStops: exposureStops, printOffset: printOffset)
        let panel = try LocalScene.Panel(manual, tables: tone)
        var inputs = LocalMaskInputs(pipelines: try gpu.localMaskPipelines(), coverage: coverage, tables: tables.buffer,
                                     parameters: LocalMaskParameters(masks: masks, sliceCount: coverage.sliceCount, start: tables.start,
                                                                     step: tables.step, referenceOffset: tables.referenceOffset, panel: panel,
                                                                     printExposure: stock.printExposureMap),
                                     maximumExposure: LocalMaskBounds.maximumExposure(masks: masks.masks),
                                     maximumGain: tables.bounds.maximumGain(masks: masks.masks, panel: panel, panelGain: tone?.maximumGain ?? 0))
        if let refinement { try inputs.refinePerPixel(masks, session: refinement) }
        return inputs
    }

    private func localMaskTables(_ settings: DevelopSettings, exposureStops: Float, printOffset: SIMD3<Float>) throws -> LocalMaskTables {
        let key = LocalTablesKey(illuminant: settings.captureIlluminantID, referenceStops: settings.manual.referenceStops, exposureStops: exposureStops,
                                 printOffset: printOffset, paperGrade: settings.paperGrade)
        toneLock.lock(); defer { toneLock.unlock() }
        if let cached = localTables, cached.key == key { return cached.tables }
        let scene = LocalScene(referenceStops: key.referenceStops, stock: stock, settings: settings)
        guard let buffer = scene.tables.withUnsafeBytes({
            gpu.device.makeBuffer(bytes: $0.baseAddress!, length: $0.count, options: .storageModeShared)
        }) else { throw GPUError.textureAllocation }
        let made = LocalMaskTables(buffer: buffer, start: scene.start, step: scene.step, referenceOffset: scene.referenceOffset, bounds: LocalMaskBounds(scene))
        localTables = (key, made)
        localTablesBuilt += 1
        return made
    }

    private func printToneTable(_ settings: DevelopSettings) throws -> [SIMD4<Float>] {
        let key = PrintToneKey(illuminant: settings.captureIlluminantID, tone: settings.tone, ratedAt: settings.ratedAt, labBalance: settings.labBalance,
                               printExposure: settings.printExposure, paperGrade: settings.paperGrade)
        if let cached = toneLock.withLock({ printToneCache }), cached.key == key { return cached.table }
        let table = try settings.tone.table(stock: stock, settings: settings)
        toneLock.withLock { printToneCache = (key, table) }
        return table
    }

    func presenceInputs(_ frame: LinearFrame, settings: DevelopSettings, exposureStops: Float,
                        printOffset: SIMD3<Float>) throws -> PresenceRenderInputs {
        try settings.autoPresence.presence.validateSupportedVersion()
        let presence = effectivePresence(for: settings)
        guard !presence.isIdentity else { return .bypass }
        let constants = try PresenceConstants.required(presence.version)
        var inputs = PresenceRenderInputs.bypass
        let parts = PresenceAnalysis.Parts.needed(by: presence)
        if !parts.isEmpty {
            let analysis = try gpu.presenceAnalyses.analysis(of: frame, parts: parts, constants: constants)
            let weights = parts.isDisjoint(with: [.clarity, .texture]) ? nil
                : try presenceWeights(settings, constants: constants, exposureStops: exposureStops, printOffset: printOffset)
            inputs.scene = try PresenceScene.inputs(presence: presence, exposureEV: settings.manual.adjustments.exposureEV,
                                                    referenceStops: presenceReference(for: settings),
                                                    constants: constants, analysis: analysis, weights: weights)
        }
        if presence.acts(in: .print) {
            inputs.print = try PresencePrint.parameters(presence, constants: constants, stockID: stock.id)
        }
        return inputs
    }

    public func effectivePresence(for settings: DevelopSettings) -> Presence {
        stock.scenePresence?.combined(with: settings.effectivePresence) ?? settings.effectivePresence
    }

    private func presenceReference(for settings: DevelopSettings) -> Float {
        settings.effectivePresence.acts(in: .scene) ? settings.presenceReferenceStops
            : stock.scenePresenceReference ?? settings.presenceReferenceStops
    }

    func presenceWeights(_ settings: DevelopSettings, constants: PresenceConstants, exposureStops: Float,
                         printOffset: SIMD3<Float>) throws -> (tables: PresenceToneWeights, buffer: MTLBuffer) {
        let key = PresenceWeightsKey(illuminant: settings.captureIlluminantID, referenceStops: presenceReference(for: settings), exposureStops: exposureStops,
                                     printOffset: printOffset, version: constants.version, paperGrade: settings.paperGrade)
        toneLock.lock(); defer { toneLock.unlock() }
        if let cached = presenceWeightsCache, cached.key == key { return (cached.tables, cached.buffer) }
        let tables = try PresenceToneWeights(constants: constants, referenceStops: key.referenceStops, stock: stock, settings: settings)
        guard let buffer = tables.samples.withUnsafeBytes({
            gpu.device.makeBuffer(bytes: $0.baseAddress!, length: $0.count, options: .storageModeShared)
        }) else { throw GPUError.textureAllocation }
        presenceWeightsCache = (key, tables, buffer)
        presenceWeightsBuilt += 1
        return (tables, buffer)
    }

    func toneInputs(_ settings: DevelopSettings, exposureStops: Float,
                    printOffset: SIMD3<Float>) throws -> (tables: ManualToneTables, buffer: MTLBuffer)? {
        let manual = settings.manual
        guard manual.needsToneTables else { return nil }
        let a = manual.adjustments
        let key = ToneKey(illuminant: settings.captureIlluminantID, values: [a.contrast, a.highlights, a.shadows, a.whites, a.blacks],
                          referenceStops: manual.referenceStops, version: manual.version,
                          exposureStops: exposureStops, printOffset: printOffset, paperGrade: settings.paperGrade)
        toneLock.lock(); defer { toneLock.unlock() }
        if let cached = toneCache, cached.key == key { return (cached.tables, cached.buffer) }
        guard let tables = try manual.toneTables(stock: stock, settings: settings) else { return nil }
        let values = tables.global + tables.local
        guard let buffer = values.withUnsafeBytes({
            gpu.device.makeBuffer(bytes: $0.baseAddress!, length: $0.count, options: .storageModeShared)
        }) else { throw GPUError.textureAllocation }
        toneCache = (key, tables, buffer)
        return (tables, buffer)
    }
}

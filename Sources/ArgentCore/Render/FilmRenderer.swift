import Foundation
import Metal

/// A frame after the film model: display-linear light in the working primaries.
public struct RenderedFrame {
    public let image: PooledTexture
    public let gpuSeconds: Double
}

/// The render graph after the decode, as a develop records it: halation, the two LUT passes,
/// capture sharpening, grain, lab balance and the resize to the output's size. A develop made
/// under another version is made again (`Recipe.lastDevelopMatches`), as one made under other
/// decoder pins is. Bumped whenever a pass changes a develop's pixels with no change to the
/// recipe's settings or the stock's digest. 2026-10-06-1: the area resize for long-edge
/// develops, and the halation kernels rounding to the nearest half. 2026-10-07-1: capture
/// sharpening's constants chosen on the CC0 samples (docs/provenance.md). 2026-10-07-2: the
/// halation kernel weighted to the base's reflection geometry, and grain at amount 1 rather
/// than 0.6 (docs/research/film.md). 2026-10-09-1: grain generated at each cache bucket's
/// canonical pitch, so earlier renders cannot change a frame's grain. A frame with a tone step
/// (`PrintTone`) names its version too, so a develop without one keeps its version, and a frame
/// with masks names their compiler (`MaskSet.currentVersion`), and a frame with Presence its constants' version
/// (`Presence.version`), so a develop without it keeps its version. 2026-11-19-1: scene gamut
/// compression before Negative LUT log encoding, preserving extreme-color detail without a print-side mapping.
/// A develop with halation names `HalationField.currentVersion` when the renderer builds its field. A 16-bit develop names how it
/// holds its dye amounts (`DyeStorage.versionSuffix`, 32-bit floats from 2026-12-08), so an 8-bit develop keeps its version.
/// The output gamut mapping after the graph (`OutputGamut`) is not named here: the render a receipt keeps records it
/// (`Recipe.Render.outputGamut`), so a develop under another mapping is made again, and one under the clip keeps its version.
public enum RenderGraph {
    public static let version = "2026-11-19-1"

    /// A bypassed extension must not invalidate an unchanged automatic develop.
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
    /// The largest gain the tables add, in stops.
    var maximumGain: Float = 0
    /// A frame's masks that change something: then the two passes take the masked kernels (`LocalMaskPipelines`), and holding this holds
    /// the coverage. `nil` takes today's kernels, whatever the edit's mask list holds.
    var masks: LocalMaskInputs?
    /// Dehaze, Clarity and Texture: their block, weights and the decode's fields, bound by every pass that maps the scene. Holding this
    /// holds their analysis.
    var presence = PresenceSceneInputs.bypass

    /// Without tone tables: `ManualRenderSettings.regionsVersion`, identity, or Exposure alone.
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

    /// What the kernels bind for a base field or tables they do not read.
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

/// The film half of the render graph for one stock: halation, Negative LUT, capture
/// sharpening, grain, lab balance, Print LUT.
///
/// Both passes go into one command buffer per frame. The density texture between them
/// comes from the pool and returns to it as soon as the buffer has run.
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
    /// The stock's grain sigma per layer over normalized dye amounts, when it has grain.
    private let sigmaTexture: MTLTexture?
    private static let sigmaCount = 256
    /// Capture sharpening's constants: `CaptureSharpening`'s, which every render in the app uses.
    /// The measurements that choose them set others (docs/provenance.md).
    var sharpeningConstants = (sensor: CaptureSharpening.sensor, draftScaling: CaptureSharpening.draftScaling,
                               threshold: CaptureSharpening.threshold)
    /// What a gain-table Light compiler's tables depend on: the five tone controls, the reference,
    /// the compiler, the rating and the print offset. Exposure and curves do not change them.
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
    /// What `LocalScene`'s tables depend on besides the stock: the reference, the rating and the print offset, which holds lab balance
    /// and print exposure. No slider of any mask or of the panel.
    private struct LocalTablesKey: Equatable {
        let illuminant: String?
        let referenceStops: Float
        let exposureStops: Float
        let printOffset: SIMD3<Float>
        let paperGrade: PaperGrade
    }
    /// The latest masks' tables, so a slider or Amount only writes the parameter block. Built at most once a key, 182 KB and about 1 ms.
    private var localTables: (key: LocalTablesKey, tables: LocalMaskTables)?
    /// How many times this renderer has built them, to prove that a slider does not.
    private(set) var localTablesBuilt = 0
    /// The bytes the masks' tables hold on the GPU, 182 KB once a frame with masks has rendered, for the develop's memory gate.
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
    /// What Presence's tone weights depend on: the transfer's inputs and the constants' version. No slider and not Exposure.
    private struct PresenceWeightsKey: Equatable {
        let illuminant: String?
        let referenceStops: Float
        let exposureStops: Float
        let printOffset: SIMD3<Float>
        let version: String
        let paperGrade: PaperGrade
    }
    /// The latest weights and their buffer, so a slider step or an Exposure drag builds none.
    private var presenceWeightsCache: (key: PresenceWeightsKey, tables: PresenceToneWeights, buffer: MTLBuffer)?
    /// How many times this renderer has built them, to prove that a step does not.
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

    /// `frame` through the film with `settings`. With `inPlace` the print is written over the
    /// frame's own texture, which the Negative LUT has finished reading by then, and the frame
    /// must not be used again: a full-size develop then holds two frame-sized textures instead of
    /// three, 262 MB less at 33 MP, for the same pixels (tested; docs/M2-shell.md section 10).
    /// `reuseToneBase` retains the last decode and its field for interactive previews only; ignored with `inPlace`.
    ///
    /// A smart mask's seeds come from `seeds` where given, as a develop gives what its lane loaded and checked (`MaskSeeds`), and from
    /// `GPU.maskRefiner.seeds` otherwise, as the previews set it.
    ///
    /// `dyes` is how the dye amounts are held between the two passes (`DyeStorage`): half floats for a preview or an 8-bit develop,
    /// 32-bit floats for a 16-bit one, whose density texture is then twice the size and never `densities`, which is a frame's.
    ///
    /// A structural grain render may print its grain from strips, the same bits with each fine cell's grain made once rather than in
    /// every tile that reads it (`DyeCloudPrint.Strips`): two half-float strips 160 rows tall and, for a picture reduced so far that
    /// a pixel averages several fine cells, two float strips 128 rows tall, as wide as the fine grid: 2,560 or 6,656 bytes a fine
    /// column, 17.9 or 46.6 MB at a 33 MP frame's 7,008, 109 MB at most at a texture's widest (`grainStripBytes`).
    ///
    /// `grainStrips` is a develop lane's set, which the render takes its strips from, in place or not, and which keeps them for the
    /// lane's next frame (`FilmGrainStrips`); the render waits for the strip kernels' compile, which making the set started.
    ///
    /// `mayHoldGrainStrips` lets an interactive preview hold strips from the texture pool until its command buffer has completed,
    /// where they go back to the pool. It is ignored with `inPlace`, where `grainStrips` is given, while the pool keeps nothing idle
    /// (`TexturePool.keepsIdleTextures`), on a GPU whose idle pool is smaller than the strips (`GPU.maxIdlePoolBytes`), and until the
    /// strip kernels have compiled in the background, which the first render asking starts: those renders take the per-tile kernels.
    ///
    /// Neither holds strips with a `grainWindow`, a brick of a banded develop, which keeps the per-tile kernels and their bricks.
    public func render(_ frame: LinearFrame, settings: DevelopSettings, inPlace: Bool = false, reuseToneBase: Bool = false,
                       seeds: (any MaskSeedProvider)? = nil, densities: PooledTexture? = nil, grainWindow: FilmGrainWindow? = nil,
                       dyes: DyeStorage = .half, mayHoldGrainStrips: Bool = false,
                       grainStrips: FilmGrainStrips? = nil) throws -> RenderedFrame {
        try render(frame, settings: settings, inPlace: inPlace, reuseToneBase: reuseToneBase, seeds: seeds,
                   presence: nil, densities: densities, grainWindow: grainWindow, dyes: dyes,
                   grainStrips: grainStrips.map { DyeCloudPrint.Strips(holding: $0) }
                       ?? (mayHoldGrainStrips ? DyeCloudPrint.Strips() : nil))
    }

    /// The bytes of grain strips a whole-frame render of a frame `width` by `height` through `stock` with `settings` holds in a
    /// develop lane's set (`FilmGrainStrips`), as `device` allocates them, or `nil` where it holds none: no structural grain, or a
    /// frame its strips cannot print, which takes the per-tile kernels. The frame is a decode at `scale` of a picture `picture` at
    /// full size, the frame itself where `nil`. The render sizes its strips by this rule (`DyeCloudPrint.stripPlan`), and
    /// `DevelopBudget` plans a frame's grain by it: 18,153,472 bytes at a 33 MP frame's 7,008 columns, 2,560 bytes of texels a
    /// column and about 1 percent more as allocated, and 6,656 bytes a column for a picture reduced so far that a pixel averages
    /// several fine cells.
    public static func grainStripBytes(stock: Stock, settings: DevelopSettings, width: Int, height: Int, scale: Float = 1,
                                       picture: (width: Int, height: Int)? = nil, device: MTLDevice? = nil) -> Int? {
        let stock = (try? stock.resolved(processID: settings.processID, printMediumID: settings.printMediumID)) ?? stock
        guard let plan = DyeCloudPrint.stripPlan(stock: stock, settings: settings, width: width, height: height, scale: scale,
                                                 picture: picture, window: nil),
              let device = device ?? Self.sizingDevice else { return nil }
        return plan.allocatedBytes(on: device)
    }

    /// The device strips are sized on where none is given: the one every `GPU` makes its textures on.
    private static let sizingDevice = MTLCreateSystemDefaultDevice()

    private static func densityScratch(_ texture: PooledTexture?, for frame: LinearFrame, dyes: DyeStorage) -> PooledTexture? {
        texture.flatMap {
            $0 !== frame.image && $0.width == frame.width && $0.height == frame.height
                && $0.texture.pixelFormat == dyes.pixelFormat ? $0 : nil
        }
    }

    /// The same with Presence's inputs given rather than made (`presenceInputs`): a stage package's test renders its stage with fields,
    /// weights and a block it made by hand, and nothing of another package's. `grainStrips`, where given, is what the render may hold
    /// grain strips in (`mayHoldGrainStrips`), until it has completed.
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
        // The grain strips this render may hold: a develop lane's set, in place or not, and the pool's not in place; none in a window
        // (`mayHoldGrainStrips`, `grainStrips`). The lane's set is held until the render has completed, and first lets go of what
        // this render's plan does not take, before the render takes its own textures, so it never holds strips of another size
        // beside them. The plan is none without structural grain.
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
        // Grain at a develop's own pixel pitch, and a picture smaller than its develop with the grain of
        // that develop area-resized to it, so a picture and a long-edge develop at its size match
        // (docs/manual-development-validation.md, "Grain tolerance, 2026-10-16").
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

        // Capture sharpening, in the print pass before grain: the sensor's mask at this decode's
        // scale against the sensor's pixels, and for a decode Apple scaled, the mask that takes
        // its scaling's blur out, so every size looks as sharp as the full-size develop resized.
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
                // The luminance the mask sees: the print's Rec. 2020 luminance weights on the
                // layers each one prints through.
                let luma = Rec2020.luma
                printParams.lumaR = luma.x
                printParams.lumaG = luma.y
                printParams.lumaB = luma.z
            }
        }

        // The tone step: the Negative LUT pass, which has the frame's light, leaves each pixel's local base in the
        // density's alpha, and the print pass looks up its offset there.
        let toneTable = settings.tone.isActive ? try printToneTable(settings) : nil
        // The gray a burn takes colour toward, where the tone step's version follows the stock's and it is not the scene's.
        let toneGray = settings.tone.isActive ? settings.tone.stockGray(stock: stock, settings: settings) : nil
        // One command buffer for the whole render, the base field's and halation field's passes first, so the render waits once.
        guard let commandBuffer = gpu.queue.makeCommandBuffer() else { throw GPUError.noCommandQueue }
        // The scene mapping: for a gain-table Light compiler's tone controls, its tables for this
        // stock and these settings, and for Highlights and Shadows the frame's local base field, at
        // low resolution and from the frame before Exposure, so preview and file agree. The field is
        // made once here, in the render's buffer unless it is cached, and read by both the halation source and the Negative LUT pass.
        let printOffset = SIMD3(printParams.offsetR, printParams.offsetG, printParams.offsetB)
        var (scene, toneBase, toneBaseScratch, cacheToneBase) = try sceneInputs(
            frame, settings: settings, exposureStops: negativeParams.exposureStops, seeds: seeds, printOffset: printOffset,
            reuseToneBase: reuseToneBase && !inPlace, into: commandBuffer)
        // Presence's analysis is made from the untouched decode, so it is asked for before any pass writes over the frame.
        let presence = try given ?? presenceInputs(frame, settings: settings, exposureStops: negativeParams.exposureStops,
                                                   printOffset: printOffset)
        scene.presence = presence.scene

        // Halation from the frame's own light, at the field's low resolution, added before the
        // Negative LUT; the field is made from the frame whatever its size, so preview and file agree.
        // The Halation control scales the stock's strength: at 1 the stock's own, to the bit, and at 0
        // no field is made, so the render is the one without halation.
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
                // The split route applies print exposure on the paper's own log exposure, so the offset goes back to the stops it
                // was made from, through the same map; the tone table's offsets too, which with a Jacobian take the whole matrix.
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
        // The GPU reads these textures until the buffer finishes, so ARC must not hand
        // them back to the pool before then. `scene` holds a frame with masks' coverage, so a field cannot be written over under this
        // render; it lets go here (`MaskCoverage`).
        withExtendedLifetime((frame, densities, halation, halationScratch, toneBase, toneBaseScratch, scene, grainStrips)) {
            commandBuffer.waitUntilCompleted()
        }
        if let error = commandBuffer.error { throw error }
        cacheToneBase()

        return RenderedFrame(image: output, gpuSeconds: commandBuffer.gpuEndTime - commandBuffer.gpuStartTime)
    }

    /// What the Negative LUT pass and the halation source read of the scene for `frame` under `settings`, and the base field they share.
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

    /// `sceneInputs` with the base field's passes encoded into `commandBuffer` when it is not cached: the textures the field is made
    /// through, which must outlive the buffer, and what to call once it has completed (`ToneBaseField.encodeOrReuse`).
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

    /// A frame's masks ready to bind, or `nil` when none changes a pixel, so the render takes today's kernels and asks for no coverage.
    /// The coverage comes from the full-size picture wherever the frame knows it, so a preview and the develop read one field. A smart
    /// selection is refined on this frame's own decode (`MaskRefiner`): tier 1 in its slice, and tier 2 per pixel where the plan's rule
    /// says (`LocalMaskInputs.refinePerPixel`). The refinement's guide frame goes when this returns. A Follow edges stroke's measured shape
    /// is read through the same session's seeds when its brush's canvas must be laid; the session makes no guide frame for it.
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

    /// `LocalScene`'s tables for this stock and key, built once a key, as `toneInputs` builds the panel's: under the lock, so two lanes
    /// asking for one key build it once.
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

    /// The tone step's table for `settings` on this stock, from the cache when what it depends on is unchanged, as it is
    /// when a frame is rendered again at another size.
    private func printToneTable(_ settings: DevelopSettings) throws -> [SIMD4<Float>] {
        let key = PrintToneKey(illuminant: settings.captureIlluminantID, tone: settings.tone, ratedAt: settings.ratedAt, labBalance: settings.labBalance,
                               printExposure: settings.printExposure, paperGrade: settings.paperGrade)
        if let cached = toneLock.withLock({ printToneCache }), cached.key == key { return cached.table }
        // Solved outside the lock: 2 ms, and a renderer's lanes may each be on another frame.
        let table = try settings.tone.table(stock: stock, settings: settings)
        toneLock.withLock { printToneCache = (key, table) }
        return table
    }

    /// Presence for `settings` on `frame`: the scene inputs the Negative LUT pass and the halation source bind, and the print block.
    /// The decode's analysis comes from `gpu.presenceAnalyses`, made only at the first render that needs each part; the tone weights from
    /// `presenceWeights`, made only when what the transfer reads or the constants change. So a slider step fills two small blocks and
    /// builds nothing. `.bypass` while Presence is identity. A part not built yet stops the render with `PresenceError.notBuilt`.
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

    /// Presence's tone weights for `settings` on this stock, from the cache when the transfer's inputs and the constants are unchanged.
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

    /// A gain-table Light compiler's tables for `settings` on this stock, from the cache when the
    /// controls they depend on are unchanged; `nil` when the render needs none.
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

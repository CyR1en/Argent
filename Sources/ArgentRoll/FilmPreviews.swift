import ArgentCore
import CoreGraphics
import CoreImage
import CryptoKit
import Foundation
import Metal
import QuartzCore
import simd

/// Film renders of a roll's frames: at contact-sheet size for the sheet and the stock strip,
/// and at the frame view's size with the neutral raw beside them.
///
/// The raw decode is the cost: RAW 9, which takes the a7 IV's Bayer frames (`DecoderChoices`),
/// about half a second a frame at the sheet's and the frame view's sizes, RAW 8 about 110 ms
/// whatever the preview scale (docs/decoder.md section 18, docs/M2-shell.md); the in-house decoder,
/// on its route, decodes the whole frame and area-resizes it (docs/decoder.md, section 14). So each
/// frame is decoded once, to `previewLongSide` pixels, and the
/// scene-linear result is kept; a stock switch, a new thumbnail size or new settings re-run
/// only the film passes, about a millisecond on the GPU. Decodes run two at a time and the
/// film passes on every core, and both are cancelled with the task that asked for them.
/// Everything kept is keyed by the decoder that made it, so a frame from one decoder is never
/// shown as the other's, and by the raw's version (`SourceStamp`), so a raw written over or
/// replaced while its roll is open is decoded and measured again; a decode during which the raw
/// changed is not kept.
///
/// The frame view decodes its frame again at the view's own pixel size, which costs Apple's
/// decoder little more (170 ms at 2560 pixels against 154 ms at 960, measured), renders it
/// without a resize, and keeps the few frames around it. A sheet-size picture of a frame the
/// frame view is decoding waits for that decode and scales it down rather than running a
/// second decode beside it, which would slow both.
///
/// A frame is measured from the sheet's own decode alone, the direct 960-pixel decode or its copy
/// on disk, never from a frame view's decode scaled to 960, so its measurement, and the roll's
/// settled decision made from it, do not depend on which view asked for the frame first
/// (docs/research/auto/sequence-consistency.md, section 1 and stage 4). A scaled decode serves
/// pictures only. A frame whose raw cannot be decoded or whose header cannot be read is a failure
/// (`MeasurementOutcome.failed`), told apart from a request given up on.
///
/// Apple's scaled decode, RAW 8's or RAW 9's, resolves fine texture differently from its full decode
/// area-resized, which is what a develop resized to the same pixels shows. So once its film is up,
/// the frame on screen is decoded again the develop's way and that decode replaces the scaled one
/// (`refineFrame`); the in-house decoder's scaled decodes are made that way already.
///
/// A develop shares the app's memory with the previews (`isDevelopRunning`): its trim lets go what
/// they can make again, and while it runs their decodes take turns with its frames and leave nothing
/// behind them, and they keep only what is on screen. Their renders and trims are told to the turns
/// too, and what they hold, so the develop's memory gate reads the floor it starts from once they are
/// quiet (`MemoryGate`).
public final class FilmPreviews: @unchecked Sendable {
    /// Long side of the decoded linear preview: the largest contact-sheet cell is 336 points,
    /// 672 pixels on a Retina display, with room for the frame view's first paint.
    public static let previewLongSide = 960
    public static let maximumInteractiveCropDecodeSide = 4912
    /// Apple's decoder gains nothing from a third concurrent decode (measured).
    public static let concurrentDecodes = 2
    /// In-house decodes at once, of the two: each holds a full-size frame and its pyramid levels,
    /// about half a gigabyte, however small the decode.
    public static let inHouseDecodesAtOnce: Int? = 1

    /// An installed stock by its id, its own digest (`Stock.digest`), and a revision digest covering every selectable
    /// capture transform and film-look metadata so reloads invalidate stale non-native transforms too.
    private struct StockRenderKey: Hashable, Sendable {
        let id: String
        let digest: String
        let revision: String
    }

    private static func stockRevisionDigest(_ stock: Stock, baseDigest: String) -> String {
        var hasher = SHA256()
        hasher.update(data: Data(baseDigest.utf8))
        func feed(_ text: String) {
            var count = UInt32(text.utf8.count).littleEndian
            withUnsafeBytes(of: &count) { hasher.update(bufferPointer: $0) }
            hasher.update(data: Data(text.utf8))
        }
        func feedFloats(_ values: [Float]) {
            var count = UInt32(values.count).littleEndian
            withUnsafeBytes(of: &count) { hasher.update(bufferPointer: $0) }
            for value in values {
                var bits = (value == 0 ? Float(0) : value).bitPattern.littleEndian
                withUnsafeBytes(of: &bits) { hasher.update(bufferPointer: $0) }
            }
        }
        if let capture = stock.captureResponse {
            feed(capture.nativeIlluminant)
            for key in capture.illuminants.keys.sorted() {
                if let entry = capture.illuminants[key] {
                    feed(key)
                    let t = entry.matrix.transpose
                    feedFloats([t[0].x, t[0].y, t[0].z, t[1].x, t[1].y, t[1].z, t[2].x, t[2].y, t[2].z,
                                entry.targetGain.x, entry.targetGain.y, entry.targetGain.z,
                                entry.cameraGray.x, entry.cameraGray.y, entry.cameraGray.z])
                }
            }
        }
        if let optics = stock.optics {
            let t = optics.turbidity, a = optics.adjacency
            feedFloats([t.sigmaUm.x, t.sigmaUm.y, t.sigmaUm.z, t.wideWeight.x, t.wideWeight.y, t.wideWeight.z,
                        t.wideRatio, a.gain.x, a.gain.y, a.gain.z, a.radiusUm.x, a.radiusUm.y, a.radiusUm.z, a.narrowRatio])
        }
        for variant in stock.processVariants { feed("p:" + variant.id) }
        for variant in stock.printVariants {
            feed("m:" + variant.id)
            if let glare = variant.enlargerGlare { feedFloats([glare]) }
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// A stock's film passes: the installed stock (`stock`), the digest of the look they were made for, its process and
    /// print medium resolved (`Stock.resolved`), and the render graph they belong to. Switching a roll's process or print
    /// medium makes the variant's own passes, never the installed stock's tables under another name; the film format,
    /// the capture light and optics are per-render choices, which the rendered pictures key on through their settings.
    private struct RendererKey: Hashable, Sendable {
        let stock: StockRenderKey
        let resolvedDigest: String
        let renderGraphVersion: String
    }

    /// A process and print medium of an installed stock, which `resolvedStocks` keeps resolved with its digest so a
    /// render does not hash its tables again.
    private struct VariantKey: Hashable, Sendable {
        let stock: StockRenderKey
        let processID: String?
        let printMediumID: String?
    }

    private struct UncroppedFilmKey: Hashable {
        let entryID: UUID
        let stockID: String
        let stockDigest: String
        let settings: DevelopSettings
    }

    private var _stocks: [Stock]
    private var _stockDigests: [String]
    private var _stockRevisions: [String]
    /// The stocks currently loaded in this preview session. Updated dynamically via `reloadStocks(_:)`.
    public var stocks: [Stock] { renderersLock.withLock { _stocks } }

    final class LinearEntry: @unchecked Sendable {
        let id = UUID()
        let sampling: OffWindowPreviews.Sampling
        let downscaledTo: Int?
        let frame: LinearFrame
        let input: LinearFrame?
        /// The long side the decode was asked for. The result can be a few pixels short of it,
        /// from rounding and from a raw mode's trim, so requests compare against this.
        let requested: Int
        /// The raw's version before and after the decode; `nil` when it changed during it, and then
        /// nothing made from it is kept.
        let source: SourceStamp?
        /// Header read from that same version, for the noise model of a measurement.
        let info: ARWFrameInfo?
        /// The develop's own decode area-resized, which replaced a scaled decode (`refineFrame`).
        let refined: Bool
        /// A frame view's decode scaled to the sheet's size: a picture, never measured.
        let scaled: Bool
        init(_ frame: LinearFrame, requested: Int, source: SourceStamp?, info: ARWFrameInfo?, refined: Bool = false,
             scaled: Bool = false, input: LinearFrame? = nil, sampling: OffWindowPreviews.Sampling? = nil) {
            assert(frame.lens != nil)
            self.frame = frame
            self.input = input
            self.sampling = sampling ?? .scaled(side: requested, fillsSide: input != nil)
            self.downscaledTo = scaled ? requested : nil
            self.requested = requested
            self.source = source
            self.info = info
            self.refined = refined
            self.scaled = scaled
        }

        var heldBytes: Int {
            frame.width * frame.height * 8 + (input.map { $0.image === frame.image ? 0 : $0.width * $0.height * 8 } ?? 0)
        }

        var longSide: Int { max(frame.width, frame.height) }

        /// Whether this decode serves a request for `longSide` pixels scaled down from it: it
        /// was asked for at least that many, or it is the whole raw and nothing larger exists.
        func serves(_ longSide: Int) -> Bool { requested >= longSide || frame.scale >= 1 }

        /// Whether this decode is the frame view's picture at `longSide` pixels as it is, with no
        /// resize: it was asked for exactly that, or it is the whole raw and no larger than that.
        func fits(_ longSide: Int) -> Bool { requested == longSide || (frame.scale >= 1 && longSide >= self.longSide) }
    }

    private let gpu: GPU
    private let decoder: ChosenDecoder
    /// Every decode here goes through it: a raw's as `decoder` or `fullDecoder` gives it, a merged frame's merged
    /// (docs/bracket-merge-plan.md, section 5.5).
    private let frames: FrameDecoder
    /// Which decoder each file goes to; a develop shares it, so preview and file agree.
    public let decoderChoices: DecoderChoices
    /// Each stock's film passes, keyed by `(id, digest)`, made up front so a stock switch never waits for them,
    /// let go for a develop, whose sheet makes a stock's again on first use, and made again after it: their
    /// LUTs are 12 MB on the GPU a stock.
    private var renderers: [RendererKey: FilmRenderer] = [:]
    /// Under `renderersLock`: LRU order for archived (non-installed) renderers so historical revisions stay bounded.
    private var archivedRendererOrder: [RendererKey] = []
    private static let maxArchivedRenderers = 8
    /// Under `renderersLock`: each installed stock's process and print medium variants resolved so far, with their digests.
    private var resolvedStocks: [VariantKey: (stock: Stock, digest: String)] = [:]
    private var archivedResolvedOrder: [VariantKey] = []
    private static let maxArchivedResolvedStocks = 16
    private let renderersLock = NSLock()
    /// The latest stocks' and settings' `printLimits`, under `renderersLock`; a few dozen at most.
    private var printLimitsMade: [PrintLimitsKey: PrintLimits] = [:]
    private let resize: AreaResize
    private let lensStage: LensStage
    private let geometryStage: GeometryStage
    private struct LensRecord {
        var source: SourceStamp?
        var file: LensFile
        var decoder: DecoderChoice?
        var applied: [(settings: LensSettings, lens: ResolvedLensCorrection)]
    }
    private var lenses: [String: LensRecord] = [:]
    private let lensLock = NSLock()
    let decodeQueue = OperationQueue()
    private let renderQueue = OperationQueue()
    private let linear = NSCache<NSString, LinearEntry>()
    private let sceneColorEvidence: NSCache<NSString, KeptSceneLink> = {
        let cache = NSCache<NSString, KeptSceneLink>()
        cache.countLimit = 768
        return cache
    }()
    private let sceneRepeatEvidence: NSCache<NSString, KeptSceneRepeat> = {
        let cache = NSCache<NSString, KeptSceneRepeat>()
        cache.countLimit = 768
        return cache
    }()
    private let renderedImages: RenderedImageCache
    private let offWindowLane = OffWindowPreviews.Lane()
    private let patches: (any RemovalPatchSource)?
    /// The rendered pictures' budget outside a develop.
    private let renderedBytes: Int
    /// The frame view's decodes, least recently used first, at most `framesKept`, keyed like
    /// `linear`; under `lock`. A plain list rather than an `NSCache`, which may evict the entry it
    /// has just stored and so decode the frame on screen twice.
    private var frameLinear: [(key: String, entry: LinearEntry)] = []
    private let framesKept: Int
    /// The crop session's display-linear film before geometry, under `lock`.
    private var cropSessionFilm: (key: UncroppedFilmKey, texture: PooledTexture)?
    private var focusedFramePath: String?
    private var cropSessionHits = 0
    private var cropSessionMisses = 0
    private var cropSessionGeneration: UInt64 = 0
    /// The last smart masks' input picture made (`maskInputPicture`), keyed like `frameLinear`; under `lock`.
    private var maskInput: (key: String, picture: MaskInputPicture)?
    /// Smart selections' refined coverage at the overlay's sizes (`refinedSelection`), newest last, at most `refinedOverlaysKept`;
    /// under `lock`.
    private var refinedOverlays: [(key: RefinedOverlayKey, values: [UInt8])] = []
    static let refinedOverlaysKept = 4
    /// Overlay-sized refined selections made and found kept (`refinedSelection`), for the drive hook and tests; under `lock`.
    private var refinedOverlayCounts = (made: 0, kept: 0)
    /// Why the last overlay region could not be read, for the drive hook; under `lock`.
    private var regionCoverageFailure: String?
    /// The latest renders' GPU time and their whole time to a picture (the film pass, then the resize and the picture's read
    /// back), with when each ended, newest last, at most 256: for the drive hook, which reads those of a drag. Under `lock`.
    private var renderTimes: [(ended: CFTimeInterval, gpu: Double, whole: Double)] = []
    /// Makes those pictures, one at a time; made on first use, under its own lock.
    private var maskInputMaker: MaskInputPictureMaker?
    private let maskInputLock = NSLock()
    /// Taken after the decode turns' lock, never before it (`DecodeTurns`).
    private let lock = NSLock()
    /// Invalidates work started before a roll reset or develop trim, including running decodes.
    private var decodeGeneration: UInt64 = 0
    private var decodes = 0
    private var diskHits = 0
    /// Each frame's auto-development measurement, from its sheet decode, the first one made
    /// this session of each version of its raw (`measurementKey`); kept for the roll, a few bytes
    /// each. Under `lock`.
    private var analyses: [String: ExposureAnalysis] = [:]
    /// Each frame's sequence descriptor, made with its measurement from the same decode
    /// (`ExposureAnalyzer.measure`), or from the sheet's decode alone for a measurement a recipe
    /// gave (`descriptor`); 55 KB each at 64 by 43 cells, 19 MB for a roll of 340. Under `lock`.
    private var descriptors: [String: SequenceDescriptor] = [:]
    /// The sheet's decodes on disk, so a roll opened again does not decode them again.
    private let diskCache: LinearDiskCache?
    /// The raws' SHA-256, which name their decodes on disk.
    private let digests: SourceDigests
    /// The latest pending frame-size decode for each file, by path, for later requests to wait on.
    private var frameDecodes: [String: Operation] = [:]
    /// The same for the sheet's decodes: a cell and the strip ask for the selected frame at
    /// once, and the second waits for the first rather than decoding it again.
    private var sheetDecodes: [String: Operation] = [:]
    /// Decodes finished, under `lock`; a trim scheduled after one runs only if none followed.
    private var decodesFinished = 0
    /// How long the decoders keep what they hold for the next decode after the last one: the
    /// in-house decoder's mosaic and pyramid levels, about half a gigabyte, cost 6 to 22 ms a decode
    /// to make again (measured), so a burst keeps them and an idle sheet does not.
    public static let idleTrimDelay: Duration = .seconds(2)
    /// How long a frame stays on screen with its film up before its decode is refined: the decode
    /// ahead of the next frame, about 170 ms, goes first, and a frame passed through on the arrow
    /// keys is never refined (decision; docs/manual-development-validation.md, "Apple-decoded
    /// previews, 2026-10-16").
    public static let refineSettle: Duration = .milliseconds(300)
    /// The rendered pictures kept while a develop runs: the frame view's film, neutral raw and Auto
    /// picture are 13 MB each at 2227 pixels, and frames opened during a develop kept theirs, 0.1 GB
    /// over ten frames, under the develop's frames (docs/manual-development-validation.md, "Develops
    /// started with the frame view open").
    public static let developRenderedBytes = 64 << 20
    /// The masks' coverage kept while a develop runs: one array of 16 masks on a 3:2 frame, 89 MB, so a slider on the frame on screen
    /// bakes nothing, where the default keeps two for a drag beside a render in flight. The memory gate counts it (`heldBytes`).
    public static let developMaskFieldBytes = MaskFieldCache.defaultMaximumBytes / 2
    /// Smart masks' coefficients kept while a develop runs: one decode's three, 11 MB, so a slider on the frame on screen rebuilds
    /// nothing; the default keeps two decodes', the frame view's scaled decode and its refined one.
    public static let developRefinerBytes = MaskRefiner.defaultMaximumBytes / 2
    /// Removals' patches kept on the GPU while a develop runs: two of the model's largest, 24 MB each, or ten of 640 by 640, so
    /// a Lens slider on the frame on screen uploads none again; the default keeps the frames' around it too. The memory gate
    /// counts them (`heldBytes`).
    public static let developPatchBytes = LensStage.defaultKeptPatchBytes / 2

    /// Apple's decoder as a develop runs it, a Core Image context a decode, for `refineFrame`.
    private let fullDecoder: AppleRawDecoder
    /// The turns every decode here takes with a develop's frames while one runs; the model hands it to
    /// its developer, whose memory gate keeps the frames' side.
    public let decodeTurns = DecodeTurns()
    /// One refinement at a time, behind the decodes the frame view waits for.
    private let refineQueue = OperationQueue()
    /// Under `lock`: refinement on (the drive hook turns it off to measure), paused for a develop,
    /// and what it has done.
    private var refines = true
    private var refinementPaused = false
    private var refinementsStarted = 0, refinementsInstalled = 0, refinementsDropped = 0
    /// Under `lock`: RAW 9's decode tile size for refinements and removal inputs, kept in step with
    /// the next develop's memory target (`DevelopBudget.learnedDecodeTile(forMemoryTarget:)`), and a
    /// generation bumped whenever it changes so in-flight RAW 9 refinements and renders from another
    /// tile are dropped.
    private var _learnedDecodeTile: Int?
    private var learnedTileGeneration: UInt64 = 0
    /// Under `lock`: the decode tile size recorded on the last `removalInput` decode, for tests.
    private var _lastRemovalInputTile: Int?
    var lastRemovalInputTile: Int? { lock.withLock { _lastRemovalInputTile } }
    /// Told as decodes, refinements, renders and trims begin and end, for the drive hook's memory
    /// timeline; under `observerLock`.
    private var observer: (@Sendable (String) -> Void)?
    private let observerLock = NSLock()

    /// `linearCacheBytes` holds the decoded previews, 7 MB each at 960 by 640 (about 70
    /// frames at the default). `filmCacheBytes` and `frameImageBytes` together bound all
    /// rendered images, with a hard maximum of 256 MiB. The frame view keeps its
    /// last `framesKept` decodes, the frame on screen, the one decoded ahead and the one just
    /// left: 26 MB each at 2190 by 1460, 77 MB at 3800 by 2533. Its renders share the rendered
    /// image budget, 15 MB each at 2190 by 1460. `decoderChoices` says which decoder each file goes to;
    /// `inHouseDecodesAtOnce` bounds the in-house decodes among the `concurrentDecodes`. `digests`
    /// gives the raws' SHA-256 for the disk cache. `learnedDecodeTile` is RAW 9's develop tile size
    /// for refinements and removal inputs.
    public init(stocks: [Stock], linearCacheBytes: Int = 512 << 20, filmCacheBytes: Int = 192 << 20,
                framesKept: Int = 3, frameImageBytes: Int = 128 << 20, diskCache: LinearDiskCache? = nil,
                decoderChoices: DecoderChoices = DecoderChoices(),
                inHouseDecodesAtOnce: Int? = FilmPreviews.inHouseDecodesAtOnce, digests: SourceDigests = .shared,
                patches: (any RemovalPatchSource)? = nil,
                learnedDecodeTile: Int? = RollDeveloper.learnedDecodeTile) throws {
        self._stocks = stocks
        let stockDigests = stocks.map(\.digest)
        self._stockDigests = stockDigests
        self._stockRevisions = zip(stocks, stockDigests).map { Self.stockRevisionDigest($0, baseDigest: $1) }
        self.diskCache = diskCache
        self.digests = digests
        self.patches = patches
        self.decoderChoices = decoderChoices
        self._learnedDecodeTile = learnedDecodeTile
        renderedBytes = RenderedImageCache.budget(filmBytes: filmCacheBytes, frameBytes: frameImageBytes)
        renderedImages = RenderedImageCache(byteLimit: renderedBytes)
        // Its own GPU context, so the sheet's small textures never mix with a develop's
        // full-size ones, and a small idle pool, since evicted previews recycle into it.
        let gpu = try GPU(maxIdlePoolBytes: 64 << 20)
        self.gpu = gpu
        // Every Apple decode in a Core Image context of its own: one rendered through a shared context
        // makes a later decode in a context of its own, as the frame view's refinement, 1.6 to 3.2 times
        // as slow while that shared context lives (measured, docs/decoder.md section 18), at no cost to
        // the sheet's own decodes.
        decoder = ChosenDecoder(gpu: gpu, choices: decoderChoices, contextPerDecode: true, inHouseAtOnce: inHouseDecodesAtOnce)
        fullDecoder = AppleRawDecoder(gpu: gpu, contextPerDecode: true)
        frames = FrameDecoder(gpu: gpu, digests: digests)
        // Compiled here, on one thread: the shader library compiles lazily and is not thread-safe.
        _ = try gpu.shaderLibrary()
        resize = try AreaResize(gpu: gpu)
        // The removals' pixels, which the stage composites before its warp (docs/remove-plan.md, section 4.3).
        lensStage = try LensStage(gpu: gpu, patches: patches)
        geometryStage = try GeometryStage(gpu: gpu)
        linear.totalCostLimit = linearCacheBytes
        self.framesKept = max(1, framesKept)
        decodeQueue.maxConcurrentOperationCount = Self.concurrentDecodes
        decodeQueue.qualityOfService = .userInitiated
        decodeQueue.name = "Argent film previews: decode"
        renderQueue.maxConcurrentOperationCount = ProcessInfo.processInfo.activeProcessorCount
        renderQueue.qualityOfService = .userInitiated
        renderQueue.name = "Argent film previews: render"
        refineQueue.maxConcurrentOperationCount = 1
        refineQueue.qualityOfService = .utility
        refineQueue.name = "Argent film previews: refine"
        try prepareStocks()
        decodeTurns.previewsHeld = { [weak self] in self?.heldBytes ?? 0 }
    }

    /// Where smart masks' seeds come from (`MaskRefiner.seeds`): the app's store of pinned rasters. A frame with a smart mask that
    /// changes a pixel refuses while there is none, as one whose seed the store does not hold does (`MaskRefinerError`).
    public var maskSeeds: MaskSeedProvider? {
        get { gpu.maskRefiner.seeds }
        set { gpu.maskRefiner.seeds = newValue }
    }

    /// Raw decodes run so far, for tests and the log.
    public var decodeCount: Int { lock.withLock { decodes } }

    /// Corrections resolved so far, for tests.
    var lensCount: Int { lensLock.withLock { lenses.count } }

    /// Sheet decodes read back from the disk cache instead, for tests and the log.
    public var diskHitCount: Int { lock.withLock { diskHits } }

    /// Actual retained rendered pixel storage, counted by bytesPerRow × height.
    public var renderedCacheBytes: Int { renderedImages.storedBytes }
    public var renderedCacheCount: Int { renderedImages.count }
    public var renderedCacheLimit: Int { renderedImages.byteLimit }

    /// Prefer the displayed frame and its automatic comparison over nonvisible pictures.
    /// Moving away releases its adjusted full-size image; sheet-size thumbnails remain LRU.
    public func setFocusedFrame(_ frame: Frame?) {
        let next = frame?.url.path
        lock.withLock {
            if focusedFramePath != next {
                focusedFramePath = next
                invalidateCropSession()
            }
        }
        renderedImages.focus(on: next)
    }

    public func clearCropSession() { lock.withLock { invalidateCropSession() } }

    var cropSessionStatistics: (hits: Int, misses: Int) { lock.withLock { (cropSessionHits, cropSessionMisses) } }
    var hasCropSessionFilm: Bool { lock.withLock { cropSessionFilm != nil } }

    /// Called under `lock` so an in-flight film pass cannot restore the cleared texture.
    private func invalidateCropSession() {
        cropSessionFilm = nil
        cropSessionGeneration &+= 1
    }

    /// The frame view's decode size for a picture whose longer side is `pixels` on screen: the
    /// same, so the film is rendered at the picture's own pixels from a decode of them. A decode
    /// rounded up to a multiple of 512 and the render area-resized to the window kept only 0.78
    /// to 0.87 of the develop's amplitude in the finest detail (docs/M3-auto.md, section 11).
    public static func frameDecodeSide(forPixels pixels: Int) -> Int { max(1, pixels) }

    public static func frameDecodeSide(forPixels pixels: Int, geometry: GeometrySettings, cropped: Bool = true,
                                       sourceAspect: Double = 1.5, maximumSide: Int = maximumInteractiveCropDecodeSide) -> Int {
        let requested = max(1, pixels)
        let cap = max(requested, maximumSide)
        guard cropped, !geometry.crop.isFull, requested < cap else { return requested }
        let aspect = sourceAspect.isFinite && sourceAspect > 0 ? sourceAspect : 1.5
        let canvasAspect = geometry.orientation.swapsAxes ? 1 / aspect : aspect
        let wo = canvasAspect >= 1 ? 1 : canvasAspect
        let ho = canvasAspect >= 1 ? 1 / canvasAspect : 1
        let fraction = max(Double(geometry.crop.width) * wo, Double(geometry.crop.height) * ho)
        guard fraction > 0, fraction < 1 else { return requested }
        let scaled = Int(exactly: ceil(Double(requested) / fraction)) ?? cap
        return max(requested, min(scaled, cap))
    }

    public static func sourceAspect(for frame: Frame) -> Double {
        frame.info.isPortrait ? 2.0 / 3.0 : 3.0 / 2.0
    }

    public static func frameDecodeSide(forPixels pixels: Int, frame: Frame, geometry: GeometrySettings, cropped: Bool = true,
                                       maximumSide: Int = maximumInteractiveCropDecodeSide) -> Int {
        frameDecodeSide(forPixels: pixels, geometry: geometry, cropped: cropped,
                        sourceAspect: sourceAspect(for: frame), maximumSide: maximumSide)
    }

    /// The frame view's decode of a frame `longSide` pixels long. It fills them: a lossless S
    /// frame's trim would otherwise leave it a few pixels short, to be stretched on screen, and
    /// it shows the file's own area, lying where the file's pixels do (`RawMode.filled`).
    public static func frameDecodeOptions(longSide: Int) -> DecodeOptions {
        var options = DecodeOptions()
        options.maxLongSide = longSide
        options.fillsMaxLongSide = true
        return options
    }

    private func lens(_ frame: Frame, _ source: SourceStamp?, _ settings: LensSettings) -> ResolvedLensCorrection {
        let path = frame.url.path
        let kept = lensLock.withLock { lenses[path] }
        let file = kept.flatMap { $0.source == source ? $0.file : nil } ?? LensFile(reading: frame.baseURL)
        return lensLock.withLock {
            if lenses[path]?.source != source || lenses[path] == nil {
                lenses[path] = LensRecord(source: source, file: file, decoder: nil, applied: [])
            }
            if let index = lenses[path]!.applied.firstIndex(where: { $0.settings == settings }) {
                let found = lenses[path]!.applied.remove(at: index)
                lenses[path]!.applied.append(found)
                return found.lens
            }
            let made = LensResolver.resolve(lenses[path]!.file, settings: settings)
            lenses[path]!.applied.append((settings, made))
            if lenses[path]!.applied.count > 4 { lenses[path]!.applied.removeFirst() }
            return made
        }
    }

    public func lensCorrection(for frame: Frame, settings: LensSettings) -> ResolvedLensCorrection? {
        guard let source = SourceStamp.of(frame.url) else { return nil }
        return lens(frame, source, settings)
    }

    public func lensFile(for frame: Frame) async -> LensFile? {
        await Task.detached { [self] in
            guard let source = SourceStamp.of(frame.url) else { return nil }
            _ = lens(frame, source, .default)
            return lensLock.withLock { lenses[frame.url.path]?.file }
        }.value
    }

    /// The raw's path, version, decoder and scene identity.
    private static func key(_ frame: Frame, _ source: SourceStamp?, _ decoder: DecoderChoice,
                            _ lens: ResolvedLensCorrection?) -> String {
        "\(frame.url.path)|\(source?.key ?? "none")|\(decoder.rawValue)|\(lens?.digest ?? "no-scene")"
    }

    /// Resolves the scene identity for background work such as the smart masks' picture.
    func key(_ frame: Frame, lens: LensSettings) -> String {
        let source = SourceStamp.of(frame.url)
        return Self.key(frame, source, decoderChoices.choice(for: frame), self.lens(frame, source, lens))
    }

    private func cachedKey(_ frame: Frame, lens settings: LensSettings) -> String {
        let source = SourceStamp.of(frame.url)
        guard let kept = lensLock.withLock({ lenses[frame.url.path] }), kept.source == source,
              let decoder = kept.decoder else { return Self.key(frame, source, .apple, nil) }
        return Self.key(frame, source, decoder, lens(frame, source, settings))
    }

    /// The key of what is kept of `frame` made from `entry`, by the decoder that made it, which is
    /// Apple's where the in-house decoder failed. Kept with the correction for synchronous lookups.
    private func keepKey(_ frame: Frame, madeFrom entry: LinearEntry) -> String {
        let key = Self.key(frame, entry.source, DecoderChoice.of(entry.frame), entry.frame.lens)
        lensLock.withLock {
            if let kept = lenses[frame.url.path], kept.source == entry.source { lenses[frame.url.path]?.decoder = DecoderChoice.of(entry.frame) }
        }
        return key
    }

    /// The key of a measurement of `frame`'s raw at version `source`.
    private static func measurementKey(_ frame: Frame, _ source: SourceStamp) -> String { "\(frame.url.path)|\(source.key)" }

    private func stockEntry(_ index: Int) -> (stock: Stock, digest: String)? {
        renderersLock.withLock {
            guard _stocks.indices.contains(index) else { return nil }
            return (_stocks[index], _stockDigests[index])
        }
    }

    /// Replaces the loaded stock list in place (e.g. after a user stock is created, edited, or deleted).
    /// Only renderers, print limits, and rendered pictures for removed, digest-changed, or re-indexed stocks
    /// are dropped; decoded linear RAWs, measurements, and unchanged stocks' GPU resources stay warm.
    public func reloadStocks(_ newStocks: [Stock]) {
        let newDigests = newStocks.map(\.digest)
        let newRevisions = zip(newStocks, newDigests).map { Self.stockRevisionDigest($0, baseDigest: $1) }
        let newKeys = Set(zip(newStocks, zip(newDigests, newRevisions)).map {
            StockRenderKey(id: $0.0.id, digest: $0.1.0, revision: $0.1.1)
        })
        let newIndexByID = Dictionary(uniqueKeysWithValues: newStocks.enumerated().map { ($0.element.id, $0.offset) })
        let invalidatedIDs: Set<String> = renderersLock.withLock {
            var staleIDs: Set<String> = []
            for (oldIndex, oldStock) in _stocks.enumerated() {
                let oldKey = StockRenderKey(id: oldStock.id, digest: _stockDigests[oldIndex], revision: _stockRevisions[oldIndex])
                if !newKeys.contains(oldKey) || newIndexByID[oldStock.id] != oldIndex {
                    staleIDs.insert(oldStock.id)
                }
            }
            _stocks = newStocks
            _stockDigests = newDigests
            _stockRevisions = newRevisions
            renderers = renderers.filter { newKeys.contains($0.key.stock) }
            archivedRendererOrder.removeAll()
            resolvedStocks = resolvedStocks.filter { newKeys.contains($0.key.stock) }
            archivedResolvedOrder.removeAll()
            let retainedIDs = Set(newStocks.map(\.id)).subtracting(staleIDs)
            printLimitsMade = printLimitsMade.filter { retainedIDs.contains($0.key.stockID) }
            return staleIDs
        }
        renderedImages.removeImages(forStockIDs: invalidatedIDs)
        clearCropSession()
    }

    /// The key of a render of the decode kept under `decode`, refined or not.
    private func filmKey(_ decode: String, _ stock: Int, _ entry: (stock: Stock, digest: String),
                         _ settings: DevelopSettings, _ space: OutputSpace,
                         _ maxPixelSize: Int, frameSized: Bool = false, refined: Bool = false,
                         cropped: Bool = true) -> RenderedImageKey {
        .film(decode, stock: stock, stockID: entry.stock.id, stockDigest: entry.digest, settings: settings, space: space,
              pixels: maxPixelSize, frameSized: frameSized, refined: refined, cropped: cropped,
              familyDecode: decode.lastIndex(of: "|").map { String(decode[..<$0]) })
    }

    private func neutralKey(_ decode: String, space: OutputSpace, pixels: Int, refined: Bool = false,
                            geometry: GeometrySettings = .identity, cropped: Bool = true) -> RenderedImageKey {
        .neutral(decode, space: space, pixels: pixels, refined: refined, geometry: geometry, cropped: cropped,
                 familyDecode: decode.lastIndex(of: "|").map { String(decode[..<$0]) })
    }

    /// The render if it is already made.
    public func cachedFilm(_ frame: Frame, stock: Int, stockOverride: (stock: Stock, digest: String)? = nil,
                           settings: DevelopSettings, space: OutputSpace,
                           maxPixelSize: Int) -> CGImage? {
        guard let stockInfo = stockOverride ?? stockEntry(stock) else { return nil }
        return renderedImages.image(for: filmKey(cachedKey(frame, lens: settings.lens), stock, stockInfo, settings, space, maxPixelSize))
    }

    /// Whether the frame's raw is already decoded, so a render needs no decode.
    public func hasLinearPreview(_ frame: Frame, lens: LensSettings) -> Bool {
        linear.object(forKey: cachedKey(frame, lens: lens) as NSString) != nil
    }

    /// The frame through `stocks[stock]` with `settings`, upright, its longer side at most
    /// `maxPixelSize`, in `space`, the colour space a develop is to write, so the picture shows the
    /// colours the file will hold. `nil` when the raw cannot be decoded or the task was cancelled first.
    ///
    /// `frameViewSide`, for the frame the frame view is showing, is the frame view's decode
    /// size: the picture then comes from the frame view's decode, scaled down, so the two
    /// requests share one decode whichever comes first. A frame view smaller than the sheet's
    /// decode is not shared, so the sheet's decode keeps its size. The scaled decode is a
    /// picture only: the frame's measurement is always the sheet's own (`measure`).
    public func film(_ frame: Frame, stock: Int, stockOverride: (stock: Stock, digest: String)? = nil,
                     settings: DevelopSettings, space: OutputSpace, maxPixelSize: Int,
                     priority: Operation.QueuePriority = .normal, frameViewSide: Int? = nil) async -> CGImage? {
        guard !Task.isCancelled, let stockInfo = stockOverride ?? stockEntry(stock) else { return nil }
        let generation = lock.withLock { decodeGeneration }
        let requestedKey = filmKey(cachedKey(frame, lens: settings.lens), stock, stockInfo, settings, space, maxPixelSize)
        let ticket = renderedImages.beginRequest(for: requestedKey)
        if let cached = renderedImages.image(for: requestedKey, ticket: ticket) { return isCurrentDecode(generation) ? cached : nil }
        guard let preview = await linearPreview(frame, lens: settings.lens, priority: priority, frameViewSide: frameViewSide, generation: generation),
              !Task.isCancelled, isCurrentDecode(generation), renderedImages.isCurrent(ticket) else { return nil }
        // Kept under the decoder that made it.
        let key = filmKey(keepKey(frame, madeFrom: preview), stock, stockInfo, settings, space, maxPixelSize)
        return await QueuedWork.runStoppable(on: renderQueue, priority: priority, prepare: { operation in
            self.renderedImages.attach(operation, to: ticket)
        }) { [self] stopped in
            guard !stopped(), isCurrentDecode(generation), renderedImages.isCurrent(ticket) else { return nil }
            if let cached = renderedImages.image(for: key, ticket: ticket) { return cached }
            note("sheet-render \(frame.name) \(maxPixelSize) +")
            decodeTurns.beginRender()
            defer {
                decodeTurns.endRender()
                note("sheet-render \(frame.name) \(maxPixelSize) -")
            }
            guard let renderer = try? renderer(for: stockInfo, settings: settings),
                  let image = try? render(preview.frame, with: renderer, settings: settings, space: space, maxPixelSize: maxPixelSize)
            else { return nil }
            guard !stopped(), isCurrentDecode(generation), renderedImages.isCurrent(ticket) else { return nil }
            if let source = preview.source, SourceStamp.of(frame.url) == source {
                let scene = settings.manual.adjustments.masks.isEmpty ? nil : OffWindowPreviews.Scene(preview)
                renderedImages.store(image, for: key, ticket: ticket, scene: scene)
            }
            return image
        }
    }

    /// Renders an uninstalled LUT import for its sheet's preview (`uninstalledStockPreview`).
    public func importPreview(_ frame: Frame, stock: Stock, space: OutputSpace, pixels: Int) async throws -> CGImage? {
        let labBalance = RollControls(labBalance: .neutral).settings(for: stock).labBalance
        let settings = DevelopSettings(labBalance: labBalance, grain: stock.grain == nil ? 0 : 1,
                                       halation: stock.halation != nil, sharpen: true)
        return try await uninstalledStockPreview(frame, stock: stock, settings: settings, space: space, pixels: pixels)
    }

    /// `frame` through a stock that is not installed, for the sheet that is making it: upright, its longer side `pixels`, the
    /// picture's own size on screen, or the raw's own if that is smaller. Rendered at those pixels from the frame view's decode of
    /// them, as the frame view's film is (`frameFilm`), so the sheet's picture is as sharp as the frame view's, and that decode's
    /// refinement (`refineFrame`) reaches it. A fixed 800 pixels from the contact sheet's 960-pixel decode would be stretched
    /// by the Stock Builder's pane, 946 pixels wide on a 2x display and three times that at its full zoom. Enrolled in neither
    /// the stock registry nor the rendered pictures.
    public func uninstalledStockPreview(_ frame: Frame, stock: Stock, settings: DevelopSettings,
                                         space: OutputSpace, pixels: Int) async throws -> CGImage? {
        let generation = lock.withLock { decodeGeneration }
        let decodeSide = Self.frameDecodeSide(forPixels: pixels, frame: frame, geometry: settings.geometry)
        guard let entry = await frameDecode(frame, lens: settings.lens, longSide: decodeSide,
                                           priority: .high, generation: generation),
              !Task.isCancelled, isCurrentDecode(generation) else { return nil }
        let result: Result<CGImage, Error>? = await QueuedWork.runStoppable(on: renderQueue, priority: .high) { [self] stopped in
            guard !stopped(), isCurrentDecode(generation) else { return nil }
            decodeTurns.beginRender()
            defer { decodeTurns.endRender() }
            return Result {
                let film = (try? stock.resolved(processID: settings.processID, printMediumID: settings.printMediumID)) ?? stock
                let renderer = try FilmRenderer(gpu: gpu, stock: film)
                return try render(entry.frame, with: renderer, settings: settings, space: space, maxPixelSize: pixels)
            }
        }
        guard !Task.isCancelled, isCurrentDecode(generation) else { return nil }
        return try result?.get()
    }

    // MARK: Auto development

    /// What measuring a frame came to (`measure`).
    public enum MeasurementOutcome: Sendable, Equatable {
        /// Measured from its sheet decode, with the descriptor made from the same decode; none for a
        /// measurement a recipe gave (`seedAnalysis`) until one is asked for (`descriptor`).
        case measured(FrameMeasurement, SequenceDescriptor?)
        /// The raw at this version, `nil` when the file is gone, could not be decoded or its header
        /// read: measured again it would fail again, until the raw changes.
        case failed(SourceStamp?)
        /// Given up on before an answer: the caller was cancelled, a roll reset or a develop's trim
        /// let the work go, or the raw changed while it was decoded. Nothing is known of the frame.
        case stopped
    }

    /// The frame's auto-development measurement with the version of the raw it was made from, if
    /// it has been made of its raw as it is now.
    public func cachedMeasurement(_ frame: Frame) -> FrameMeasurement? {
        guard let source = SourceStamp.of(frame.url) else { return nil }
        return lock.withLock { analyses[Self.measurementKey(frame, source)] }.map { FrameMeasurement(analysis: $0, source: source) }
    }

    /// The frame's sequence descriptor from its sheet decode, if made of its raw as it is now.
    public func cachedDescriptor(_ frame: Frame) -> SequenceDescriptor? {
        guard let source = SourceStamp.of(frame.url) else { return nil }
        return lock.withLock { descriptors[Self.measurementKey(frame, source)] }
    }

    /// The frame's auto-development measurement, from its sheet decode alone: read from memory or
    /// disk, or decoded. `nil` when the raw cannot be decoded, changes while it is, or the task was
    /// cancelled first; `measure` tells these apart.
    public func analysis(_ frame: Frame, priority: Operation.QueuePriority = .normal) async -> ExposureAnalysis? {
        await measurement(frame, priority: priority)?.analysis
    }

    /// The same, with the version of the raw it was made from.
    public func measurement(_ frame: Frame, priority: Operation.QueuePriority = .normal) async -> FrameMeasurement? {
        guard case .measured(let measured, _) = await measure(frame, priority: priority) else { return nil }
        return measured
    }

    /// Measures the frame from its sheet decode, the direct decode at `previewLongSide` or its copy on
    /// disk, decoding it if need be, and never from a frame view's decode: its measurement and
    /// descriptor, or why there is none.
    public func measure(_ frame: Frame, priority: Operation.QueuePriority = .normal) async -> MeasurementOutcome {
        guard !Task.isCancelled else { return .stopped }
        let generation = lock.withLock { decodeGeneration }
        if let known = cachedMeasurement(frame) {
            let key = Self.measurementKey(frame, known.source)
            return lock.withLock { decodeGeneration == generation ? .measured(known, descriptors[key]) : .stopped }
        }
        let decode = await sheetDecode(frame, lens: .default, priority: priority, generation: generation, measuring: true)
        guard !Task.isCancelled, isCurrentDecode(generation) else { return .stopped }
        switch decode {
        case .stopped:
            return .stopped
        case .failed(let source):
            return SourceStamp.of(frame.url) == source ? .failed(source) : .stopped
        case .decoded(let entry):
            guard let source = entry.source, SourceStamp.of(frame.url) == source else { return .stopped }
            let key = Self.measurementKey(frame, source)
            return lock.withLock {
                guard decodeGeneration == generation, let analysis = analyses[key] else { return .stopped }
                return .measured(FrameMeasurement(analysis: analysis, source: source), descriptors[key])
            }
        }
    }

    /// The frame's sequence descriptor, from its sheet decode, made from that decode if need be for a
    /// frame whose measurement a recipe gave (`seedAnalysis`), its measurement left as it is. `nil`
    /// when the raw cannot be decoded, changes while it is, or the task was cancelled first.
    public func descriptor(_ frame: Frame, priority: Operation.QueuePriority = .normal) async -> SequenceDescriptor? {
        guard !Task.isCancelled else { return nil }
        let generation = lock.withLock { decodeGeneration }
        if let known = cachedDescriptor(frame) { return isCurrentDecode(generation) ? known : nil }
        guard case .decoded(let entry) = await sheetDecode(frame, lens: .default, priority: priority, generation: generation, measuring: true),
              !Task.isCancelled, isCurrentDecode(generation), let source = entry.source, let info = entry.info,
              SourceStamp.of(frame.url) == source else { return nil }
        let key = Self.measurementKey(frame, source)
        if let made = lock.withLock({ descriptors[key] }) { return made }
        let described = await QueuedWork.run(on: renderQueue, priority: priority) { Self.describe(entry.frame, info: info, clipFloorStops: FrameDecoder.clipFloorStops(of: frame)) }
        guard let described, SourceStamp.of(frame.url) == source else { return nil }
        return lock.withLock {
            guard decodeGeneration == generation else { return nil }
            if descriptors[key] == nil { descriptors[key] = described }
            return descriptors[key]
        }
    }

    /// The descriptor `ExposureAnalyzer.measure` makes of `decoded`, from the same grid, without
    /// measuring it again.
    private static func describe(_ decoded: LinearFrame, info: ARWFrameInfo, clipFloorStops: Float) -> SequenceDescriptor {
        let noise = DecodedNoise.appleDecode(model: info.model, iso: info.iso, pins: decoded.pins)
        return SequenceDescriptor(grid: ExposureAnalyzer.grid(pixels: ExposureAnalyzer.pixels(of: decoded.texture),
                                                              width: decoded.width, height: decoded.height, noise: noise,
                                                              clipFloorStops: clipFloorStops), noise: noise)
    }

    /// Sets a frame's measurement from its recipe, checked against the raw at version `source`,
    /// so a roll developed before is printed as it was then. A measurement made this session is
    /// not replaced, and a raw no longer at that version is measured again.
    public func seedAnalysis(_ analysis: ExposureAnalysis, for frame: Frame, source: SourceStamp) {
        guard analysis.isCurrent else { return }
        let key = Self.measurementKey(frame, source)
        lock.withLock { if analyses[key] == nil { analyses[key] = analysis } }
    }

    // MARK: The frame view

    /// The frame view's film render, if it is already made at this size: the one from a refined
    /// decode first, kept or not, since it is the develop's own picture (`refineFrame`).
    public func cachedFrameFilm(_ frame: Frame, stock: Int, stockOverride: (stock: Stock, digest: String)? = nil,
                                settings: DevelopSettings, space: OutputSpace,
                                pixels: Int, cropped: Bool = true) -> CGImage? {
        guard let stockInfo = stockOverride ?? stockEntry(stock) else { return nil }
        let decode = cachedKey(frame, lens: settings.lens)
        return renderedImages.image(for: filmKey(decode, stock, stockInfo, settings, space, pixels,
                                                  frameSized: true, refined: true, cropped: cropped))
            ?? renderedImages.image(for: filmKey(decode, stock, stockInfo, settings, space, pixels, frameSized: true, cropped: cropped))
    }

    /// The frame view's neutral raw, if it is already made at this size, the refined one first.
    public func cachedFrameNeutral(_ frame: Frame, lens: LensSettings, space: OutputSpace, pixels: Int,
                                   geometry: GeometrySettings = .identity, cropped: Bool = true) -> CGImage? {
        let decode = cachedKey(frame, lens: lens)
        return renderedImages.image(for: neutralKey(decode, space: space, pixels: pixels, refined: true, geometry: geometry, cropped: cropped))
            ?? renderedImages.image(for: neutralKey(decode, space: space, pixels: pixels, geometry: geometry, cropped: cropped))
    }

    /// Whether `image` is the frame view's film of `frame` rendered from a refined decode, for the
    /// drive hook's measurements.
    public func isRefinedFrameFilm(_ image: CGImage, frame: Frame, stock: Int, stockOverride: (stock: Stock, digest: String)? = nil,
                                   settings: DevelopSettings, space: OutputSpace,
                                   pixels: Int, cropped: Bool = true) -> Bool {
        guard let stockInfo = stockOverride ?? stockEntry(stock) else { return false }
        let decode = cachedKey(frame, lens: settings.lens)
        return renderedImages.image(for: filmKey(decode, stock, stockInfo, settings, space, pixels,
                                                  frameSized: true, refined: true, cropped: cropped)) === image
    }

    /// Compiles the brush's library, Follow edges' and the refiner's kernels off the caller's thread, for the Masks tab's opening: they are the slowest
    /// compiles the masks have (0.5, 1.7 and about 0.6 s on a cold compile cache, measured), and a press waits for the first two and a Follow edges
    /// stroke's release for the last. A few milliseconds once the system's compile cache holds them, as it does from the second launch on (measured).
    public func prepareMaskKernels() async {
        let cache = gpu.maskFields, refiner = gpu.maskRefiner
        await Task.detached(priority: .userInitiated) {
            try? cache.prepareBrushLibrary()
            try? cache.prepareFollowEdges()
            try? refiner.prepare()
        }.value
    }

    /// Holds the frame view's decode of `frame` for `pixels`, made if it was let go while its film stayed (a film outlives its decode, so a frame seen
    /// earlier can show its film with no decode held): what a brush needs, whose press refuses without it (`brushPicture`). No-op when one is held.
    public func holdFrameDecode(_ frame: Frame, lens: LensSettings, pixels: Int) async {
        guard peekFrameEntry(cachedKey(frame, lens: lens)) == nil else { return }
        let generation = lock.withLock { decodeGeneration }
        _ = await frameDecode(frame, lens: lens, longSide: Self.frameDecodeSide(forPixels: pixels), priority: .veryHigh, generation: generation)
    }

    /// `holdFrameDecode`, begun and not waited for.
    public func wantFrameDecode(_ frame: Frame, lens: LensSettings, pixels: Int) { Task { await holdFrameDecode(frame, lens: lens, pixels: pixels) } }

    /// Whether the frame view keeps a decode of `frame` for `pixels`, without marking it used.
    public func keepsFrameDecode(_ frame: Frame, lens: LensSettings, pixels: Int) -> Bool {
        peekFrameEntry(cachedKey(frame, lens: lens))?.fits(Self.frameDecodeSide(forPixels: pixels)) == true
    }

    /// Whether the frame is decoded for a frame view `pixels` wide, so its film is a render away.
    public func hasFrameDecode(_ frame: Frame, lens: LensSettings, pixels: Int) -> Bool {
        frameEntry(cachedKey(frame, lens: lens))?.fits(Self.frameDecodeSide(forPixels: pixels)) == true
    }

    /// Whether the frame view's decode of `frame` for `pixels` is the refined one, the develop's own
    /// decode area-resized (`refineFrame`).
    public func isFrameDecodeRefined(_ frame: Frame, lens: LensSettings, pixels: Int,
                                     geometry: GeometrySettings = .identity, cropped: Bool = true,
                                     maximumDecodeSide: Int? = nil) -> Bool {
        guard let entry = peekFrameEntry(cachedKey(frame, lens: lens)) else { return false }
        let decodeSide = Self.frameDecodeSide(forPixels: pixels, frame: frame, geometry: geometry, cropped: cropped,
                                              maximumSide: maximumDecodeSide ?? Self.maximumInteractiveCropDecodeSide)
        return entry.refined && entry.fits(decodeSide)
    }

    /// The frame for the frame view: through `stocks[stock]` with `settings`, upright, its
    /// longer side `pixels` or the raw's own if that is smaller, in `space`, the colour space a
    /// develop is to write. `nil` when the raw cannot be decoded or the task was cancelled first.
    public func frameFilm(_ frame: Frame, stock: Int, stockOverride: (stock: Stock, digest: String)? = nil,
                          settings: DevelopSettings, space: OutputSpace, pixels: Int,
                          priority: Operation.QueuePriority = .veryHigh, cropped: Bool = true,
                          maximumDecodeSide: Int? = nil) async -> CGImage? {
        guard !Task.isCancelled, let stockInfo = stockOverride ?? stockEntry(stock) else { return nil }
        let interactive = priority.rawValue >= Operation.QueuePriority.high.rawValue
        if interactive { offWindowLane.beginWindowWork() }
        defer { if interactive { offWindowLane.endWindowWork() } }
        let (generation, tileGeneration) = lock.withLock { (decodeGeneration, learnedTileGeneration) }
        let decodeSide = Self.frameDecodeSide(forPixels: pixels, frame: frame, geometry: settings.geometry, cropped: cropped,
                                              maximumSide: maximumDecodeSide ?? Self.maximumInteractiveCropDecodeSide)
        let decode = cachedKey(frame, lens: settings.lens)
        let refined = isFrameDecodeRefined(frame, lens: settings.lens, pixels: pixels, geometry: settings.geometry,
                                           cropped: cropped, maximumDecodeSide: maximumDecodeSide)
        // A refined render outlives its decode; looked for before the request, which would let it go.
        if !refined, let kept = renderedImages.image(for: filmKey(decode, stock, stockInfo, settings, space, pixels,
                                                                 frameSized: true, refined: true, cropped: cropped)) {
            return lock.withLock {
                decodeGeneration == generation && !(Self.isRaw9DecodeKey(decode) && learnedTileGeneration != tileGeneration)
            } ? kept : nil
        }
        let requestedKey = filmKey(decode, stock, stockInfo, settings, space, pixels, frameSized: true, refined: refined, cropped: cropped)
        let ticket = renderedImages.beginRequest(for: requestedKey)
        if let cached = renderedImages.image(for: requestedKey, ticket: ticket) {
            return lock.withLock {
                decodeGeneration == generation && !(refined && Self.isRaw9DecodeKey(decode) && learnedTileGeneration != tileGeneration)
            } ? cached : nil
        }
        guard let entry = await frameDecode(frame, lens: settings.lens, longSide: decodeSide, priority: priority,
                                           generation: generation),
              !Task.isCancelled, isCurrentDecode(generation), renderedImages.isCurrent(ticket) else { return nil }
        let isRaw9Refined = entry.refined && DecoderChoice.of(entry.frame) == .raw9
        let key = filmKey(keepKey(frame, madeFrom: entry), stock, stockInfo, settings, space, pixels,
                          frameSized: true, refined: entry.refined, cropped: cropped)
        return await QueuedWork.runStoppable(on: renderQueue, priority: priority, prepare: { operation in
            self.renderedImages.attach(operation, to: ticket)
        }) { [self] stopped in
            guard !stopped(), isCurrentDecode(generation), renderedImages.isCurrent(ticket) else { return nil }
            if isRaw9Refined, lock.withLock({ learnedTileGeneration != tileGeneration }) { return nil }
            if let cached = renderedImages.image(for: key, ticket: ticket) { return cached }
            note("frame-render \(frame.name) \(pixels) +")
            decodeTurns.beginRender()
            defer {
                decodeTurns.endRender()
                note("frame-render \(frame.name) \(pixels) -")
            }
            guard let renderer = try? renderer(for: stockInfo, settings: settings),
                  let image = try? renderFrame(entry, stockInfo: stockInfo, with: renderer, settings: settings, space: space,
                                               maxPixelSize: pixels, cropped: cropped, generation: generation)
            else { return nil }
            guard !stopped(), renderedImages.isCurrent(ticket) else { return nil }
            let sourceMatches = entry.source.map { SourceStamp.of(frame.url) == $0 } ?? false
            return lock.withLock {
                guard decodeGeneration == generation, !isRaw9Refined || learnedTileGeneration == tileGeneration else { return nil }
                if sourceMatches {
                    let scene = settings.manual.adjustments.masks.isEmpty ? nil : OffWindowPreviews.Scene(entry)
                    renderedImages.store(image, for: key, ticket: ticket, scene: scene)
                }
                return image
            }
        }
    }

    /// The neutral raw for the frame view: the film's own decode with no film, scene-linear
    /// light shown as display-linear light, so a metered mid-gray shows at 0.18 as it does
    /// through every stock's print (measured, 0.180 to 0.182) and light more than 2.47 stops
    /// over it clips at display white. In `space`, as the film beside it is, so comparing the two
    /// shows what the film does and no difference between colour spaces.
    public func frameNeutral(_ frame: Frame, lens: LensSettings, space: OutputSpace, pixels: Int,
                             priority: Operation.QueuePriority = .veryHigh, geometry: GeometrySettings = .identity,
                             cropped: Bool = true, maximumDecodeSide: Int? = nil) async -> CGImage? {
        guard !Task.isCancelled else { return nil }
        let interactive = priority.rawValue >= Operation.QueuePriority.high.rawValue
        if interactive { offWindowLane.beginWindowWork() }
        defer { if interactive { offWindowLane.endWindowWork() } }
        let (generation, tileGeneration) = lock.withLock { (decodeGeneration, learnedTileGeneration) }
        let decodeSide = Self.frameDecodeSide(forPixels: pixels, frame: frame, geometry: geometry, cropped: cropped,
                                              maximumSide: maximumDecodeSide ?? Self.maximumInteractiveCropDecodeSide)
        let decode = cachedKey(frame, lens: lens)
        let refined = isFrameDecodeRefined(frame, lens: lens, pixels: pixels, geometry: geometry, cropped: cropped,
                                           maximumDecodeSide: maximumDecodeSide)
        if !refined, let kept = renderedImages.image(for: neutralKey(decode, space: space, pixels: pixels,
                                                                    refined: true, geometry: geometry, cropped: cropped)) {
            return lock.withLock {
                decodeGeneration == generation && !(Self.isRaw9DecodeKey(decode) && learnedTileGeneration != tileGeneration)
            } ? kept : nil
        }
        let requestedKey = neutralKey(decode, space: space, pixels: pixels, refined: refined, geometry: geometry, cropped: cropped)
        let ticket = renderedImages.beginRequest(for: requestedKey)
        if let cached = renderedImages.image(for: requestedKey, ticket: ticket) {
            return lock.withLock {
                decodeGeneration == generation && !(refined && Self.isRaw9DecodeKey(decode) && learnedTileGeneration != tileGeneration)
            } ? cached : nil
        }
        guard let entry = await frameDecode(frame, lens: lens, longSide: decodeSide, priority: priority,
                                           generation: generation),
              !Task.isCancelled, isCurrentDecode(generation), renderedImages.isCurrent(ticket) else { return nil }
        let isRaw9Refined = entry.refined && DecoderChoice.of(entry.frame) == .raw9
        let key = neutralKey(keepKey(frame, madeFrom: entry), space: space, pixels: pixels,
                             refined: entry.refined, geometry: geometry, cropped: cropped)
        return await QueuedWork.runStoppable(on: renderQueue, priority: priority, prepare: { operation in
            self.renderedImages.attach(operation, to: ticket)
        }) { [self] stopped in
            guard !stopped(), isCurrentDecode(generation), renderedImages.isCurrent(ticket) else { return nil }
            if isRaw9Refined, lock.withLock({ learnedTileGeneration != tileGeneration }) { return nil }
            if let cached = renderedImages.image(for: key, ticket: ticket) { return cached }
            note("neutral-render \(frame.name) \(pixels) +")
            decodeTurns.beginRender()
            defer {
                decodeTurns.endRender()
                note("neutral-render \(frame.name) \(pixels) -")
            }
            guard let output = try? applyGeometry(entry.frame.image, geometry: geometry, applyCrop: cropped),
                  let image = try? withExtendedLifetime(output, {
                      try displayImage(output.texture, space: space, maxPixelSize: pixels)
                  }) else { return nil }
            guard !stopped(), renderedImages.isCurrent(ticket) else { return nil }
            let sourceMatches = entry.source.map { SourceStamp.of(frame.url) == $0 } ?? false
            return lock.withLock {
                guard decodeGeneration == generation, !isRaw9Refined || learnedTileGeneration == tileGeneration else { return nil }
                if sourceMatches { renderedImages.store(image, for: key, ticket: ticket) }
                return image
            }
        }
    }

    /// Decodes the frame for the frame view at exactly `longSide`, or waits for a decode of it
    /// already queued, and returns the result; `nil` when the raw cannot be decoded or the task
    /// was cancelled first. A window resized to a new size decodes again.
    private func frameDecode(_ frame: Frame, lens: LensSettings, longSide: Int, priority: Operation.QueuePriority,
                             generation: UInt64) async -> LinearEntry? {
        guard isCurrentDecode(generation) else { return nil }
        let interactive = priority.rawValue >= Operation.QueuePriority.high.rawValue
        if interactive { offWindowLane.beginWindowWork() }
        defer { if interactive { offWindowLane.endWindowWork() } }
        let path = frame.url.path
        if let entry = frameEntry(cachedKey(frame, lens: lens)), entry.fits(longSide) { return entry }
        var queued: Operation?
        defer {
            if let queued {
                lock.withLock {
                    if frameDecodes[path] === queued { frameDecodes[path] = nil }
                }
            }
        }
        return await QueuedWork.runStoppable(on: decodeQueue, priority: priority, prepare: { operation in
            // Waiting on the decode before and becoming the one after it, under one lock, so
            // requests that arrive together queue one decode between them.
            self.lock.withLock {
                guard self.decodeGeneration == generation else { operation.cancel(); return }
                if let pending = self.pendingFrameDecode(path, raisingTo: priority) { operation.addDependency(pending) }
                self.frameDecodes[path] = operation
                queued = operation
            }
        }) { [self] stopped in
            guard !stopped(), isCurrentDecode(generation) else { return nil }
            guard let snapshot = FrameHeaders.shared.current(frame) else { return nil }
            let source = snapshot.source
            if let entry = frameEntry(Self.key(frame, source, decoderChoices.choice(for: frame), self.lens(frame, source, lens))), entry.fits(longSide) {
                return entry
            }
            let (previous, tileGeneration) = lock.withLock {
                (frameLinear.last(where: { $0.key.hasPrefix(path + "|") })?.entry, learnedTileGeneration)
            }
            let input: LinearFrame
            let refined: Bool
            let sampling: OffWindowPreviews.Sampling
            if let previous, previous.source == source, previous.fits(longSide), let kept = previous.input {
                input = kept
                refined = previous.refined
                sampling = previous.sampling
            } else {
                note("frame-turn \(frame.name) \(longSide) +")
                guard decodeTurns.beginPreview(stopped: { stopped() || !self.isCurrentDecode(generation) }) else {
                    note("frame-turn \(frame.name) \(longSide) -")
                    return nil
                }
                note("frame-turn \(frame.name) \(longSide) -")
                note("frame-decode \(frame.name) \(longSide) +")
                var options = Self.frameDecodeOptions(longSide: longSide)
                options.lensCorrection = false
                let result = try? frames.decode(frame, with: decoder, options: options,
                                                stopped: { stopped() || !self.isCurrentDecode(generation) })
                decodeTurns.endPreview()
                note("frame-decode \(frame.name) \(longSide) -")
                trimWhenIdle()
                guard let decoded = result else { return nil }
                lock.withLock { decodes += 1 }
                input = decoded
                refined = false
                sampling = .scaled(side: longSide, fillsSide: true)
            }
            guard !stopped(), isCurrentDecode(generation),
                  let decoded = try? lensStage.correct(input, with: self.lens(frame, source, lens)) else { return nil }
            let valid = SourceStamp.of(frame.url) == source
            let entry = LinearEntry(decoded, requested: longSide, source: valid ? source : nil,
                                    info: valid ? snapshot.frame.info : nil, refined: refined, input: input, sampling: sampling)
            guard entry.source != nil else { return entry }
            let key = keepKey(frame, madeFrom: entry)
            // While a develop runs, only the frame on screen. Read before the lock: the turns' lock comes
            // first (`DecodeTurns`).
            let kept = decodeTurns.isDevelopRunning ? 1 : framesKept
            let isRaw9Refined = refined && DecoderChoice.of(input) == .raw9
            return lock.withLock {
                guard !stopped(), decodeGeneration == generation,
                      !isRaw9Refined || learnedTileGeneration == tileGeneration else { return nil }
                frameLinear.removeAll { $0.key.hasPrefix(path + "|") }
                frameLinear.append((key, entry))
                if frameLinear.count > kept { frameLinear.removeFirst(frameLinear.count - kept) }
                return entry
            }
        }
    }

    /// Replaces the frame view's scaled decode of `frame` for `pixels` with the develop's own decode,
    /// full size in the develop's tiles, area-resized to the same pixels, so the frame view shows
    /// what a develop resized to them shows, as the in-house decoder's previews already do
    /// (docs/manual-development-validation.md, "Apple-decoded previews, 2026-10-16"). The tiles are
    /// resized as they come, so the 250 MB full-size frame is never held (route (b′)). Only a decode
    /// Apple made below full size is refined, RAW 8's by RAW 8 and RAW 9's by RAW 9. Apple's full
    /// decode takes three to four times its
    /// scaled one, so the frame view asks once the scaled decode's film is up and the frame has
    /// stayed on screen `refineSettle`. One runs at a time; it stops between tiles once its caller
    /// is cancelled, the frame view's decodes are let go or a develop pauses refinement, and the
    /// in-house decoder's idle buffers go first, as before any Apple decode. `true` when the frame
    /// view's decode for `pixels` is the refined one, now or already; renders made from the scaled
    /// decode give way to the refined ones in the rendered-image budget.
    public func refineFrame(_ frame: Frame, lens: LensSettings, pixels: Int,
                            geometry: GeometrySettings = .identity, cropped: Bool = true,
                            maximumDecodeSide: Int? = nil) async -> Bool {
        guard !Task.isCancelled else { return false }
        let longSide = Self.frameDecodeSide(forPixels: pixels, frame: frame, geometry: geometry, cropped: cropped,
                                            maximumSide: maximumDecodeSide ?? Self.maximumInteractiveCropDecodeSide)
        let (generation, learnedTile, tileGeneration) = lock.withLock { (decodeGeneration, _learnedDecodeTile, learnedTileGeneration) }
        let entryKey = cachedKey(frame, lens: lens)
        guard let base = peekFrameEntry(entryKey), base.fits(longSide) else { return false }
        if base.refined { return true }
        // Apple's scaled decodes, RAW 8's or RAW 9's, each refined by the decoder that made it.
        let madeBy = DecoderChoice.of(base.frame)
        guard base.frame.scale < 1, madeBy != .inHouse, let source = base.source,
              lock.withLock({ refines && !refinementPaused }) else { return false }
        let (width, height) = (base.frame.width, base.frame.height)
        offWindowLane.beginWindowWork()
        defer { offWindowLane.endWindowWork() }
        return await QueuedWork.runStoppable(on: refineQueue) { [self] stopped in
            func halted() -> Bool {
                stopped() || lock.withLock {
                    decodeGeneration != generation || !refines || refinementPaused
                        || (madeBy == .raw9 && learnedTileGeneration != tileGeneration)
                }
            }
            guard !halted(), lock.withLock({ frameLinear.contains { $0.entry.input?.image === base.input?.image && $0.entry.source == source } }) else { return false }
            // None starts while a develop runs; one under way as it starts holds its first frame back.
            guard decodeTurns.beginPreview(stopped: halted) else { return false }
            defer { decodeTurns.endPreview() }
            lock.withLock { refinementsStarted += 1 }
            note("refine \(frame.name) \(width) +")
            defer { note("refine \(frame.name) \(width) -") }
            decoder.trim()
            var options = DecodeOptions()
            // In the develop's tiles for the decoder.
            options.tileSize = madeBy == .raw9 ? learnedTile : RollDeveloper.decodeTile
            options.appleDecoder = madeBy == .raw9 ? .learned : .classic
            options.lensCorrection = false
            let refined: LinearFrame
            do {
                refined = try frames.decode(frame, with: fullDecoder, options: options, areaResizedTo: (width, height),
                                            using: resize, stopped: halted)
            } catch {
                lock.withLock { refinementsDropped += 1 }
                return false
            }
            while true {
                // A raw that changed during the decode or stage gives a picture of neither version.
                let unchanged = SourceStamp.of(frame.url) == source
                let correction = lock.withLock { () -> ResolvedLensCorrection? in
                    guard unchanged, !stopped(), decodeGeneration == generation,
                          madeBy != .raw9 || learnedTileGeneration == tileGeneration, refines, !refinementPaused,
                          let entry = frameLinear.first(where: { $0.entry.input?.image === base.input?.image && $0.entry.source == source }),
                          let correction = entry.entry.frame.lens else {
                        refinementsDropped += 1
                        return nil
                    }
                    return correction
                }
                guard let correction else { return false }
                guard let scene = try? lensStage.correct(refined, with: correction) else {
                    lock.withLock { refinementsDropped += 1 }
                    return false
                }
                let stillUnchanged = SourceStamp.of(frame.url) == source
                let installed = lock.withLock { () -> Bool? in
                    guard stillUnchanged, !stopped(), decodeGeneration == generation,
                          madeBy != .raw9 || learnedTileGeneration == tileGeneration, refines, !refinementPaused,
                          let index = frameLinear.firstIndex(where: { $0.entry.input?.image === base.input?.image && $0.entry.source == source }) else {
                        refinementsDropped += 1
                        return false
                    }
                    // The film can change Lens while the stage runs. Stage its newest lens before installing.
                    guard frameLinear[index].entry.frame.lens == correction else { return nil }
                    let entry = LinearEntry(scene, requested: base.requested, source: source, info: base.info, refined: true, input: refined,
                                            sampling: .refined(width: width, height: height, tile: options.tileSize))
                    frameLinear[index] = (keepKey(frame, madeFrom: entry), entry)
                    refinementsInstalled += 1
                    return true
                }
                if let installed { return installed }
            }
        } ?? false
    }

    /// RAW 9's decode tile size for the frame view's refinement (`refineFrame`) and removal inputs
    /// (`removalInput`), kept in step with the next develop's memory target. Changing it drops kept
    /// RAW 9 refined decodes and refined renders and stops in-flight RAW 9 refinements so a
    /// refinement made at another tile is not shown as the develop's pixels. RAW 8 keeps
    /// `RollDeveloper.decodeTile`.
    public var learnedDecodeTile: Int? {
        get { lock.withLock { _learnedDecodeTile } }
        set {
            lock.withLock {
                guard _learnedDecodeTile != newValue else { return }
                _learnedDecodeTile = newValue
                learnedTileGeneration &+= 1
                frameLinear.removeAll { $0.entry.refined && DecoderChoice.of($0.entry.frame) == .raw9 }
                renderedImages.remove { $0.refined && Self.isRaw9DecodeKey($0.familyDecode ?? $0.decode) }
            }
        }
    }

    private static func isRaw9DecodeKey(_ key: String) -> Bool {
        key.hasSuffix("|\(DecoderChoice.raw9.rawValue)") || key.contains("|\(DecoderChoice.raw9.rawValue)|")
    }

    /// Whether frame decodes are refined (`refineFrame`); on unless the drive hook turns it off to
    /// measure. Turning it off stops a refinement under way at its next tile.
    public var refinesFrameDecodes: Bool {
        get { lock.withLock { refines } }
        set { lock.withLock { refines = newValue } }
    }

    /// Set while a develop runs, whose memory gate does not count a refinement: none starts, and
    /// one under way stops at its next tile.
    public var pausesRefinement: Bool {
        get { lock.withLock { refinementPaused } }
        set { lock.withLock { refinementPaused = newValue } }
    }

    /// Set while a develop runs, from the moment it is asked for to its end. A decode here adds 0.3 to
    /// 0.84 GB at the frame view's sizes, and the develop's memory gate, reading the footprint before each
    /// frame, cannot see it coming (docs/manual-development-validation.md, "Develops started with the
    /// frame view open"). So meanwhile no refinement starts (`pausesRefinement`), each decode waits for its
    /// turn with the develop's frames (`decodeTurns`), and none leaves anything behind: Apple's decodes
    /// have a Core Image context each at all times, which gives their surfaces back within 0.1 s where a
    /// shared one keeps them 1 to 2 s, the renders get one each too, the in-house decoder lets its buffers
    /// go after each, and the texture pool keeps nothing idle. And the previews keep what is on screen, not what was: the frame
    /// view the decode of its frame, the rendered pictures `developRenderedBytes`, the masks' coverage
    /// `developMaskFieldBytes`, the removals' patches `developPatchBytes`, and the sheet's decodes stay on disk.
    public var isDevelopRunning: Bool {
        get { decodeTurns.isDevelopRunning }
        set {
            if newValue { offWindowLane.setDeveloping(true) }
            pausesRefinement = newValue
            decoder.keepsInHouseBuffers = !newValue
            gpu.texturePool.keepsIdleTextures = !newValue
            renderedImages.byteLimit = newValue ? min(renderedBytes, Self.developRenderedBytes) : renderedBytes
            gpu.maskFields.maximumBytes = newValue ? Self.developMaskFieldBytes : MaskFieldCache.defaultMaximumBytes
            gpu.maskRefiner.maximumBytes = newValue ? Self.developRefinerBytes : MaskRefiner.defaultMaximumBytes
            gpu.presenceAnalyses.maximumBytes = newValue ? PresenceAnalyses.developRunningMaximumBytes
                : PresenceAnalyses.defaultMaximumBytes
            lensStage.maximumKeptPatchBytes = newValue ? Self.developPatchBytes : LensStage.defaultKeptPatchBytes
            decodeTurns.isDevelopRunning = newValue
            if newValue { clearCropSession() }
            else { offWindowLane.setDeveloping(false) }
        }
    }

    /// Refinements started, installed in place of a scaled decode, and dropped (stopped, failed or
    /// overtaken), for the drive hook's measurements and the tests.
    public var refinementCounts: (started: Int, installed: Int, dropped: Int) {
        lock.withLock { (refinementsStarted, refinementsInstalled, refinementsDropped) }
    }

    private func isCurrentDecode(_ generation: UInt64) -> Bool { lock.withLock { decodeGeneration == generation } }

    // MARK: Measuring

    /// Told as the previews' decodes, refinements, renders and develop trims begin ("+") and end
    /// ("-"), for the drive hook's memory timeline.
    public var observeWork: (@Sendable (String) -> Void)? {
        get { observerLock.withLock { observer } }
        set { observerLock.withLock { observer = newValue } }
    }

    private func note(_ what: @autoclosure () -> String) {
        guard let observer = observerLock.withLock({ observer }) else { return }
        observer(what())
    }

    /// Asks the sheet's Core Image context to let its caches go (`clear`) or its resources
    /// (`reclaim`), or replaces it (`renew`), for the drive hook's memory measurements.
    public func releaseCoreImageMemory(_ how: String) {
        switch how {
        case "reclaim": gpu.ciContext.reclaimResources()
        case "renew": gpu.renewContext()
        default: gpu.ciContext.clearCaches()
        }
    }

    /// The frame view's decodes, the rendered pictures, the smart masks' input picture, the masks' coverage arrays and tables,
    /// Presence's kept analyses and the removals' patches the lens stage keeps, the bytes the develop's memory gate counts apart from
    /// its floor (`DecodeTurns.previewsHeld`).
    var heldBytes: Int {
        lock.withLock {
            frameLinear.reduce(0) { $0 + $1.entry.heldBytes } + (maskInput?.picture.byteCount ?? 0)
                + refinedOverlays.reduce(0) { $0 + $1.values.count }
                + (cropSessionFilm.map { $0.texture.width * $0.texture.height * 8 } ?? 0)
        }
            + renderedImages.storedBytes + maskBytes.coverage + maskBytes.tables + maskBytes.refinements
            + gpu.presenceAnalyses.residentBytes + lensStage.keptPatchBytes
    }

    /// Removals' patches uploaded to the lens stage and laid into a decode so far, for tests.
    var removalStatistics: (uploads: Int, composites: Int) { lensStage.removalStatistics }
    /// The most the lens stage keeps of them, for the tests: half while a develop runs.
    var keptPatchLimit: Int { lensStage.maximumKeptPatchBytes }

    /// The masks' coverage arrays the cache keeps (`MaskFieldCache.residentBytes`), the renderers' tables for them, 182 KB a stock
    /// that rendered a frame with masks, and smart masks' coefficients (`MaskRefiner.residentBytes`). An array or coefficients a render
    /// still holds after the cache let them go are in none, for the moments they are.
    var maskBytes: (coverage: Int, tables: Int, refinements: Int) {
        (gpu.maskFields.residentBytes, renderersLock.withLock { renderers.values.reduce(0) { $0 + $1.localTableBytes } },
         gpu.maskRefiner.residentBytes)
    }

    /// What the masks' field cache has done, for the tests and the drive hook.
    public var maskFieldStatistics: MaskFieldCache.Statistics { gpu.maskFields.statistics }
    /// What smart masks' refinement has built and found kept, for tests and the drive hook.
    public var maskRefinerStatistics: MaskRefiner.Statistics { gpu.maskRefiner.statistics }
    /// Why the last region coverage could not be read, for the drive hook.
    public var regionCoverageFailureDescription: String? { lock.withLock { regionCoverageFailure } }

    /// The frame view's held decode size and whether refined, for the drive hook.
    public var frameDecodeStatistic: String {
        lock.withLock { frameLinear.map { "\($0.entry.frame.width)x\($0.entry.frame.height)\($0.entry.refined ? " refined" : "")" }.joined(separator: ", ") }
    }

    /// The overlay's refined selections made and found kept (`refinedSelection`).
    public var refinedOverlayStatistics: (made: Int, kept: Int) { lock.withLock { refinedOverlayCounts } }

    /// The most the masks' field cache keeps, for the tests: two 16-mask arrays, one while a develop runs.
    var maskFieldLimit: Int { gpu.maskFields.maximumBytes }
    /// The same for Presence's analyses.
    var presenceAnalysisLimit: Int { gpu.presenceAnalyses.maximumBytes }

    /// What the previews hold now, for the drive hook's memory measurements: the frame view's
    /// decodes, the rendered images, the sheet's idle pool, the in-house decoder's buffers, and what
    /// Metal has allocated for the whole process.
    public var heldReport: String {
        let (count, bytes, refined) = lock.withLock {
            (frameLinear.count, frameLinear.reduce(0) { $0 + $1.entry.heldBytes },
             frameLinear.filter { $0.entry.refined }.count)
        }
        let masks = maskBytes
        return "frame decodes \(count) (\(bytes >> 20) MB, \(refined) refined), rendered \(renderedImages.storedBytes >> 20) MB"
            + " in \(renderedImages.count), mask fields \(masks.coverage >> 20) MB, mask tables \(masks.tables >> 10) KB, refinements \(masks.refinements >> 20) MB,"
            + " sheet pool idle \(gpu.texturePool.idleByteCount >> 20) MB,"
            + " in-house kept \(decoder.inHouseKeptBytes >> 20) MB, metal \(gpu.device.currentAllocatedSize >> 20) MB"
    }

    /// Frees what the decoder keeps for its next decode `idleTrimDelay` after this decode, unless
    /// another has finished by then or is queued.
    private func trimWhenIdle() {
        let finished = lock.withLock { () -> Int in
            decodesFinished += 1
            return decodesFinished
        }
        Task.detached(priority: .utility) { [self] in
            try? await Task.sleep(for: Self.idleTrimDelay)
            guard lock.withLock({ decodesFinished == finished }), decodeQueue.operationCount == 0 else { return }
            decoder.trim()
        }
    }

    /// The frame view's decode kept under `key`, marked as just used.
    private func frameEntry(_ key: String) -> LinearEntry? {
        lock.withLock {
            guard let index = frameLinear.firstIndex(where: { $0.key == key }) else { return nil }
            let item = frameLinear.remove(at: index)
            frameLinear.append(item)
            return item.entry
        }
    }

    /// The same, left where it is in the order of use.
    private func peekFrameEntry(_ key: String) -> LinearEntry? {
        lock.withLock { frameLinear.first { $0.key == key }?.entry }
    }

    /// The frame view's decode of `frame` for `pixels`, for tests.
    func frameDecode(of frame: Frame, lens: LensSettings, pixels: Int) -> LinearFrame? {
        guard let entry = peekFrameEntry(cachedKey(frame, lens: lens)), entry.fits(Self.frameDecodeSide(forPixels: pixels)) else { return nil }
        return entry.frame
    }

    /// The frame-size decode of the file at `path` still queued or running, if any; call it holding `lock`.
    /// A request that waits on it lends it its priority, so a decode queued ahead at low
    /// priority runs next once the frame view reaches its frame.
    private func pendingFrameDecode(_ path: String, raisingTo priority: Operation.QueuePriority) -> Operation? {
        guard let operation = frameDecodes[path], !operation.isFinished else { return nil }
        if !operation.isExecuting, operation.queuePriority.rawValue < priority.rawValue {
            operation.queuePriority = priority
        }
        return operation
    }

    /// Makes every stock's film passes not already made: up front, and again after a develop.
    public func prepareStocks() throws {
        let entries = renderersLock.withLock { zip(_stocks, _stockDigests).map { ($0, $1) } }
        for entry in entries { _ = try renderer(for: entry, settings: nil) }
    }

    /// `entry`'s stock resolved to the process and print medium `settings` choose, with the digest of that look; the
    /// installed stock and its own digest for settings that choose neither, or a variant the stock does not offer.
    private func stockRenderKey(for entry: (stock: Stock, digest: String)) -> StockRenderKey {
        StockRenderKey(id: entry.stock.id, digest: entry.digest,
                       revision: Self.stockRevisionDigest(entry.stock, baseDigest: entry.digest))
    }

    private func isInstalledStockKey(_ key: StockRenderKey) -> Bool {
        zip(_stocks, zip(_stockDigests, _stockRevisions)).contains {
            $0.0.id == key.id && $0.1.0 == key.digest && $0.1.1 == key.revision
        }
    }

    private func resolvedStock(for entry: (stock: Stock, digest: String), settings: DevelopSettings?)
        -> (stock: Stock, digest: String) {
        guard let settings, settings.processID != nil || settings.printMediumID != nil else { return entry }
        let stockKey = stockRenderKey(for: entry)
        let key = VariantKey(stock: stockKey,
                             processID: settings.processID, printMediumID: settings.printMediumID)
        if let made = renderersLock.withLock({ () -> (stock: Stock, digest: String)? in
            guard let cached = resolvedStocks[key] else { return nil }
            if let index = archivedResolvedOrder.firstIndex(of: key) {
                archivedResolvedOrder.remove(at: index)
                archivedResolvedOrder.append(key)
            }
            return cached
        }) { return made }
        guard let resolved = try? entry.stock.resolved(processID: settings.processID, printMediumID: settings.printMediumID)
        else { return entry }
        let made = (stock: resolved, digest: resolved.digest)
        renderersLock.withLock {
            if !isInstalledStockKey(stockKey) {
                if let index = archivedResolvedOrder.firstIndex(of: key) {
                    archivedResolvedOrder.remove(at: index)
                } else if archivedResolvedOrder.count >= Self.maxArchivedResolvedStocks {
                    let evicted = archivedResolvedOrder.removeFirst()
                    resolvedStocks.removeValue(forKey: evicted)
                }
                archivedResolvedOrder.append(key)
            }
            resolvedStocks[key] = made
        }
        return made
    }

    /// The film passes for `entry` resolved to `settings`' process and print medium, keyed by
    /// `(stock.id, resolved digest, render graph)` with the installed stock's digest, made on first use.
    private func renderer(for entry: (stock: Stock, digest: String), settings: DevelopSettings?) throws -> FilmRenderer {
        let resolved = resolvedStock(for: entry, settings: settings)
        let stockKey = stockRenderKey(for: entry)
        let key = RendererKey(stock: stockKey,
                              resolvedDigest: resolved.digest, renderGraphVersion: RenderGraph.version)
        return try renderersLock.withLock {
            if let made = renderers[key] {
                if let index = archivedRendererOrder.firstIndex(of: key) {
                    archivedRendererOrder.remove(at: index)
                    archivedRendererOrder.append(key)
                }
                return made
            }
            let made = try FilmRenderer(gpu: gpu, stock: resolved.stock)
            if !isInstalledStockKey(stockKey) {
                if archivedRendererOrder.count >= Self.maxArchivedRenderers {
                    let evicted = archivedRendererOrder.removeFirst()
                    renderers.removeValue(forKey: evicted)
                }
                archivedRendererOrder.append(key)
            }
            renderers[key] = made
            return made
        }
    }

    /// The renderers made so far, as `(stock id, resolved digest, render graph)`, for tests.
    var rendererKeys: Set<[String]> {
        renderersLock.withLock { Set(renderers.keys.map { [$0.stock.id, $0.resolvedDigest, $0.renderGraphVersion] }) }
    }

    /// The print's own white and black as the frame view's pictures show them (8-bit codes in `space`,
    /// `displayImage`) for `stock` and `settings`: what a uniform frame of scene light far past any
    /// negative's range, and one of none, come out as, without grain, halation or sharpening, which
    /// a uniform frame does not need. A film print's highlights end at its paper white and its
    /// shadows at its deepest black, which can sit inside the display's codes (Portra 400's at 251 and
    /// 17 in Display P3, measured 2026-10-29), so the app's clipping views compare a film's codes to
    /// these as Lightroom's compare to its output's ends. Two 8-pixel renders, kept per stock, settings
    /// and space; a frame's masks play no part (`printLimitsProbe`).
    public func printLimits(stock: Int, stockOverride: (stock: Stock, digest: String)? = nil,
                            settings: DevelopSettings, space: OutputSpace) async -> PrintLimits? {
        guard let stockInfo = stockOverride ?? stockEntry(stock), let probe = Self.printLimitsProbe(settings) else { return nil }
        let key = PrintLimitsKey(stockID: stockInfo.stock.id, stockDigest: stockInfo.digest, settings: probe, space: space)
        if let made = renderersLock.withLock({ printLimitsMade[key] }) { return made }
        let limits = await Task.detached(priority: .userInitiated) { [self] () -> PrintLimits? in
            guard let renderer = try? renderer(for: stockInfo, settings: probe),
                  let limits = try? Self.probeLimits(renderer: renderer, settings: probe, space: space,
                                                     gpu: gpu, resize: resize,
                                                     context: decodeTurns.isDevelopRunning ? gpu.makeContext() : gpu.ciContext) else { return nil }
            return limits
        }.value
        if let limits {
            renderersLock.withLock {
                if printLimitsMade.count >= 32 { printLimitsMade.removeAll() }
                printLimitsMade[key] = limits
            }
        }
        return limits
    }

    /// What `printLimits` renders and keys on: `settings` without grain, halation or sharpening, which a uniform frame does not need,
    /// and without masks. A mask moves a frame's light where its coverage lies, which a uniform frame has no place for, and the print's
    /// own white and black are the stock's and the panel's, whatever the masks do. With them the probe would render through them, asking
    /// for a field of its own at its square aspect (a slice of 32 MiB) and a probe for every move of a mask's slider, since the settings
    /// key the probe. `nil` for settings that cannot be made without their masks.
    static func printLimitsProbe(_ settings: DevelopSettings) -> DevelopSettings? {
        var probe = settings
        probe.grain = 0
        probe.grainSeed = 0
        probe.halation = false
        probe.halationAmount = 1
        probe.sharpen = false
        probe.localPrintCast = nil
        probe.materialPrint = nil
        let manual = settings.manual
        if !manual.adjustments.masks.isEmpty || !manual.adjustments.lens.isDefault || manual.adjustments.geometry != .identity {
            // The removals go too: `settingLens` keeps them, and a probe that renders no frame must not be made again for each.
            guard let unmasked = try? ManualRenderSettings(
                adjustments: manual.adjustments.settingMasks(.empty).settingLens(.default).settingGeometry(.identity).withoutRemovals,
                referenceStops: manual.referenceStops, version: manual.version
            ) else { return nil }
            probe.manual = unmasked
        }
        return probe
    }

    /// Sixteen stops over a metered mid-gray, past every stock's negative even at Exposure −5 EV.
    static let printWhiteLight: Float = 0.18 * 65536

    static func probeLimits(renderer: FilmRenderer, settings: DevelopSettings, space: OutputSpace,
                            gpu: GPU, resize: AreaResize, context: @autoclosure () -> CIContext) throws -> PrintLimits {
        try PrintLimits(
            white: probeCodes(printWhiteLight, renderer: renderer, settings: settings, space: space, gpu: gpu, resize: resize, context: context()),
            black: probeCodes(0, renderer: renderer, settings: settings, space: space, gpu: gpu, resize: resize, context: context())
        )
    }

    /// The display codes of a uniform frame of scene-linear `light` through the film.
    private static func probeCodes(_ light: Float, renderer: FilmRenderer, settings: DevelopSettings, space: OutputSpace,
                                   gpu: GPU, resize: AreaResize, context: @autoclosure () -> CIContext) throws -> SIMD3<UInt8> {
        let side = 8
        let texture = try gpu.makeTexture(width: side, height: side)
        var values = [Float16](repeating: 1, count: side * side * 4)
        for i in 0..<(side * side) { for c in 0..<3 { values[i * 4 + c] = Float16(light) } }
        values.withUnsafeBytes {
            texture.replace(region: MTLRegionMake2D(0, 0, side, side), mipmapLevel: 0, withBytes: $0.baseAddress!, bytesPerRow: side * 8)
        }
        let frame = LinearFrame(image: PooledTexture(unpooled: texture), decoderVersion: "print-limits", scale: 1)
        let rendered = try renderer.render(frame, settings: settings)
        let image = try withExtendedLifetime(rendered) {
            try displayImage(rendered.image.texture, space: space, maxPixelSize: side, gpu: gpu, resize: resize, context: context())
        }
        guard let context = CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4, space: space.colorSpace,
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue),
              let pixel = context.data?.assumingMemoryBound(to: UInt8.self),
              let centre = image.cropping(to: CGRect(x: side / 2, y: side / 2, width: 1, height: 1))
        else { throw EncodeError.imageCreation }
        context.setBlendMode(.copy)
        context.draw(centre, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        return SIMD3(pixel[0], pixel[1], pixel[2])
    }

    /// Frees what is quick to make again, so a develop's full-size textures have room: the
    /// renders, the frame view's decodes, and the sheet's decodes too when they are on disk,
    /// since reading one back costs 0.7 ms (up to 512 MB on a long roll), the textures they
    /// leave in the pool, up to 64 MB, the masks' coverage, up to 179 MB, and the stocks' film passes,
    /// 74 MB for the six, with their masks' tables. Without a
    /// disk cache the sheet's decodes stay, as each would cost a decode. The shared Core Image
    /// context is replaced, since it keeps a frame view decode's 0.3 to 0.84 GB of surfaces for 1 to 2 s
    /// and gives them back only with the context (measured; `GPU.renewContext`).
    public func trimForDevelop() {
        note("trim +")
        defer { note("trim -") }
        refineQueue.cancelAllOperations()
        lock.withLock {
            decodeGeneration &+= 1
            for operation in frameDecodes.values { operation.cancel() }
            for operation in sheetDecodes.values { operation.cancel() }
            frameDecodes.removeAll()
            sheetDecodes.removeAll()
            renderedImages.removeAll()
            if diskCache != nil { linear.removeAllObjects() }
            frameLinear.removeAll()
            invalidateCropSession()
            maskInput = nil
            refinedOverlays.removeAll()
        }
        decoder.trim()
        gpu.texturePool.trim()
        // Masks' coverage, up to two arrays of 89 MB, baked again in a millisecond or two; their tables go with the renderers. Smart
        // masks' coefficients, up to 32 MB, built again in under 10 ms a seed.
        gpu.maskFields.removeAll()
        gpu.maskRefiner.removeAll()
        // Presence's analyses, up to 168 MiB, made again at the next render that needs them.
        gpu.presenceAnalyses.removeAll()
        // The removals' patches on the GPU, up to 64 MB, uploaded again from the store when a frame is next staged.
        lensStage.removeKeptPatches()
        gpu.renewContext()
        renderersLock.withLock {
            renderers.removeAll()
            archivedRendererOrder.removeAll()
            resolvedStocks.removeAll()
            archivedResolvedOrder.removeAll()
        }
        decodeTurns.trimmed()
    }

    /// Empties every cache, for a new roll, and rejects work begun for the previous roll.
    public func removeAll() {
        sceneColorEvidence.removeAllObjects()
        sceneRepeatEvidence.removeAllObjects()
        refineQueue.cancelAllOperations()
        lensLock.withLock { lenses.removeAll() }
        lock.withLock {
            decodeGeneration &+= 1
            for operation in frameDecodes.values { operation.cancel() }
            for operation in sheetDecodes.values { operation.cancel() }
            analyses.removeAll()
            descriptors.removeAll()
            linear.removeAllObjects()
            renderedImages.removeAll()
            frameLinear.removeAll()
            invalidateCropSession()
            maskInput = nil
            refinedOverlays.removeAll()
            frameDecodes.removeAll()
            sheetDecodes.removeAll()
        }
        // The previous roll's masks: another roll's frames never share a field, nor a refinement, nor an analysis.
        gpu.maskFields.removeAll()
        gpu.maskRefiner.removeAll()
        gpu.presenceAnalyses.removeAll()
        renderersLock.withLock { renderers.values.forEach { $0.clearToneBase() } }
        // Nor do they name its patches.
        lensStage.removeKeptPatches()
    }

    /// What a sheet decode came to.
    private enum SheetDecode {
        case decoded(LinearEntry)
        /// The raw at this version, `nil` when the file is gone, could not be decoded or its header read.
        case failed(SourceStamp?)
        case stopped
    }

    /// The sheet's decode of `frame` for a picture: the frame view's decode scaled down when
    /// `frameViewSide` names one at least as large, so the two share it, else the sheet's own.
    private func linearPreview(_ frame: Frame, lens: LensSettings, priority: Operation.QueuePriority, frameViewSide: Int?,
                               generation: UInt64) async -> LinearEntry? {
        guard isCurrentDecode(generation) else { return nil }
        if let entry = linear.object(forKey: cachedKey(frame, lens: lens) as NSString) { return entry }
        // A frame view smaller than the sheet's decode would hand the sheet a smaller one.
        if let frameViewSide, frameViewSide >= Self.previewLongSide {
            guard let large = await frameDecode(frame, lens: lens, longSide: frameViewSide, priority: priority, generation: generation),
                  !Task.isCancelled, isCurrentDecode(generation)
            else { return nil }
            return await QueuedWork.runStoppable(on: renderQueue, priority: priority) { [self] stopped in
                guard !stopped(), isCurrentDecode(generation) else { return nil }
                if let entry = linear.object(forKey: keepKey(frame, madeFrom: large) as NSString) { return entry }
                decodeTurns.beginRender()
                defer { decodeTurns.endRender() }
                return try? storePreview(Self.downscaled(large.frame, longSide: Self.previewLongSide, resize: resize), lens: nil, of: frame,
                                         source: large.source, info: large.info, fromFrame: large.sampling,
                                         generation: generation, stopped: stopped)
            }
        }
        guard case .decoded(let entry) = await sheetDecode(frame, lens: lens, priority: priority, generation: generation, measuring: false)
        else { return nil }
        return entry
    }

    /// The sheet's own decode of `frame`: kept in memory, read from disk, or decoded at
    /// `previewLongSide`, and measured. For a picture (not `measuring`), a frame view's decode of the
    /// frame, queued or kept, is scaled down instead when it is large enough; a measurement never
    /// takes one, nor waits for it.
    private func sheetDecode(_ frame: Frame, lens: LensSettings, priority: Operation.QueuePriority, generation: UInt64,
                             measuring: Bool) async -> SheetDecode {
        guard isCurrentDecode(generation) else { return .stopped }
        let path = frame.url.path
        if let entry = linear.object(forKey: cachedKey(frame, lens: lens) as NSString), !(measuring && entry.scaled) { return .decoded(entry) }
        var queued: Operation?
        defer {
            if let queued {
                lock.withLock {
                    if sheetDecodes[path] === queued { sheetDecodes[path] = nil }
                }
            }
        }
        return await QueuedWork.runStoppable(on: decodeQueue, priority: priority, prepare: { operation in
            // The frame view may be decoding this frame already, or another request for the
            // sheet; a picture waits for it rather than run a second decode beside it, which would
            // slow both. A measurement waits only for the sheet's.
            self.lock.withLock {
                guard self.decodeGeneration == generation else { operation.cancel(); return }
                if !measuring, let pending = self.pendingFrameDecode(path, raisingTo: priority) { operation.addDependency(pending) }
                if let pending = self.sheetDecodes[path], !pending.isFinished {
                    if !pending.isExecuting, pending.queuePriority.rawValue < priority.rawValue { pending.queuePriority = priority }
                    operation.addDependency(pending)
                }
                self.sheetDecodes[path] = operation
                queued = operation
            }
        }) { [self] stopped -> SheetDecode in
            guard !stopped(), isCurrentDecode(generation) else { return .stopped }
            // Another request may have decoded it while this one waited.
            let choice = decoderChoices.choice(for: frame)
            let source = SourceStamp.of(frame.url)
            if let entry = linear.object(forKey: Self.key(frame, source, choice, self.lens(frame, source, lens)) as NSString), !(measuring && entry.scaled) {
                return .decoded(entry)
            }
            if !measuring, let large = frameEntry(Self.key(frame, source, choice, self.lens(frame, source, lens))), large.serves(Self.previewLongSide) {
                decodeTurns.beginRender()
                let scaled = try? Self.downscaled(large.frame, longSide: Self.previewLongSide, resize: resize)
                decodeTurns.endRender()
                if let scaled {
                    return storePreview(scaled, lens: nil, of: frame, source: large.source, info: large.info, fromFrame: large.sampling,
                                        generation: generation, stopped: stopped).map { .decoded($0) } ?? .stopped
                }
            }
            // The disk cache is keyed by the raw's whole content, read at the version this decode is of;
            // a request given up on stops the read between megabytes, and decodes nothing.
            var content: SourceDigests.Verified?
            if diskCache != nil {
                do {
                    content = try digests.digest(of: frame.url, stopped: { stopped() || !self.isCurrentDecode(generation) })
                } catch SourceDigests.Failure.stopped {
                    return .stopped
                } catch {}
                if content?.source != source { content = nil }
            }
            let lens = self.lens(frame, source, lens)
            func diskKey(_ decoder: DecoderChoice) -> String? {
                content.map { LinearDiskCache.key(sha256: $0.sha256, longSide: Self.previewLongSide,
                                                 decoderVersion: decoder.decoderVersion, lensCorrection: false,
                                                 mergeLaw: frame.isMerged ? BracketMerge.lawVersion : nil) }
            }
            guard !stopped(), isCurrentDecode(generation) else { return .stopped }
            // No raw there, or one whose header cannot be read: a failure of this version, unless it
            // changed meanwhile.
            guard let snapshot = FrameHeaders.shared.current(frame, matching: source) else {
                return SourceStamp.of(frame.url) == source ? .failed(source) : .stopped
            }
            if let key = diskKey(choice), let kept = diskCache?.load(key, pool: gpu.texturePool) {
                lock.withLock { diskHits += 1 }
                return storePreview(kept, lens: lens, of: frame, source: snapshot.source, info: snapshot.frame.info,
                                    generation: generation, stopped: stopped).map { .decoded($0) } ?? .stopped
            }
            guard !stopped() else { return .stopped }
            var options = DecodeOptions()
            options.maxLongSide = Self.previewLongSide
            options.lensCorrection = false
            guard decodeTurns.beginPreview(stopped: { stopped() || !self.isCurrentDecode(generation) }) else { return .stopped }
            note("sheet-decode \(frame.name) +")
            let result = try? frames.decode(frame, with: decoder, options: options,
                                            stopped: { stopped() || !self.isCurrentDecode(generation) })
            decodeTurns.endPreview()
            note("sheet-decode \(frame.name) -")
            trimWhenIdle()
            guard let decoded = result else {
                return !stopped() && isCurrentDecode(generation) && SourceStamp.of(frame.url) == source ? .failed(source) : .stopped
            }
            lock.withLock { decodes += 1 }
            guard !stopped(), isCurrentDecode(generation) else { return .stopped }
            // A raw that changed during its decode gives a picture of neither version: shown, not kept.
            guard let source, SourceStamp.of(frame.url) == source else {
                return (try? lensStage.correct(decoded, with: lens)).map {
                    .decoded(LinearEntry($0, requested: Self.previewLongSide, source: nil, info: nil))
                } ?? .stopped
            }
            // Kept on disk under the decoder that made it, Apple's where the in-house decoder failed.
            if let key = diskKey(DecoderChoice.of(decoded)) { diskCache?.store(decoded, key: key) }
            return storePreview(decoded, lens: lens, of: frame, source: source, info: snapshot.frame.info,
                                generation: generation, stopped: stopped).map { .decoded($0) } ?? .stopped
        } ?? .stopped
    }

    /// Keeps `decoded`, the sheet's decode of `frame`'s raw at version `source`, under the decoder
    /// that made it, and measures it unless it is a frame view's decode `scaled` down, which is kept
    /// for pictures only; keeps neither for a raw that changed during its decode.
    private func storePreview(_ decoded: LinearFrame, lens: ResolvedLensCorrection?, of frame: Frame,
                              source: SourceStamp?, info: ARWFrameInfo?, fromFrame: OffWindowPreviews.Sampling? = nil,
                              generation: UInt64, stopped: () -> Bool) -> LinearEntry? {
        guard !stopped(), isCurrentDecode(generation) else { return nil }
        let scaled = lens == nil
        guard let scene = try? lens.map({ try lensStage.correct(decoded, with: $0) }) ?? decoded else { return nil }
        guard let source, let info, SourceStamp.of(frame.url) == source else {
            return LinearEntry(scene, requested: Self.previewLongSide, source: nil, info: nil, scaled: scaled)
        }
        let entry = LinearEntry(scene, requested: Self.previewLongSide, source: source, info: info, scaled: scaled, sampling: fromFrame)
        let key = Self.measurementKey(frame, source)
        // Measured once per version of the raw, from the first sheet decode, so every later render agrees,
        // with its descriptor from the same grid.
        if !scaled, lock.withLock({ analyses[key] == nil }) {
            let measured = ExposureAnalyzer.measure(decoded, workingSpace: gpu.workingColorSpace, info: info,
                                                    clipFloorStops: FrameDecoder.clipFloorStops(of: frame))
            guard SourceStamp.of(frame.url) == source else {
                return LinearEntry(scene, requested: Self.previewLongSide, source: nil, info: nil)
            }
            let stored = lock.withLock {
                guard !stopped(), decodeGeneration == generation else { return false }
                if analyses[key] == nil {
                    analyses[key] = measured.analysis
                    descriptors[key] = measured.descriptor
                }
                return true
            }
            guard stored else { return nil }
        }
        if !scaled, scene.image !== decoded.image, lock.withLock({ descriptors[key] == nil }) {
            let described = Self.describe(decoded, info: info, clipFloorStops: FrameDecoder.clipFloorStops(of: frame))
            lock.withLock { if descriptors[key] == nil { descriptors[key] = described } }
        }
        // While a develop runs, a decode on disk is read again when wanted rather than kept.
        let keeps = !(diskCache != nil && decodeTurns.isDevelopRunning)
        return lock.withLock {
            guard !stopped(), decodeGeneration == generation else { return nil }
            if keeps {
                linear.setObject(entry, forKey: keepKey(frame, madeFrom: entry) as NSString, cost: decoded.width * decoded.height * 8)
            }
            return entry
        }
    }

    /// `frame` area-resized so its longer side is `longSide`, still scene-linear, as a long-edge
    /// develop is resized. A frame already that small comes back as it is.
    static func downscaled(_ frame: LinearFrame, longSide: Int, resize: AreaResize) throws -> LinearFrame {
        let scale = Double(longSide) / Double(max(frame.width, frame.height))
        guard scale < 1 else { return frame }
        let texture = try withExtendedLifetime(frame) { try resize.resized(frame.texture, scale: scale) }
        return LinearFrame(image: texture, decoderVersion: frame.decoderVersion, scale: frame.scale * Float(scale),
                           pins: frame.pins, readback: frame.readback, picture: try frame.maskPicture, lens: frame.lens)
    }

    private func applyGeometry(_ image: PooledTexture, geometry: GeometrySettings, applyCrop: Bool) throws -> PooledTexture {
        guard !geometry.isIdentity else { return image }
        let resolved = try ResolvedGeometry(geometry, sourceWidth: image.width, sourceHeight: image.height,
                                            applyCrop: applyCrop, clampConstrainedEdges: true)
        return try geometryStage.apply(image, resolved: resolved)
    }

    private static func uncroppedFilmSettings(_ settings: DevelopSettings) -> DevelopSettings? {
        var copy = settings
        let manual = settings.manual.ignoringInactiveLensHue()
        if manual.isFilmIdentity {
            copy.manual = .identity
        } else {
            guard let withoutGeometry = try? ManualRenderSettings(
                adjustments: manual.adjustments.settingGeometry(.identity),
                referenceStops: manual.referenceStops,
                version: manual.version
            ) else { return nil }
            copy.manual = withoutGeometry
        }
        return copy
    }

    private func render(_ frame: LinearFrame, with renderer: FilmRenderer, settings: DevelopSettings,
                        space: OutputSpace, maxPixelSize: Int, applyCrop: Bool = true) throws -> CGImage {
        let began = CACurrentMediaTime()
        let rendered = try renderer.render(frame, settings: settings, reuseToneBase: true)
        let output = try applyGeometry(rendered.image, geometry: settings.geometry, applyCrop: applyCrop)
        let image = try withExtendedLifetime(output) {
            try displayImage(output.texture, space: space, maxPixelSize: maxPixelSize)
        }
        recordRenderTime(since: began, gpuSeconds: rendered.gpuSeconds)
        return image
    }

    private func renderFrame(_ entry: LinearEntry, stockInfo: (stock: Stock, digest: String), with renderer: FilmRenderer,
                             settings: DevelopSettings, space: OutputSpace, maxPixelSize: Int,
                             cropped: Bool, generation: UInt64) throws -> CGImage {
        let began = CACurrentMediaTime()
        let sessionKey = Self.uncroppedFilmSettings(settings).map {
            UncroppedFilmKey(entryID: entry.id, stockID: stockInfo.stock.id, stockDigest: stockInfo.digest, settings: $0)
        }
        let (cachedTexture, sessionGeneration) = lock.withLock { () -> (PooledTexture?, UInt64) in
            guard let sessionKey, let cached = cropSessionFilm, cached.key == sessionKey else {
                return (nil, cropSessionGeneration)
            }
            cropSessionHits += 1
            return (cached.texture, cropSessionGeneration)
        }
        let baseTexture: PooledTexture
        let gpuSeconds: Double
        if let cachedTexture {
            baseTexture = cachedTexture
            gpuSeconds = 0
        } else {
            let rendered = try renderer.render(entry.frame, settings: settings, reuseToneBase: true)
            baseTexture = rendered.image
            gpuSeconds = rendered.gpuSeconds
            if !cropped, entry.source != nil, let sessionKey, !decodeTurns.isDevelopRunning {
                lock.withLock {
                    guard decodeGeneration == generation, cropSessionGeneration == sessionGeneration else { return }
                    cropSessionFilm = (sessionKey, baseTexture)
                    cropSessionMisses += 1
                }
            }
        }
        let output = try applyGeometry(baseTexture, geometry: settings.geometry, applyCrop: cropped)
        let image = try withExtendedLifetime(output) {
            try displayImage(output.texture, space: space, maxPixelSize: maxPixelSize)
        }
        recordRenderTime(since: began, gpuSeconds: gpuSeconds)
        return image
    }

    private func recordRenderTime(since began: CFTimeInterval, gpuSeconds: Double) {
        let ended = CACurrentMediaTime()
        lock.withLock {
            renderTimes.append((ended, gpuSeconds, ended - began))
            if renderTimes.count > 256 { renderTimes.removeFirst(renderTimes.count - 256) }
        }
    }

    /// The GPU time and the whole time of the renders that ended since `since` (`CACurrentMediaTime`), oldest first.
    public func renderTimes(since: CFTimeInterval) -> [(gpu: Double, whole: Double)] {
        lock.withLock { renderTimes.filter { $0.ended >= since }.map { ($0.gpu, $0.whole) } }
    }

    /// Linear light in the working primaries as an 8-bit picture in `space`, its longer side at
    /// most `maxPixelSize`, area-resized in linear light as a long-edge develop is. Light above
    /// display white clips, and so do colours `space` cannot hold, as a develop into it clips them.
    func displayImage(_ texture: MTLTexture, space: OutputSpace, maxPixelSize: Int) throws -> CGImage {
        // While a develop runs, a context of its own, whose surfaces go with it.
        try Self.displayImage(texture, space: space, maxPixelSize: maxPixelSize, gpu: gpu, resize: resize,
                              context: decodeTurns.isDevelopRunning ? gpu.makeContext() : gpu.ciContext)
    }

    static func displayImage(_ texture: MTLTexture, space: OutputSpace, maxPixelSize: Int,
                             gpu: GPU, resize: AreaResize, context: @autoclosure () -> CIContext) throws -> CGImage {
        let scale = Double(maxPixelSize) / Double(max(texture.width, texture.height))
        let resized = scale < 1 ? try resize.resized(texture, scale: scale) : nil
        guard let image = CIImage(mtlTexture: resized?.texture ?? texture, options: [.colorSpace: gpu.workingColorSpace])
        else { throw EncodeError.imageCreation }
        let cgImage = context().createCGImage(image, from: image.extent, format: .RGBA8, colorSpace: space.colorSpace,
                                            deferred: false)
        withExtendedLifetime(resized) {}
        guard let cgImage else { throw EncodeError.imageCreation }
        return cgImage
    }
}

// MARK: Off-window previews

extension FilmPreviews {
    public func offWindowWork(for request: OffWindowPreviews.Request) throws -> OffWindowPreviews.Work {
        try offWindowPlan(for: request).work
    }

    public func offWindowPreview(_ request: OffWindowPreviews.Request) async throws -> OffWindowPreviews.Preview {
        try Task.checkCancellation()
        let tileGeneration = lock.withLock { learnedTileGeneration }
        let plan = try offWindowPlan(for: request), work = plan.work
        let (lease, turn) = try offWindowLane.reserve(work)
        let preview: OffWindowPreviews.Preview
        if let image = plan.image, work.isEmpty {
            preview = .init(image: image, source: plan.source, work: work, printLimits: plan.limits, cover: plan.coverage, lease: lease)
        } else {
            defer { offWindowLane.finishWork() }
            let result: Result<OffWindowPreviews.Preview, any Error>? = await QueuedWork.runStoppable(on: offWindowLane.queue, priority: .low) {
                [self] stopped in
                Result {
                    func check() throws {
                        if stopped() { throw CancellationError() }
                        try offWindowLane.check(turn)
                        guard SourceStamp.of(request.frame.url) == plan.source else { throw OffWindowPreviews.Failure.sourceChanged }
                        guard isCurrentDecode(plan.generation) else { throw OffWindowPreviews.Failure.unavailable }
                    }
                    try check()
                    // A queued miss holds no decode turn. A newly requested window operation goes ahead at the next stage.
                    var waiting = false
                    while try !offWindowLane.begin(turn, turns: decodeTurns, queuesBusy: { hasInteractivePreviewWork }) {
                        if !waiting {
                            note("off-window \(request.frame.name) \(request.pixels) waiting")
                            waiting = true
                        }
                        try check()
                        Thread.sleep(forTimeInterval: 0.01)
                    }
                    note("off-window \(request.frame.name) \(request.pixels) +")
                    defer {
                        decodeTurns.endPreview()
                        note("off-window \(request.frame.name) \(request.pixels) -")
                    }
                    func yieldToWindow() throws {
                        try check()
                        while offWindowLane.hasWindowWork || hasInteractivePreviewWork {
                            Thread.sleep(forTimeInterval: 0.01)
                            try check()
                        }
                    }
                    do {
                        return try autoreleasepool {
                            try OffWindowPreviews.make(request, plan: plan, lease: lease,
                                                       patches: patches, seeds: maskSeeds, check: yieldToWindow)
                        }
                    } catch {
                        try check()
                        throw OffWindowPreviews.Failure.unavailable
                    }
                }
            }
            try Task.checkCancellation()
            try offWindowLane.check(turn)
            guard let result else { throw OffWindowPreviews.Failure.unavailable }
            preview = try result.get()
        }
        try Task.checkCancellation()
        guard SourceStamp.of(request.frame.url) == plan.source else { throw OffWindowPreviews.Failure.sourceChanged }
        guard isCurrentDecode(plan.generation) else { throw OffWindowPreviews.Failure.unavailable }
        if work.contains(.cover), let coverage = preview.cover, let scene = plan.coverScene,
           let mask = plan.mask, mask.isEnabled, let cover = request.cover, case .film(_, let settings) = request.picture {
            let key = OffWindowPreviews.coverKey(scene: scene.id, mask: mask, version: settings.manual.adjustments.masks.version,
                                                 fractions: cover.fractions)
            lock.withLock {
                if decodeGeneration == plan.generation && learnedTileGeneration == tileGeneration {
                    renderedImages.storeOffWindowCover(coverage, for: key)
                }
            }
        }
        return preview
    }

    private var hasInteractivePreviewWork: Bool {
        refineQueue.operations.contains { $0.isExecuting || (!$0.isCancelled && !$0.isFinished) }
            || [decodeQueue, renderQueue].contains { queue in
                queue.operations.contains {
                    $0.queuePriority.rawValue >= Operation.QueuePriority.high.rawValue
                        && ($0.isExecuting || (!$0.isCancelled && !$0.isFinished))
                }
            }
    }

    private func offWindowPlan(for request: OffWindowPreviews.Request) throws -> OffWindowPreviews.Plan {
        guard (1...OffWindowPreviews.maximumLongSide).contains(request.pixels) else { throw OffWindowPreviews.Failure.invalidRequest }
        let generation = lock.withLock { decodeGeneration }
        guard let source = SourceStamp.of(request.frame.url) else { throw OffWindowPreviews.Failure.sourceUnavailable }
        let scene: (key: String, route: DecoderRoute)? = lensLock.withLock {
            guard let kept = lenses[request.frame.url.path], kept.source == source, let decoder = kept.decoder else { return nil }
            let settings = request.picture.lens
            let correction = kept.applied.first { $0.settings == settings }?.lens ?? LensResolver.resolve(kept.file, settings: settings)
            return (Self.key(request.frame, source, decoder, correction), OffWindowPreviews.route(for: decoder))
        }
        let decode = scene?.key, route = scene?.route ?? decoderChoices.route

        switch request.picture {
        case .film(let index, let settings):
            guard let stock = stockEntry(index) else { throw OffWindowPreviews.Failure.invalidRequest }
            let masks = settings.manual.adjustments.masks
            var mask: Mask?
            if let cover = request.cover {
                let box = cover.fractions
                guard box.minX >= 0, box.minY >= 0, box.maxX <= 1, box.maxY <= 1, !box.isEmpty else {
                    throw OffWindowPreviews.Failure.invalidRequest
                }
                if let slot = masks.masks.firstIndex(where: { $0.id == cover.maskID }) {
                    let selected = masks.masks[slot]
                    if selected.isEnabled, !selected.components.isEmpty, selected.pendingSmart.isEmpty {
                        mask = selected
                        if !MaskRefiner.perPixelSlots(masks.masks).contains(slot) {
                            mask?.adjustments = .identity
                            mask?.balance = .neutral
                        }
                    }
                }
            }
            let picture = decode.flatMap { decode in
                renderedImages.peekPicture(filmKey(decode, index, stock, settings, request.space, request.pixels, frameSized: true, refined: true))
                    ?? renderedImages.peekPicture(filmKey(decode, index, stock, settings, request.space, request.pixels, frameSized: true))
                    ?? renderedImages.peekPicture(filmKey(decode, index, stock, settings, request.space, request.pixels))
            }
            let coverage: RegionCoverage?
            if let scene = picture?.scene, let mask, let cover = request.cover {
                coverage = renderedImages.peekCover(OffWindowPreviews.coverKey(scene: scene.id, mask: mask, version: masks.version,
                                                                               fractions: cover.fractions))
            } else {
                coverage = nil
            }
            let probe = request.printLimits ? Self.printLimitsProbe(settings) : nil
            let limits = probe.flatMap { probe in
                let key = PrintLimitsKey(stockID: stock.stock.id, stockDigest: stock.digest, settings: probe, space: request.space)
                return renderersLock.withLock { printLimitsMade[key] }
            }
            // The film passes an off-window render makes are the look's own: its process and print medium resolved.
            return .init(source: source, generation: generation, route: route, stock: resolvedStock(for: stock, settings: settings).stock,
                         image: picture?.image,
                         coverScene: picture?.scene, mask: mask, coverage: coverage, probe: probe, limits: limits)
        case .neutral:
            guard request.cover == nil else { throw OffWindowPreviews.Failure.invalidRequest }
            let image = decode.flatMap { decode in
                renderedImages.peek(neutralKey(decode, space: request.space, pixels: request.pixels, refined: true))
                    ?? renderedImages.peek(neutralKey(decode, space: request.space, pixels: request.pixels))
            }
            return .init(source: source, generation: generation, route: route, stock: nil, image: image,
                         coverScene: nil, mask: nil, coverage: nil, probe: nil, limits: request.printLimits ? .display : nil)
        }
    }
}

// MARK: Smart masks' input

extension FilmPreviews {
    /// What the model is given to take an object out of `frame` (docs/remove-plan.md, section 4.3): the full-size decode before the
    /// lens warp, with `lens`'s removals that are on composited, cut to `box`, its top row first. `lens` holds the removals made
    /// before the one being made or made again, so a removal never sees a later one; its lens values play no part, since nothing
    /// is warped.
    ///
    /// Cut from the decode the frame view holds of the whole raw when it has one, as at 100 %, and otherwise from a decode of its
    /// own in the develop's tiles, which nothing keeps: 262 MB at 33 MP for as long as the cut takes, while a develop runs after
    /// its frames (`DecodeTurns`). Only the crop is copied, so the frame view's decode stays as it was. Throws
    /// `CancellationError` when the task was cancelled or a roll reset or a develop's trim let the work go, the decoder's error
    /// when the raw cannot be decoded, and `RemovalError.invalid` for a box outside the frame or a raw that changed meanwhile.
    public func removalInput(_ frame: Frame, lens: LensSettings, box: RemovalPatch.Box) async throws -> RemovalPipeline.Crop {
        try Task.checkCancellation()
        let generation = lock.withLock { decodeGeneration }
        let path = frame.url.path, removals = lens.removals
        // The decode before the stage is one whatever the lens settings, so the frame view's is found by its file, not its key.
        let held = lock.withLock { frameLinear.last(where: { $0.key.hasPrefix(path + "|") })?.entry }.flatMap { entry in
            entry.source != nil && entry.input.map { $0.lens == nil && LensStage.isFullSize($0) } == true ? entry : nil
        }
        let made: Result<RemovalPipeline.Crop, any Error>? = await QueuedWork.runStoppable(on: held == nil ? decodeQueue : renderQueue,
                                                                                         priority: .high) { [self] stopped in
            func halted() -> Bool { stopped() || !isCurrentDecode(generation) }
            guard !halted() else { return nil }
            let decoded: LinearFrame, source: SourceStamp
            if let held, let input = held.input, let stamp = held.source {
                (decoded, source) = (input, stamp)
            } else {
                guard let snapshot = FrameHeaders.shared.current(frame) else { return .failure(RemovalError.invalid("the raw cannot be read")) }
                note("removal-input-turn \(frame.name) +")
                guard decodeTurns.beginPreview(stopped: halted) else {
                    note("removal-input-turn \(frame.name) -")
                    return nil
                }
                note("removal-input-turn \(frame.name) -")
                note("removal-input-decode \(frame.name) +")
                // The develop's own decode, in its tiles, since its pixels are the ones the patch is laid into.
                var options = DecodeOptions()
                options.tileSize = RollDeveloper.decodeTile
                options.learnedTileSize = lock.withLock { _learnedDecodeTile }
                options.lensCorrection = false
                let result = Result { try frames.decode(frame, with: decoder, options: options, stopped: halted) }
                decodeTurns.endPreview()
                note("removal-input-decode \(frame.name) -")
                trimWhenIdle()
                switch result {
                case .failure(let error): return .failure(error)
                case .success(let whole):
                    lock.withLock { _lastRemovalInputTile = whole.pins?.tileSize }
                    (decoded, source) = (whole, snapshot.source)
                }
            }
            guard !halted() else { return nil }
            note("removal-input \(frame.name) +")
            decodeTurns.beginRender()
            let crop = Result {
                try RemovalPipeline.Crop(box: box, rgb: lensStage.removalInput(decoded, removals: removals, box: box),
                                         decoder: decoded.decoderVersion)
            }
            decodeTurns.endRender()
            note("removal-input \(frame.name) -")
            // A raw that changed during its decode gives pixels of neither version: no removal is made from them.
            guard SourceStamp.of(frame.url) == source else { return .failure(RemovalError.invalid("the raw changed while it was read")) }
            return crop
        }
        guard let made else { throw CancellationError() }
        return try made.get()
    }

    /// The picture smart masks are made from for `frame` (`MaskInputPicture`, docs/masking-plan.md section 3): made from the decode the
    /// frame view holds of it when that is at least `MaskInputPicture.longSide` long or the whole raw, and otherwise from a decode of
    /// its own at that size, which nothing keeps, so the frame view's decode stays as it was. The last one made is kept for the next
    /// mask on the frame (17.5 MB at 2560 × 1707, counted by the develop's gate and let go by `trimForDevelop`). From a held decode
    /// it costs the print's pass, the resize and the read back (S1b: 3 to 5 ms of GPU and 2 ms); a decode of its own adds the
    /// decode, while a develop runs after its frames (`DecodeTurns`). `nil` when the raw cannot be decoded, changed meanwhile, or the
    /// task was cancelled.
    public func maskInputPicture(_ frame: Frame, lens: LensSettings, priority: Operation.QueuePriority = .high) async -> MaskInputPicture? {
        guard !Task.isCancelled else { return nil }
        let generation = lock.withLock { decodeGeneration }
        let decodeKey = cachedKey(frame, lens: lens)
        if let kept = lock.withLock({ maskInput }), kept.key == decodeKey { return kept.picture }
        let held = peekFrameEntry(decodeKey).flatMap { entry in
            MaskInputPicture.canBeMade(fromDecodeLongSide: entry.longSide, scale: entry.frame.scale) && entry.source != nil ? entry : nil
        }
        return await QueuedWork.runStoppable(on: held == nil ? decodeQueue : renderQueue, priority: priority) { [self] stopped in
            func halted() -> Bool { stopped() || !isCurrentDecode(generation) }
            guard !halted() else { return nil }
            let entry: LinearEntry
            if let held {
                entry = held
            } else {
                guard let snapshot = FrameHeaders.shared.current(frame) else { return nil }
                note("mask-input-turn \(frame.name) +")
                guard decodeTurns.beginPreview(stopped: halted) else {
                    note("mask-input-turn \(frame.name) -")
                    return nil
                }
                note("mask-input-turn \(frame.name) -")
                note("mask-input-decode \(frame.name) +")
                let lens = self.lens(frame, snapshot.source, lens)
                var options = Self.frameDecodeOptions(longSide: MaskInputPicture.longSide)
                options.lensCorrection = false
                let result = try? lensStage.correct(frames.decode(frame, with: decoder, options: options, stopped: halted), with: lens)
                decodeTurns.endPreview()
                note("mask-input-decode \(frame.name) -")
                trimWhenIdle()
                // A raw that changed during its decode gives a picture of neither version: no mask is made from it.
                guard let result, !halted(), SourceStamp.of(frame.url) == snapshot.source else { return nil }
                entry = LinearEntry(result, requested: MaskInputPicture.longSide, source: snapshot.source, info: nil)
            }
            note("mask-input \(frame.name) +")
            decodeTurns.beginRender()
            let picture = try? maskInputLock.withLock { () throws -> MaskInputPicture in
                if maskInputMaker == nil { maskInputMaker = try MaskInputPictureMaker(gpu: gpu) }
                return try maskInputMaker!.make(from: entry.frame)
            }
            decodeTurns.endRender()
            note("mask-input \(frame.name) -")
            guard let picture, !halted(), let source = entry.source, SourceStamp.of(frame.url) == source else { return nil }
            lock.withLock {
                guard decodeGeneration == generation else { return }
                maskInput = (keepKey(frame, madeFrom: entry), picture)
            }
            return picture
        }
    }
}

/// A print's own white and black in the frame view's 8-bit codes (`FilmPreviews.printLimits`).
public struct PrintLimits: Sendable, Equatable {
    public var white: SIMD3<UInt8>
    public var black: SIMD3<UInt8>

    public init(white: SIMD3<UInt8>, black: SIMD3<UInt8>) {
        self.white = white
        self.black = black
    }

    /// The display's own ends, for a picture without a print.
    public static let display = PrintLimits(white: SIMD3(repeating: 255), black: .zero)
}

private struct PrintLimitsKey: Hashable {
    var stockID: String
    var stockDigest: String
    var settings: DevelopSettings
    var space: OutputSpace
}

// MARK: The brush

extension FilmPreviews {
    /// What a brush painted on `frame` is laid over: the picture its canvas covers, the full-size upright picture every render of the
    /// frame asks its coverage by, and the `MaskFrame` its strokes record. From the frame view's decode held for the raw as it is now,
    /// so the canvas a stroke paints is the one the print reads; `nil` until one is held.
    public func brushPicture(for frame: Frame, lens: LensSettings) -> (picture: MaskSpace, frame: MaskFrame)? {
        guard let entry = peekFrameEntry(cachedKey(frame, lens: lens)), entry.source != nil, let picture = try? entry.frame.maskPicture,
              let made = try? Self.maskFrame(of: frame, pictureWidth: picture.width, pictureHeight: picture.height,
                                             decoderVersion: entry.frame.decoderVersion,
                                             lensCorrection: entry.frame.pins?.lensCorrection ?? true, geometry: entry.frame.lens?.geometry)
        else { return nil }
        return (picture, made)
    }

    /// The frame a mask is drawn or found on, as its components record it (`MaskFrame`): `frame`'s orientation, the decode's
    /// full-size upright picture, the decoder that made it and whether it corrected the lens. The brush (`brushPicture`) and smart
    /// masks (`BundledSmartMasks`, from the input picture's `source`) both take it from here, so a selection painted instead and a
    /// brush beside it on one frame record the same frame.
    public static func maskFrame(of frame: Frame, pictureWidth: Int, pictureHeight: Int, decoderVersion: String,
                                 lensCorrection: Bool, geometry: LensGeometry?) throws -> MaskFrame {
        try MaskFrame(orientation: Int(frame.info.orientation.rawValue), width: pictureWidth, height: pictureHeight,
                      decoder: DecoderChoice.of(decoderVersion: decoderVersion), lensCorrection: lensCorrection, geometry: geometry)
    }

    /// A stroke on `mask`'s brush `component` on `frame`, on this previews' own GPU: its canvas registers with the field cache the frame
    /// view's renders read, so the print follows the stroke without laying it (`BrushStrokeSession`). A mask holding a smart selection,
    /// as Sky with a Subtract brush, is refined on the frame view's held decode with the library's seeds, as its print is, so the
    /// stroke's overlay shows what the print will (D); without that decode the session refuses at the press. A Follow edges stroke reads
    /// that decode too, for its colour test and the refinement it measures with as it ends (L), and a brush with Follow edges strokes reads
    /// their measured shapes through the same seeds, whether the mask is on or off (`BrushStrokeSession.needsRefinement`). The UI's
    /// thread only.
    public func brushStrokeSession(frame: Frame, lens: LensSettings, picture: MaskSpace, mask: Mask, component: Int, settings: BrushSettings,
                                   constraint: StrokeSampler.Constraint) throws -> BrushStrokeSession {
        var refinement: MaskRefinementSession?
        if BrushStrokeSession.needsRefinement(mask: mask, settings: settings), let entry = peekFrameEntry(cachedKey(frame, lens: lens)), entry.source != nil {
            refinement = gpu.maskRefiner.session(for: entry.frame, picture: picture, seeds: maskSeeds)
        }
        return try BrushStrokeSession(gpu: gpu, picture: picture, mask: mask, component: component, settings: settings,
                                      constraint: constraint, refinement: refinement)
    }

    /// `selection`'s refined coverage on `frame`, as the print reads it (D: the field the bake reads, refined on the frame view's held
    /// decode with the library's seeds, blurred by its Feather), sampled bilinearly at each pixel's centre of a `width` by `height` picture, 0 to 255, top row
    /// first, Background not yet turned over (the caller's composition does that, as the bake's does). The refiner builds the field
    /// once a seed and decode and keeps it; the few sizes the overlay asks for are kept here too, so a refresh, a hover back or a
    /// gradient moving beside the selection reads no GPU. `nil` while no decode of `frame` is held or the seed cannot be read: the
    /// overlay then shows the seed as stored. Any thread.
    public func refinedSelection(_ selection: SmartSelection, on frame: Frame, lens: LensSettings, width: Int, height: Int) -> [UInt8]? {
        guard width > 0, height > 0, let raster = selection.raster, let entry = peekFrameEntry(cachedKey(frame, lens: lens)), entry.source != nil,
              let picture = try? entry.frame.maskPicture else { return nil }
        let key = RefinedOverlayKey(guide: entry.frame.maskGuide, raster: raster.id, kind: selection.kind, feather: selection.feather,
                                    edge: selection.edge, width: width, height: height)
        if let kept = lock.withLock({ () -> [UInt8]? in
            guard let index = refinedOverlays.lastIndex(where: { $0.key == key }) else { return nil }
            let found = refinedOverlays.remove(at: index)
            refinedOverlays.append(found)
            refinedOverlayCounts.kept += 1
            return found.values
        }) { return kept }
        let session = gpu.maskRefiner.session(for: entry.frame, picture: picture, seeds: maskSeeds)
        guard let field = try? withExtendedLifetime(entry.frame, { try session.field(for: selection) }) else { return nil }
        let values = Self.sampled(field, width: width, height: height)
        lock.withLock {
            refinedOverlayCounts.made += 1
            refinedOverlays.removeAll { $0.key == key }
            refinedOverlays.append((key, values))
            if refinedOverlays.count > Self.refinedOverlaysKept { refinedOverlays.removeFirst(refinedOverlays.count - Self.refinedOverlaysKept) }
        }
        return values
    }

    /// `mask`'s coverage over `fractions` of the picture on `frame`, as the print reads it on the decode the film `pixels` long was made from
    /// (`GPU.regionCoverage`: the same kernel code the render runs, tier 2 included), for the overlay's sharp raster at a settled zoom; its
    /// pixels are that decode's own texels, up to `MaskRegion.maximumLongSide`. A film outlives its decode, so a film taken from the render cache
    /// can be up with a smaller decode held: this then waits for that film's decode, which a next render there needs anyway, rather than read
    /// another picture's edge. `nil` when it cannot be made or `fractions` covers nothing.
    public func regionCoverage(of mask: Mask, version: String, on frame: Frame, lens: LensSettings, pixels: Int, fractions: CGRect) async -> RegionCoverage? {
        offWindowLane.beginWindowWork()
        defer { offWindowLane.endWindowWork() }
        let side = Self.frameDecodeSide(forPixels: pixels)
        let (generation, tileGeneration) = lock.withLock { (decodeGeneration, learnedTileGeneration) }
        var held = peekFrameEntry(cachedKey(frame, lens: lens))
        if held?.fits(side) != true {
            held = await frameDecode(frame, lens: lens, longSide: side, priority: .high, generation: generation)
        }
        guard let entry = held, entry.fits(side), let source = entry.source else { return nil }
        let key = OffWindowPreviews.coverKey(scene: entry.id, mask: mask, version: version, fractions: fractions)
        guard let coverage = OffWindowPreviews.coverage(on: entry.frame, fractions: fractions, values: { region in
            regionCoverageValues(of: mask, version: version, on: entry.frame, region: region)
        }), SourceStamp.of(frame.url) == source else { return nil }
        lock.withLock {
            if mask.isEnabled && decodeGeneration == generation && learnedTileGeneration == tileGeneration {
                renderedImages.storeCover(coverage, for: key)
            }
        }
        return coverage
    }

    private func regionCoverageValues(of mask: Mask, version: String, on frame: LinearFrame, region: MaskRegion) -> [UInt8]? {
        do {
            let values = try gpu.regionCoverage(of: mask, version: version, on: frame, region: region, seeds: maskSeeds)
            lock.withLock { regionCoverageFailure = nil }
            return values
        } catch {
            lock.withLock { regionCoverageFailure = "\(error)" }
            return nil
        }
    }

    /// A refined field (`r16Float`, the picture's bottom row first, as every slice) read back and sampled bilinearly at each pixel's
    /// centre of `width` by `height`, top row first, in 8 bits.
    static func sampled(_ field: MTLTexture, width: Int, height: Int) -> [UInt8] {
        let fw = field.width, fh = field.height
        var halves = [Float16](repeating: 0, count: fw * fh)
        halves.withUnsafeMutableBytes {
            field.getBytes($0.baseAddress!, bytesPerRow: fw * 2, from: MTLRegionMake2D(0, 0, fw, fh), mipmapLevel: 0)
        }
        var out = [UInt8](repeating: 0, count: width * height)
        halves.withUnsafeBufferPointer { plane in
            for y in 0..<height {
                // The picture's row y is the field's row fh - 1 - y.
                let fy = min(max(Float(fh) - (Float(y) + 0.5) / Float(height) * Float(fh) - 0.5, 0), Float(fh - 1))
                let y0 = Int(fy), y1 = min(y0 + 1, fh - 1), ty = fy - Float(y0)
                for x in 0..<width {
                    let fx = min(max((Float(x) + 0.5) / Float(width) * Float(fw) - 0.5, 0), Float(fw - 1))
                    let x0 = Int(fx), x1 = min(x0 + 1, fw - 1), tx = fx - Float(x0)
                    let a = Float(plane[y0 * fw + x0]) * (1 - tx) + Float(plane[y0 * fw + x1]) * tx
                    let b = Float(plane[y1 * fw + x0]) * (1 - tx) + Float(plane[y1 * fw + x1]) * tx
                    out[y * width + x] = UInt8(min(255, max(0, (a * (1 - ty) + b * ty) * 255 + 0.5)))
                }
            }
        }
        return out
    }

    /// Compiles the brush's kernels off the caller's thread, so the first press does not wait for them: an empty canvas for
    /// `picture`, which costs a clear once compiled; with `followEdges`, Follow edges' library and the refiner's kernels too, which its
    /// strokes need at their press and their release.
    public func prepareBrush(picture: MaskSpace, followEdges: Bool = false) async {
        let cache = gpu.maskFields, refiner = gpu.maskRefiner
        await Task.detached(priority: .userInitiated) {
            _ = try? cache.canvas(for: BrushCanvasKey(size: MaskFieldSize(picture: picture), version: MaskSet.currentVersion, strokes: []))
            if followEdges {
                try? cache.prepareFollowEdges()
                try? refiner.prepare()
            }
        }.value
    }
}

/// A mask's coverage over a part of a picture (`FilmPreviews.regionCoverage`): 0 to 255, top row first, `width` by `height`, and the fractions
/// of the picture it covers, on the decode's own texels.
public struct RegionCoverage: Sendable, Equatable {
    public var values: [UInt8]
    public var width: Int
    public var height: Int
    public var fractions: CGRect

    public init(values: [UInt8], width: Int, height: Int, fractions: CGRect) {
        self.values = values
        self.width = width
        self.height = height
        self.fractions = fractions
    }
}

/// One refined selection at one of the overlay's sizes, on one decode (`FilmPreviews.refinedSelection`).
struct RefinedOverlayKey: Hashable {
    var guide: MaskGuideID
    var raster: RasterID
    var kind: SmartKind
    /// The selection's Feather: the field the overlay samples is the blurred one.
    var feather: Float
    /// The selection's edge: a raster refined as `crisp` is not the one the same pixels make as `guided`.
    var edge: SmartEdge
    var width: Int
    var height: Int
}

extension FilmPreviews {
    private struct RegistrationFrame: Sendable {
        let raster: SceneColorRaster
        let features: SceneColorFeatures
        let heads: [SceneRepeat.Head]?
    }

    private final class KeptSceneLink {
        let evidence: SceneColorRegistration.Evidence
        init(_ evidence: SceneColorRegistration.Evidence) { self.evidence = evidence }
    }

    private final class KeptSceneRepeat {
        let check: SceneRepeat.Check
        init(_ check: SceneRepeat.Check) { self.check = check }
    }

    package struct SceneColorAudit: Encodable, Sendable {
        package let boundaries: Int
        package var decodedPreviews = 0
        package var cachedLinks = 0
        package var registrationSeconds = 0.0
        package var printSeconds = 0.0
        package var proposalSeconds = 0.0
        package var repeatEligible = 0
        package var repeatScreened = 0
        package var cachedRepeats = 0
        package var sceneRepeats: [SceneRepeatReceipt] = []
        var links: [Link] = []
        var groups: [Group] = []
        var repeatProbes: [RepeatProbe] = []

        struct RepeatProbe: Encodable, Sendable {
            let a: String
            let b: String
            let proposal: SceneRepeat.Proposal
            let check: SceneRepeat.Check?
            let outcome: String
            let fit: MaterialResidual.Audit?
        }

        struct Link: Encodable, Sendable {
            let a: String
            let b: String
            let evidence: SceneColorRegistration.Evidence?
        }

        struct RepeatCheck: Encodable, Sendable {
            let index: Int
            let target: String
            let check: SceneRepeat.Check
        }

        struct Group: Encodable, Sendable {
            let reference: String
            let members: [String]
            var commonCast: SIMD3<Float>?
            var localPaperStops: [String: SIMD3<Float>] = [:]
            var trials: [Trial] = []
            var repeatChecks: [RepeatCheck]?
            var commonPrints: [String: CommonRecipeEvidence]?
            var materialPrints: [String: MaterialResidual.Audit]?
            var status: String
        }

        struct Trial: Encodable, Sendable {
            let strength: Float
            var method: String = "prior-live"
            var frameProbes: [String: SceneColorPrint.FrameProbe] = [:]
            var pairProbes: [String: SceneColorPrint.PairProbe] = [:]
            var status: String
        }
    }

    func cacheSceneEvidence(first: Frame, sourceA: SourceStamp, second: Frame, sourceB: SourceStamp,
                            materialMode: Bool, evidence: SceneColorRegistration.Evidence,
                            repeatCheck: SceneRepeat.Check? = nil, windowCheck: SceneRepeat.Check? = nil) {
        let base = "\(sourceA):\(sourceB):\(decoderChoices.choice(for: first.url)):\(decoderChoices.choice(for: second.url))"
        sceneColorEvidence.setObject(KeptSceneLink(evidence), forKey: "\(base):\(materialMode)" as NSString)
        if let repeatCheck {
            sceneRepeatEvidence.setObject(KeptSceneRepeat(repeatCheck), forKey: base as NSString)
        }
        if let windowCheck {
            sceneRepeatEvidence.setObject(KeptSceneRepeat(windowCheck), forKey: "\(base):window" as NSString)
        }
    }

    /// Registration is on the fixed-daylight, unwarped sensor view. The preservation
    /// check uses the ordinary lens-corrected preview, stock renderer and TIFF conversion.
    package func unattendedSceneColor(_ input: SequenceAims.Input, aims: [URL: PrintAim], stockDigest: String,
                                      sources: [URL: SourceStamp]) async -> (aims: [URL: PrintAim], audit: SceneColorAudit) {
        let windows = SceneColor.windows(input, aims: aims), frames = input.frames
        var audit = SceneColorAudit(boundaries: windows.count)
        let materialMode = input.controls.labBalance == .autoMaterialPrint
        guard materialMode || !windows.isEmpty else { return (aims, audit) }
        let generation = lock.withLock { decodeGeneration }
        var result = aims, used = Set<Int>()
        var repeatMembers = Set<Int>()
        var previews: [Int: RegistrationFrame] = [:]
        var attempted = Set<Int>()
        var sessionLinks: [String: KeptSceneLink] = [:]
        var sessionFailures = Set<String>()

        func load(_ index: Int, source: SourceStamp) async -> RegistrationFrame? {
            if attempted.contains(index) { return previews[index] }
            attempted.insert(index)
            let preview = await registrationFrame(frames[index], source: source, generation: generation, detectHeads: materialMode)
            if let preview {
                audit.decodedPreviews += 1
                previews[index] = preview
            }
            return preview
        }

        func cacheKey(_ a: Int, _ b: Int, _ sa: SourceStamp, _ sb: SourceStamp) -> NSString {
            "\(sa):\(sb):\(decoderChoices.choice(for: frames[a])):\(decoderChoices.choice(for: frames[b]))" as NSString
        }

        func canSharePrint(_ evidence: SceneColorRegistration.Evidence) -> Bool {
            materialMode ? evidence.authorizesMaterialPrint : evidence.verifiesScene
        }

        func link(_ a: Int, _ b: Int) async -> SceneColorRegistration.Evidence? {
            let first = frames[a], second = frames[b]
            let id = "\(a):\(b)"
            if let seen = sessionLinks[id] { return seen.evidence }
            if sessionFailures.contains(id) { return nil }
            let began = ContinuousClock.now
            var observed: SceneColorRegistration.Evidence?
            defer {
                audit.registrationSeconds += Self.elapsed(since: began)
                audit.links.append(.init(a: first.name, b: second.name, evidence: observed))
                if let observed { sessionLinks[id] = KeptSceneLink(observed) }
                else { sessionFailures.insert(id) }
            }
            guard let sa = sources[first.url], let sb = sources[second.url],
                  SourceStamp.of(first.url) == sa, SourceStamp.of(second.url) == sb,
                  let x = first.info.sceneEV100, let y = second.info.sceneEV100 else { return nil }
            let key = "\(cacheKey(a, b, sa, sb)):\(materialMode)" as NSString
            if let kept = sceneColorEvidence.object(forKey: key) {
                audit.cachedLinks += 1
                observed = kept.evidence
                return kept.evidence
            }
            guard let one = await load(a, source: sa), let two = await load(b, source: sb) else { return nil }
            let evidence = await QueuedWork.runStoppable(on: renderQueue, priority: .high) { stopped in
                SceneColorRegistration.match(one.raster, featuresA: one.features, two.raster, featuresB: two.features,
                                             exposure: Float(x - y), checkBackdropOverlap: materialMode, stopped: stopped)
            }
            guard let evidence, !Task.isCancelled, isCurrentDecode(generation),
                  SourceStamp.of(first.url) == sa, SourceStamp.of(second.url) == sb else { return nil }
            sceneColorEvidence.setObject(KeptSceneLink(evidence), forKey: key)
            observed = evidence
            return evidence
        }

        func repeatCheck(_ a: Int, _ b: Int, evidence: SceneColorRegistration.Evidence,
                         window: Bool = false) async -> SceneRepeat.Check? {
            let first = frames[a], second = frames[b]
            guard let sa = sources[first.url], let sb = sources[second.url],
                  SourceStamp.of(first.url) == sa, SourceStamp.of(second.url) == sb,
                  let evA = first.info.sceneEV100, let evB = second.info.sceneEV100 else { return nil }
            let camera = Float(evA - evB)
            let base = cacheKey(a, b, sa, sb)
            let key = (window ? "\(base):window" : base as String) as NSString
            if let cached = sceneRepeatEvidence.object(forKey: key) {
                audit.cachedRepeats += 1
                return cached.check
            }
            guard let one = await load(a, source: sa), let two = await load(b, source: sb) else { return nil }
            let began = ContinuousClock.now
            let check = await QueuedWork.runStoppable(on: renderQueue, priority: .high) { stopped in
                guard !stopped() else { return nil as SceneRepeat.Check? }
                return window
                    ? SceneRepeat.verifyWindow(one.raster, headsA: one.heads, two.raster, headsB: two.heads,
                                               registration: evidence, cameraShift: camera)
                    : SceneRepeat.verify(one.raster, headsA: one.heads, two.raster, headsB: two.heads,
                                         registration: evidence, cameraShift: camera)
            } ?? nil
            audit.registrationSeconds += Self.elapsed(since: began)
            if let check, !Task.isCancelled, isCurrentDecode(generation) {
                sceneRepeatEvidence.setObject(KeptSceneRepeat(check), forKey: key)
            }
            return check
        }

        func verifyWindowPair(_ a: Int, _ b: Int, evidence: SceneColorRegistration.Evidence)
            async -> (decision: SceneRepeat.WindowDecision, check: SceneRepeat.Check?) {
            guard materialMode else {
                let ok = evidence.verifiesScene
                return (.init(authorized: ok, match: nil, veto: nil,
                              status: ok ? "verified" : "registration-abstained"), nil)
            }
            guard evidence.authorizesMaterialPrint else {
                return (SceneRepeat.windowDecision(evidence: evidence, check: nil), nil)
            }
            let check = await repeatCheck(a, b, evidence: evidence, window: true)
            let intent = SceneRepeat.hasCaptureIntent(frames[a], frames[b])
            return (SceneRepeat.windowDecision(evidence: evidence, check: check, captureIntent: intent), check)
        }

        for window in windows {
            guard !Task.isCancelled, isCurrentDecode(generation) else { break }
            let left = window.boundary, right = left + 1
            previews = previews.filter { $0.key >= left - 1 }
            guard !used.contains(left), !used.contains(right) else { continue }
            guard let boundary = await link(left, right) else {
                audit.groups.append(.init(reference: frames[left].name, members: [frames[left].name, frames[right].name],
                                          status: "registration-abstained"))
                continue
            }
            let boundaryGate = await verifyWindowPair(left, right, evidence: boundary)
            guard boundaryGate.decision.authorized else {
                var group = SceneColorAudit.Group(reference: frames[left].name,
                                                  members: [frames[left].name, frames[right].name],
                                                  status: boundaryGate.decision.status)
                if let check = boundaryGate.check {
                    group.repeatChecks = [.init(index: right, target: frames[right].name, check: check)]
                }
                audit.groups.append(group)
                if materialMode, let match = boundaryGate.decision.match, let veto = boundaryGate.decision.veto {
                    repeatMembers.formUnion([left, right])
                    audit.sceneRepeats.append(.init(reference: frames[left].url.lastPathComponent,
                                                    target: frames[right].url.lastPathComponent,
                                                    match: match, color: veto))
                }
                continue
            }
            var members = [left, right]
            var contextEdges: (left: SceneColorRegistration.Evidence, right: SceneColorRegistration.Evidence)?
            var pairChecks: [(Int, SceneRepeat.Check)] = boundaryGate.check.map { [(right, $0)] } ?? []
            var pairMatches: [Int: SceneRepeatReceipt.Match] = boundaryGate.decision.match.map { [right: $0] } ?? [:]
            if let context = window.earlierContext, !used.contains(context),
               let sameSide = await link(context, left) {
                let leftGate = await verifyWindowPair(context, left, evidence: sameSide)
                if leftGate.decision.authorized, let direct = await link(context, right) {
                    let rightGate = await verifyWindowPair(context, right, evidence: direct)
                    if rightGate.decision.authorized {
                        members.insert(context, at: 0)
                        contextEdges = (sameSide, direct)
                        pairChecks = [(left, leftGate.check), (right, rightGate.check)].compactMap { index, check in
                            check.map { (index, $0) }
                        }
                        pairMatches = [:]
                        if let match = leftGate.decision.match { pairMatches[left] = match }
                        if let match = rightGate.decision.match { pairMatches[right] = match }
                    }
                }
            }
            let reference = members[0]
            var group = SceneColorAudit.Group(reference: frames[reference].name, members: members.map { frames[$0].name },
                                               status: "print-abstained")
            if !pairChecks.isEmpty {
                group.repeatChecks = pairChecks.map { .init(index: $0.0, target: frames[$0.0].name, check: $0.1) }
            }
            let began = ContinuousClock.now
            if input.controls.labBalance.usesCommonPrint {
                let pairs = contextEdges.map { [(left, $0.left), (right, $0.right)] } ?? [(right, boundary)]
                var corrections = commonPrints(reference: reference, pairs: pairs, input: input, aims: aims,
                                               stockDigest: stockDigest, audit: &group)
                if input.controls.labBalance == .autoMaterialPrint, !corrections.isEmpty {
                    var guides: [Int: MaterialGuide] = [:]
                    for index in members {
                        let frame = frames[index]
                        guard let source = sources[frame.url], let registration = await load(index, source: source),
                              var print = aims[frame.url] else { continue }
                        print.commonPrint = corrections[index]
                        let settings = input.controls.settings(for: input.stock, digest: stockDigest, aim: print)
                        guides[index] = await materialGuide(frame, source: source, registration: registration,
                                                            stock: input.stock, settings: settings, generation: generation)
                    }
                    if let anchor = guides[reference] {
                        var material: [String: MaterialResidual.Audit] = [:]
                        var middleLink: MaterialRegistration.Link?
                        for (index, evidence) in pairs {
                            let frame = frames[index]
                            guard let target = guides[index], let direct = await materialLink(anchor, target, evidence: evidence) else {
                                material[frame.name] = .init(status: "registration-unavailable")
                                continue
                            }
                            var route: (MaterialRegistration.Link, MaterialRegistration.Link)?
                            if reference < left, index == right {
                                guard let middle = guides[left], let middleLink,
                                      let second = await materialLink(middle, target, evidence: boundary) else {
                                    material[frame.name] = .init(status: "registration-cycle-unavailable")
                                    continue
                                }
                                route = (middleLink, second)
                            } else if index == left {
                                middleLink = direct
                            }
                            guard let common = corrections[index] else { continue }
                            let via = route
                            let camera = group.commonPrints?[frame.name]?.cameraShift
                            let fitted = await QueuedWork.runStoppable(on: renderQueue, priority: .high) { stopped in
                                MaterialResidual.fit(anchor.view, target.view, printA: anchor.print, printB: target.print,
                                                     direct: direct, via: via, expected: -common.inputStops, camera: camera,
                                                     lensDigest: target.lensDigest, stopped: stopped)
                            }
                            if let (field, audit) = fitted {
                                material[frame.name] = audit
                                corrections[index]?.material = field
                            }
                        }
                        group.materialPrints = material
                    }
                }
                if !corrections.isEmpty { used.formUnion(members) }
                for (index, common) in corrections { result[frames[index].url]?.commonPrint = common }
                if materialMode {
                    for (index, _) in pairs {
                        repeatMembers.formUnion([reference, index])
                        let common = corrections[index]
                        let color: SceneRepeatReceipt.Color = common.map { $0.material == nil ? .commonPrint : .materialField }
                            ?? .insufficientPrintEvidence
                        audit.sceneRepeats.append(.init(reference: frames[reference].url.lastPathComponent,
                                                        target: frames[index].url.lastPathComponent,
                                                        match: pairMatches[index] ?? .registeredSurfaces, color: color))
                    }
                }
            } else {
                var edges = [(left, right, boundary)]
                if let contextEdges { edges.append((reference, right, contextEdges.right)) }
                let residuals = await sceneColorPrints(members, edges: edges, input: input, aims: aims,
                                                      stockDigest: stockDigest, sources: sources, generation: generation, audit: &group)
                if let residuals {
                    used.formUnion(members)
                    for (index, residual) in residuals { result[frames[index].url]?.sceneColor = residual }
                }
            }
            audit.printSeconds += Self.elapsed(since: began)
            audit.groups.append(group)
        }
        if materialMode, !Task.isCancelled, isCurrentDecode(generation) {
            let started = ContinuousClock.now
            let shortlist = await QueuedWork.runStoppable(on: renderQueue, priority: .high) { stopped in
                SceneRepeat.proposals(input, aims: aims, stopped: stopped)
            }
            audit.proposalSeconds = Self.elapsed(since: started)
            audit.repeatEligible = shortlist?.eligible ?? 0
            audit.repeatScreened = shortlist?.screened ?? 0
            var legacyPairs: [String: Set<String>] = [:]
            for receipt in audit.sceneRepeats { legacyPairs[receipt.reference, default: []].insert(receipt.target) }
            // Start the new walk at the start of the roll. Keep only its active three-neighbour window.
            attempted = Set(previews.keys)
            for proposal in shortlist?.proposals ?? [] {
                guard !Task.isCancelled, isCurrentDecode(generation) else { break }
                let a = proposal.earlier, b = proposal.later, first = frames[a], second = frames[b]
                let nameA = first.url.lastPathComponent, nameB = second.url.lastPathComponent
                if legacyPairs[nameA]?.contains(nameB) == true {
                    audit.repeatProbes.append(.init(a: first.name, b: second.name, proposal: proposal, check: nil,
                                                    outcome: "resolved-by-legacy-window", fit: nil))
                    continue
                }
                previews = previews.filter { $0.key >= b - SceneColor.neighbours && $0.key <= b }
                attempted = attempted.filter { $0 >= b - SceneColor.neighbours && $0 <= b }
                var check: SceneRepeat.Check?, fit: MaterialResidual.Audit?
                var outcome = "registration-unavailable"
                defer {
                    audit.repeatProbes.append(.init(a: first.name, b: second.name, proposal: proposal, check: check,
                                                    outcome: outcome, fit: fit))
                }
                guard let sa = sources[first.url], let sb = sources[second.url],
                      SourceStamp.of(first.url) == sa, SourceStamp.of(second.url) == sb,
                      let evA = first.info.sceneEV100, let evB = second.info.sceneEV100,
                      let evidence = await link(a, b) else { continue }
                let camera = Float(evA - evB)
                check = await repeatCheck(a, b, evidence: evidence)
                guard let check else { continue }
                outcome = check.reason
                guard let match = check.match else { continue }
                let beginPrint = ContinuousClock.now
                let color: SceneRepeatReceipt.Color
                if SceneRepeat.hasCaptureIntent(first, second, boundary: proposal.captureIntent) {
                    color = .captureIntent
                } else if let veto = check.colorVeto {
                    color = veto
                } else if !canSharePrint(evidence) {
                    color = .insufficientSetting
                } else if used.contains(a) || used.contains(b) {
                    color = .previouslyResolved
                } else if !check.reframed {
                    color = .insufficientPrintEvidence
                } else {
                    let calibration = CommonRecipeEvidence.calibrate(cameraShift: camera, evidence: evidence)
                    if let inputStops = calibration.appliedInputStops,
                       let one = await load(a, source: sa), let two = await load(b, source: sb),
                       let aimA = aims[first.url], let aimB = aims[second.url] {
                        let plateA = input.controls.settings(for: input.stock, digest: stockDigest, aim: aimA)
                        let plateB = input.controls.settings(for: input.stock, digest: stockDigest, aim: aimB)
                        let fitted = await repeatField(first, sourceA: sa, registrationA: one, settingsA: plateA,
                                                       second, sourceB: sb, registrationB: two, settingsB: plateB,
                                                       evidence: evidence, stock: input.stock, expected: -inputStops,
                                                       camera: camera, generation: generation)
                        fit = fitted?.1
                        if let field = fitted?.0 {
                            result[second.url]?.commonPrint = CommonPrint(anchor: nameA, stockDigest: stockDigest,
                                rating: input.controls.ratedAt, labBalance: plateB.labBalance, tone: plateB.tone,
                                inputStops: 0, material: field)
                            used.formUnion([a, b])
                            color = .materialField
                        } else {
                            color = fit?.status == "illumination-conflict" ? .changedLocalLight : .insufficientPrintEvidence
                        }
                    } else {
                        color = calibration.appliedInputStops == nil ? .changedLocalLight : .insufficientPrintEvidence
                    }
                }
                audit.printSeconds += Self.elapsed(since: beginPrint)
                repeatMembers.formUnion([a, b])
                let background: SceneRepeatReceipt.Background? = evidence.setting?.overlap?.isVerified == true
                    ? .reframedOverlap : nil
                audit.sceneRepeats.append(.init(reference: nameA, target: nameB, match: match, color: color,
                                                background: background))
                outcome = color.rawValue
            }
        }
        let current = !Task.isCancelled && isCurrentDecode(generation)
            && used.union(repeatMembers).allSatisfy { sources[frames[$0].url] == SourceStamp.of(frames[$0].url) }
        if !current { audit.sceneRepeats.removeAll() }
        return (current ? result : aims, audit)
    }

    private func commonPrints(reference: Int, pairs: [(Int, SceneColorRegistration.Evidence)],
                              input: SequenceAims.Input, aims: [URL: PrintAim], stockDigest: String,
                              audit: inout SceneColorAudit.Group) -> [Int: CommonPrint] {
        let anchor = input.frames[reference]
        guard let aim = aims[anchor.url], let anchorEV = anchor.info.sceneEV100 else { return [:] }
        let controls = input.controls.base
        let plate = controls.settings(for: input.stock, digest: stockDigest, aim: aim)
        var matches: [Int: CommonPrint] = [:]
        var calibrations: [String: CommonRecipeEvidence] = [:]
        for (index, evidence) in pairs {
            let target = input.frames[index]
            guard let targetEV = target.info.sceneEV100, let own = aims[target.url],
                  SceneColorSelection.canMatch([anchor.url, target.url], in: input.frames, analyses: input.analyses,
                                               excluding: input.sceneColorLocks) else { continue }
            let calibration = CommonRecipeEvidence.calibrate(cameraShift: Float(anchorEV - targetEV), evidence: evidence)
            calibrations[target.name] = calibration
            guard let stops = calibration.appliedInputStops,
                  stops != 0 || plate != controls.settings(for: input.stock, digest: stockDigest, aim: own) else { continue }
            matches[index] = CommonPrint(anchor: anchor.url.lastPathComponent, stockDigest: stockDigest,
                                         rating: controls.ratedAt, labBalance: plate.labBalance, tone: plate.tone,
                                         inputStops: stops)
        }
        audit.commonPrints = calibrations
        audit.status = matches.isEmpty ? "common-print-unchanged" : "accepted-common-print"
        return matches
    }

    private static func elapsed(since start: ContinuousClock.Instant) -> Double {
        let parts = start.duration(to: .now).components
        return Double(parts.seconds) + Double(parts.attoseconds) / 1e18
    }

    private func registrationFrame(_ frame: Frame, source: SourceStamp, generation: UInt64,
                                   detectHeads: Bool) async -> RegistrationFrame? {
        let result = await QueuedWork.runStoppable(on: decodeQueue, priority: .high) { [self] stopped
            -> (SceneColorRaster, [SceneRepeat.Head]?)? in
            guard !stopped(), isCurrentDecode(generation), SourceStamp.of(frame.url) == source,
                  decodeTurns.beginPreview(stopped: { stopped() || !self.isCurrentDecode(generation) }) else { return nil }
            var options = DecodeOptions()
            options.maxLongSide = 1440
            options.lensCorrection = false
            let decoded = try? frames.decode(frame, with: decoder, options: options,
                                             stopped: { stopped() || !self.isCurrentDecode(generation) })
            decodeTurns.endPreview()
            trimWhenIdle()
            guard !stopped(), isCurrentDecode(generation), SourceStamp.of(frame.url) == source, let decoded,
                  decoded.pins?.neutralChromaticity == AppleRawDecoder.daylightNeutral else { return nil }
            let pixels = ExposureAnalyzer.pixels(of: decoded.texture)
            let raster = SceneColorRaster(width: decoded.width, height: decoded.height, pixels: pixels, detectPerson: true)
            let heads = detectHeads ? SceneRepeat.Head.detect(decoded, space: gpu.workingColorSpace) : nil
            return (raster, heads)
        }
        guard let result else { return nil }
        return await QueuedWork.runStoppable(on: renderQueue, priority: .high) { stopped in
            let features = SceneColorFeatures(result.0, stopped: stopped)
            return stopped() ? nil : RegistrationFrame(raster: result.0, features: features, heads: result.1)
        }
    }

    private func repeatField(_ a: Frame, sourceA: SourceStamp, registrationA: RegistrationFrame, settingsA: DevelopSettings,
                             _ b: Frame, sourceB: SourceStamp, registrationB: RegistrationFrame, settingsB: DevelopSettings,
                             evidence: SceneColorRegistration.Evidence, stock: Stock, expected: Float, camera: Float,
                             generation: UInt64) async -> (MaterialPrint?, MaterialResidual.Audit)? {
        guard let anchor = await materialGuide(a, source: sourceA, registration: registrationA,
                                               stock: stock, settings: settingsA, generation: generation),
              let target = await materialGuide(b, source: sourceB, registration: registrationB,
                                               stock: stock, settings: settingsB, generation: generation),
              let direct = await materialLink(anchor, target, evidence: evidence) else { return nil }
        return await QueuedWork.runStoppable(on: renderQueue, priority: .high) { stopped in
            MaterialResidual.fit(anchor.view, target.view, printA: anchor.print, printB: target.print, direct: direct,
                                 via: nil, expected: expected, camera: camera, lensDigest: target.lensDigest, stopped: stopped)
        }
    }

    private struct MaterialGuide: Sendable {
        let view: MaterialView
        let print: [SIMD3<Float>]
        let features: SceneColorFeatures
        let lensDigest: String
    }

    private func materialGuide(_ frame: Frame, source: SourceStamp, registration: RegistrationFrame,
                               stock: Stock, settings: DevelopSettings, generation: UInt64) async -> MaterialGuide? {
        guard case .decoded(let entry) = await sheetDecode(frame, lens: .default, priority: .high,
                                                            generation: generation, measuring: true),
              entry.source == source else { return nil }
        return await QueuedWork.runStoppable(on: renderQueue, priority: .high) { [self] stopped in
            guard !stopped(), isCurrentDecode(generation), SourceStamp.of(frame.url) == source,
                  let lens = entry.frame.lens?.geometry else { return nil }
            decodeTurns.beginRender()
            defer { decodeTurns.endRender() }
            var settings = settings
            settings.grain = stock.grain == nil ? 0 : OutputSettings.Grain.natural.amount
            settings.grainSeed = frame.grainSeed
            settings.halation = stock.halation != nil
            settings.sharpen = true
            guard let renderer = try? renderer(for: (stock, stock.digest), settings: settings),
                  let rendered = try? renderer.render(entry.frame, settings: settings, reuseToneBase: true),
                  let resized = try? resize.resized(rendered.image.texture,
                      scale: min(1, 720.0 / Double(max(entry.frame.width, entry.frame.height)))) else { return nil }
            let grid = MaterialGrid(width: resized.width, height: resized.height)
            let pixels = ExposureAnalyzer.pixels(of: resized.texture)
            let linear = stride(from: 0, to: pixels.count, by: 4).map {
                SIMD3(Float(pixels[$0]), Float(pixels[$0 + 1]), Float(pixels[$0 + 2]))
            }
            guard !stopped(),
                  let view = MaterialView(sensor: registration.raster, lens: lens, grid: grid) else { return nil }
            return MaterialGuide(view: view, print: grid.blur(linear, radius: 1).map(MaterialResidual.lab),
                                 features: registration.features, lensDigest: lens.digest)
        }
    }

    private func materialLink(_ anchor: MaterialGuide, _ target: MaterialGuide,
                              evidence: SceneColorRegistration.Evidence) async -> MaterialRegistration.Link? {
        await QueuedWork.runStoppable(on: renderQueue, priority: .high) { stopped in
            MaterialRegistration.match(anchor.view, target.view, features: anchor.features.matches(target.features),
                                       surfaces: evidence.surfaces, stopped: stopped)
        }
    }

    private func sceneColorPrints(_ members: [Int], edges: [(Int, Int, SceneColorRegistration.Evidence)],
                                  input: SequenceAims.Input, aims: [URL: PrintAim], stockDigest: String,
                                  sources: [URL: SourceStamp], generation: UInt64,
                                  audit: inout SceneColorAudit.Group) async -> [Int: SceneColorFiltration]? {
        let frames = input.frames, stock = input.stock, controls = input.controls
        guard let reference = members.first, let last = members.last,
              let a = aims[frames[reference].url], let b = aims[frames[last].url] else { return nil }
        let target = (a.cast + b.cast) * 0.5
        let confidence = edges.map { $0.2.confidence }.min() ?? 0
        var inputs: [Int: (aim: PrintAim, settings: DevelopSettings, pixels: SceneColorPrint.Pixels, entry: LinearEntry)] = [:]
        for index in members {
            let frame = frames[index]
            guard let aim = aims[frame.url], let source = sources[frame.url],
                  case .decoded(let entry) = await sheetDecode(frame, lens: .default, priority: .high,
                                                               generation: generation, measuring: true),
                  entry.source == source else { return nil }
            let settings = controls.settings(for: stock, aim: aim)
            guard let pixels = await sceneColorPixels(entry, stock: stock, settings: settings,
                                                      frame: frame, generation: generation) else { return nil }
            inputs[index] = (aim, settings, pixels, entry)
        }

        let casts = members.compactMap { inputs[$0]?.aim.cast }
        if let common = SceneColor.commonCast(casts) {
            audit.commonCast = common
            var trial = SceneColorAudit.Trial(strength: 1, method: "local-common-cast", status: "preserved")
            var corrections: [Int: SceneColorFiltration] = [:]
            for index in members {
                guard !Task.isCancelled, let original = inputs[index] else { return nil }
                var sharedAim = original.aim
                sharedAim.cast = common
                let stops = controls.settings(for: stock, aim: sharedAim).labBalance - original.settings.labBalance
                guard abs(stops).max() >= 0.005 else { continue }
                audit.localPaperStops[frames[index].name] = stops
                let cast = LocalPrintCast(paperStops: stops)
                var settings = original.settings
                settings.localPrintCast = cast
                guard cast.isValid,
                      let pixels = await sceneColorPixels(original.entry, stock: stock, settings: settings,
                                                         frame: frames[index], generation: generation),
                      let probe = original.pixels.compare(to: pixels) else {
                    trial.status = "unavailable-print-probe"
                    break
                }
                trial.frameProbes[frames[index].name] = probe
                guard probe.status == "preserved" else {
                    trial.status = probe.status
                    break
                }
                corrections[index] = SceneColorFiltration(paperStops: .zero, stockDigest: stockDigest,
                                                          ratedAt: controls.ratedAt, localPrintCast: cast)
            }
            if trial.status == "preserved", corrections.isEmpty { trial.status = "already-close" }
            audit.trials.append(trial)
            if trial.status == "preserved" {
                audit.status = "accepted-local-common-cast"
                return corrections
            }
        }

        for strength in [0.75, 0.375, 0.1875].map({ $0 * confidence }) {
            if Task.isCancelled { return nil }
            var trial = SceneColorAudit.Trial(strength: strength, status: "preserved")
            var proposals: [Int: SceneColorPrint.Proposal] = [:]
            for index in members {
                guard let original = inputs[index] else { return nil }
                let frame = frames[index]
                let candidate = SceneColorPrint.proposal(original.aim, target: target, stock: stock,
                                                         controls: input.controls, strength: strength)
                proposals[index] = candidate
                guard let anchors = SceneColorPrint.anchors(stock: stock, original: original.settings, candidate: candidate.settings),
                      let pixels = await sceneColorPixels(original.entry, stock: stock, settings: candidate.settings,
                                                         frame: frame, generation: generation),
                      let probe = original.pixels.compare(to: pixels, anchors: anchors) else {
                    trial.status = "unavailable-print-probe"
                    break
                }
                trial.frameProbes[frame.name] = probe
                if probe.status != "preserved" {
                    trial.status = probe.status
                    break
                }
            }
            if trial.status == "preserved" {
                for (left, right, evidence) in edges {
                    guard let a = inputs[left], let b = inputs[right], let p = proposals[left], let q = proposals[right],
                          let comparison = SceneColorPrint.pair(evidence.surfaces, stock: stock, originalA: a.settings,
                                originalB: b.settings, candidateA: p.settings, candidateB: q.settings) else {
                        trial.status = "unavailable-local-print-probe"
                        break
                    }
                    trial.pairProbes["\(frames[left].name):\(frames[right].name)"] = comparison
                    if !comparison.improves {
                        trial.status = "local-print-agreement"
                        break
                    }
                }
            }
            let largest = proposals.values.map { abs($0.stops).max() }.max() ?? 0
            if trial.status == "preserved", largest < 0.005 { trial.status = "already-close" }
            audit.trials.append(trial)
            if trial.status == "preserved" {
                audit.status = "accepted"
                return proposals.compactMapValues { proposal in
                    guard proposal.stops != .zero else { return nil }
                    return SceneColorFiltration(paperStops: proposal.stops, stockDigest: stockDigest, ratedAt: controls.ratedAt)
                }
            }
        }
        return nil
    }

    private func sceneColorPixels(_ entry: LinearEntry, stock: Stock, settings: DevelopSettings,
                                  frame: Frame, generation: UInt64) async -> SceneColorPrint.Pixels? {
        await QueuedWork.runStoppable(on: renderQueue, priority: .high) { [self] stopped in
            guard !stopped(), isCurrentDecode(generation), SourceStamp.of(frame.url) == entry.source else { return nil }
            decodeTurns.beginRender()
            defer { decodeTurns.endRender() }
            var settings = settings
            settings.grain = stock.grain == nil ? 0 : OutputSettings.Grain.natural.amount
            settings.grainSeed = frame.grainSeed
            settings.halation = stock.halation != nil
            settings.sharpen = true
            guard let renderer = try? renderer(for: (stock, stock.digest), settings: settings),
                  let rendered = try? renderer.render(entry.frame, settings: settings, reuseToneBase: true),
                  let encoder = try? ImageEncoder(gpu: gpu),
                  let picture = try? encoder.picture(rendered.image.texture, colorSpace: gpu.workingColorSpace, format: .tiff16),
                  picture.bitsPerComponent == 16, picture.bitsPerPixel == 64, picture.alphaInfo == .premultipliedLast,
                  let data = picture.dataProvider?.data, let bytes = CFDataGetBytePtr(data),
                  CFDataGetLength(data) >= picture.height * picture.bytesPerRow, !stopped() else { return nil }
            let bigEndian = picture.bitmapInfo.intersection(.byteOrderMask) == .byteOrder16Big
            var rgb: [SIMD3<Float>] = []
            rgb.reserveCapacity(picture.width * picture.height / 4)
            for y in stride(from: 0, to: picture.height, by: 2) {
                if stopped() { return nil }
                let row = bytes + y * picture.bytesPerRow
                for x in stride(from: 0, to: picture.width, by: 2) {
                    let p = row + x * 8
                    func channel(_ c: Int) -> Float {
                        let sample = bigEndian ? UInt16(p[c]) << 8 | UInt16(p[c + 1]) : UInt16(p[c + 1]) << 8 | UInt16(p[c])
                        return Float(sample) / 65535
                    }
                    rgb.append(SIMD3(channel(0), channel(2), channel(4)))
                }
            }
            return SceneColorPrint.Pixels(rgb: rgb, width: (picture.width + 1) / 2)
        }
    }
}

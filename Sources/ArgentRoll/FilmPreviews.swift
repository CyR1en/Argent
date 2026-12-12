import ArgentCore
import CoreGraphics
import CoreImage
import CryptoKit
import Foundation
import Metal
import os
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
    private static let log = Logger(subsystem: "camera.argent.Argent", category: "previews")
    /// Long side of the decoded linear preview: the largest contact-sheet cell is 336 points,
    /// 672 pixels on a Retina display, with room for the frame view's first paint.
    public static let previewLongSide = 960
    public static let maximumInteractiveCropDecodeSide = 4912
    /// Apple's decoder gains nothing from a third concurrent decode (measured).
    public static let concurrentDecodes = 2
    /// What the previews' GPU keeps idle for reuse (`GPU.maxIdlePoolBytes`): a sixty-fourth of the Mac's memory, no less than
    /// the 64 MiB it always kept and no more than 384 MiB (128 MiB at 8 GB, 256 at 16, 384 from 24). A frame view's render
    /// textures and the grain strips it may hold (`FilmRenderer.render`'s `mayHoldGrainStrips`, 47 MB over a 33 MP frame) then
    /// come back out of the pool instead of being made again for each render: of a 33 MP frame on an M5 Pro, a 3500 px
    /// render took 33.2 ms and a 5000 px one 50.2 at 64 MiB, 29.3 and 46.4 at 256, 29.4 and 42.8 at 384, and no less at 800.
    /// The pool keeps nothing while a develop runs (`isDevelopRunning`), whatever this is.
    public static func idlePoolBytes(physicalMemory: UInt64 = ProcessInfo.processInfo.physicalMemory) -> Int {
        min(384 << 20, max(64 << 20, Int(min(UInt64(Int.max), physicalMemory / 64))))
    }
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

    /// Each stock's digest, its revision digest and the key they make, in library order: the stocks hashed at once, on this
    /// thread and others.
    private static func computeStockMetadata(_ stocks: [Stock]) -> (digests: [String], revisions: [String], keys: [StockRenderKey]) {
        let made = Slots<StockRenderKey?>(Array(repeating: nil, count: stocks.count))
        DispatchQueue.concurrentPerform(iterations: stocks.count) { index in
            let stock = stocks[index], digest = stock.digest
            made.set(index, StockRenderKey(id: stock.id, digest: digest, revision: stockRevisionDigest(stock, baseDigest: digest)))
        }
        let keys = made.all.map { $0! }
        return (keys.map(\.digest), keys.map(\.revision), keys)
    }

    private static func stockRevisionDigest(_ stock: Stock, baseDigest: String) -> String {
        var hasher = SHA256()
        func feedRaw(_ text: String) {
            let done = text.utf8.withContiguousStorageIfAvailable { bytes -> Bool in
                hasher.update(bufferPointer: UnsafeRawBufferPointer(bytes))
                return true
            } ?? false
            if !done { hasher.update(data: Data(text.utf8)) }
        }
        feedRaw(baseDigest)
        func feed(_ text: String) {
            var count = UInt32(text.utf8.count).littleEndian
            withUnsafeBytes(of: &count) { hasher.update(bufferPointer: $0) }
            feedRaw(text)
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
        return hasher.finalize().hexString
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
    private var _stockKeys: [StockRenderKey]
    private var _installedKeySet: Set<StockRenderKey>
    /// The stocks currently loaded in this preview session. Updated dynamically via `reloadStocks(_:)`.
    public var stocks: [Stock] { renderersLock.withLock { _stocks } }
    /// The precomputed digests of `stocks`, in library order, avoiding redundant LUT hashing by callers.
    public var stockDigests: [String] { renderersLock.withLock { _stockDigests } }

    final class LinearEntry: @unchecked Sendable {
        let id = UUID()
        let sampling: OffWindowPreviews.Sampling
        let downscaledTo: Int?
        let frame: LinearFrame
        let input: LinearFrame?
        /// The long side the decode was asked for. The result can be a few pixels short of it,
        /// from rounding and from a raw mode's trim, so requests compare against this.
        let requested: Int
        /// The verified header and member versions for these pixels. Unstable decodes have no snapshot and are never cached.
        let snapshot: FrameHeaders.Snapshot?
        var source: SourceStamp? { snapshot?.source }
        var info: ARWFrameInfo? { snapshot?.frame.info }
        /// The develop's own decode area-resized, which replaced a scaled decode (`refineFrame`).
        let refined: Bool
        /// A frame view's decode scaled to the sheet's size: a picture, never measured.
        let scaled: Bool
        init(_ frame: LinearFrame, requested: Int, snapshot: FrameHeaders.Snapshot?, refined: Bool = false,
             scaled: Bool = false, input: LinearFrame? = nil, sampling: OffWindowPreviews.Sampling? = nil) {
            assert(frame.lens != nil)
            self.frame = frame
            self.input = input
            self.sampling = sampling ?? .scaled(side: requested, fillsSide: input != nil)
            self.downscaledTo = scaled ? requested : nil
            self.requested = requested
            self.snapshot = snapshot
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
    /// Under `renderersLock`: how many times `trimForDevelop` has let the renderers go. A `prepareStocks` begun before one keeps
    /// none of what it makes, so film passes a develop's trim freed are not made again for the develop by a preparation that ran
    /// on past it.
    private var renderersTrims: UInt64 = 0
    /// Called by `prepareStocks` before it keeps the renderers it made, for tests.
    var preparedStocksMade: (@Sendable () -> Void)?
    /// The latest stocks' and settings' `printLimits`, under `renderersLock`; a few dozen at most.
    private var printLimitsMade: [PrintLimitsKey: PrintLimits] = [:]
    private let resize: AreaResize
    private let lensStage: LensStage
    private let geometryStage: GeometryStage
    private struct LensRecord {
        var snapshot: FrameHeaders.Snapshot
        let file: LensFile
        var decoder: DecoderChoice?
        var applied: [(settings: LensSettings, lens: ResolvedLensCorrection)]

        mutating func correction(for settings: LensSettings) -> ResolvedLensCorrection {
            if let index = applied.firstIndex(where: { $0.settings == settings }) {
                let found = applied.remove(at: index)
                applied.append(found)
                return found.lens
            }
            let made = LensResolver.resolve(file, settings: settings)
            applied.append((settings, made))
            if applied.count > 4 { applied.removeFirst() }
            return made
        }
    }
    private var lenses: [String: LensRecord] = [:]
    private let lensLock = NSLock()
    let decodeQueue = OperationQueue()
    private let renderQueue = OperationQueue()
    private let linear = NSCache<NSString, LinearEntry>()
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
    /// Only a develop trim can be retried. Work from a closed roll must never start again.
    private var rollGeneration: UInt64 = 0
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
        let meta = Self.computeStockMetadata(stocks)
        self._stocks = stocks
        self._stockDigests = meta.digests
        self._stockRevisions = meta.revisions
        self._stockKeys = meta.keys
        self._installedKeySet = Set(meta.keys)
        self.diskCache = diskCache
        self.digests = digests
        self.patches = patches
        self.decoderChoices = decoderChoices
        self._learnedDecodeTile = learnedDecodeTile
        renderedBytes = RenderedImageCache.budget(filmBytes: filmCacheBytes, frameBytes: frameImageBytes)
        renderedImages = RenderedImageCache(byteLimit: renderedBytes)
        // Its own GPU context, so the sheet's small textures never mix with a develop's
        // full-size ones, and an idle pool of its own size (`idlePoolBytes`), since evicted previews recycle into it.
        let gpu = try GPU(maxIdlePoolBytes: Self.idlePoolBytes())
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
        renderQueue.maxConcurrentOperationCount = min(3, max(2, ProcessInfo.processInfo.activeProcessorCount))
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

    private func resolveLens(_ snapshot: FrameHeaders.Snapshot, _ settings: LensSettings) -> (file: LensFile, correction: ResolvedLensCorrection) {
        let frame = snapshot.frame, path = frame.url.path
        let kept = lensLock.withLock { lenses[path] }
        let file = kept.flatMap { $0.snapshot.hasSameSource(as: snapshot) ? $0.file : nil } ?? LensFile(reading: frame.baseURL)
        return lensLock.withLock {
            if lenses[path]?.snapshot.hasSameSource(as: snapshot) != true {
                lenses[path] = LensRecord(snapshot: snapshot, file: file, decoder: nil, applied: [])
            }
            return (lenses[path]!.file, lenses[path]!.correction(for: settings))
        }
    }

    public func lensCorrection(for frame: Frame, settings: LensSettings) -> ResolvedLensCorrection? {
        guard let snapshot = Self.previewSource(frame) else { return nil }
        return lensCorrection(for: snapshot, settings: settings)
    }

    package func lensCorrection(for snapshot: FrameHeaders.Snapshot, settings: LensSettings) -> ResolvedLensCorrection {
        resolveLens(snapshot, settings).correction
    }

    public func lensFile(for frame: Frame) async -> LensFile? {
        await Task.detached { [self] in
            guard let source = SourceStamp.of(frame.url) else { return nil }
            // An explicit read of an old base must not evict the current preview's decoder and lens.
            guard let snapshot = Self.previewSource(frame, at: source), snapshot.frame.baseURL == frame.baseURL else {
                return LensFile(reading: frame.baseURL)
            }
            return resolveLens(snapshot, .default).file
        }.value
    }

    /// A RAW preview can look up its key with a stat alone. A merge also needs the members and base of that version.
    private static func previewSource(_ frame: Frame, at source: SourceStamp? = nil) -> FrameHeaders.Snapshot? {
        if frame.isMerged { return FrameHeaders.shared.current(frame, matching: source) }
        return (source ?? SourceStamp.of(frame.url)).map { .init(frame: frame, source: $0) }
    }

    /// A merge document can stay in place while one of its RAWs goes away and comes back.
    /// The order of the members belongs to the document, so their stamps identify that decode.
    private static func key(_ snapshot: FrameHeaders.Snapshot, _ decoder: DecoderChoice,
                            _ lens: ResolvedLensCorrection?) -> String {
        let version = snapshot.members.reduce(into: snapshot.source.key) { $0 += "+\($1.source.key)" }
        return "\(snapshot.frame.url.path)|\(version)|\(decoder.rawValue)|\(lens?.digest ?? "no-scene")"
    }

    private static func unresolvedKey(_ frame: Frame, _ source: SourceStamp? = nil) -> String {
        "\(frame.url.path)|\(source?.key ?? "none")|\(DecoderChoice.apple.rawValue)|no-scene"
    }

    /// Resolves the scene identity for background work such as the smart masks' picture.
    func key(_ frame: Frame, lens: LensSettings) -> String {
        guard let snapshot = Self.previewSource(frame) else { return Self.unresolvedKey(frame) }
        return key(snapshot, lens: lens)
    }

    func key(_ snapshot: FrameHeaders.Snapshot, lens: LensSettings) -> String {
        let frame = snapshot.frame
        return Self.key(snapshot, decoderChoices.choice(for: frame), lensCorrection(for: snapshot, settings: lens))
    }

    /// Keep the exact source versions and lens geometry that made the pixels, even after the
    /// header cache evicts the frame. An unstable decode cannot become a displayed picture.
    package struct FilmPicture: Sendable {
        package let image: CGImage
        package let snapshot: FrameHeaders.Snapshot
        package let correction: ResolvedLensCorrection
        package var frame: Frame { snapshot.frame }

        init?(image: CGImage?, snapshot: FrameHeaders.Snapshot?, correction: ResolvedLensCorrection?) {
            guard let image, let snapshot, let correction else { return nil }
            self.image = image
            self.snapshot = snapshot
            self.correction = correction
        }
    }

    private func cachedScene(_ frame: Frame, lens settings: LensSettings, source: SourceStamp? = nil)
        -> (key: String, snapshot: FrameHeaders.Snapshot?, correction: ResolvedLensCorrection?) {
        let source = source ?? SourceStamp.of(frame.url)
        let path = frame.url.path
        let scene = lensLock.withLock { () -> (FrameHeaders.Snapshot, DecoderChoice, ResolvedLensCorrection)? in
            guard let source, let snapshot = lenses[path]?.snapshot, snapshot.source == source,
                  let decoder = lenses[path]?.decoder else { return nil }
            return (snapshot, decoder, lenses[path]!.correction(for: settings))
        }
        // Check the actual members of the decoded version outside the lock, without rereading their headers.
        guard let (snapshot, decoder, correction) = scene, snapshot.membersAreCurrent else {
            return (Self.unresolvedKey(frame, source), nil, nil)
        }
        return (Self.key(snapshot, decoder, correction), snapshot, correction)
    }

    private func cachedKey(_ frame: Frame, lens settings: LensSettings, source: SourceStamp? = nil) -> String {
        cachedScene(frame, lens: settings, source: source).key
    }

    /// Keep the verified snapshot with the decoder that actually made the picture, including a fallback to Apple.
    private func keepKey(_ frame: Frame, madeFrom entry: LinearEntry) -> String {
        guard let snapshot = entry.snapshot else { return Self.unresolvedKey(frame) }
        let decoder = DecoderChoice.of(entry.frame)
        let path = snapshot.frame.url.path
        lensLock.withLock {
            if lenses[path]?.snapshot.hasSameSource(as: snapshot) == true {
                // An ordinary RAW's first lens lookup may have needed only its stamp.
                lenses[path]?.snapshot = snapshot
                lenses[path]?.decoder = decoder
            }
        }
        return Self.key(snapshot, decoder, entry.frame.lens)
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
        let meta = Self.computeStockMetadata(newStocks)
        let newKeys = Set(meta.keys)
        let newIndexByID = Dictionary(uniqueKeysWithValues: newStocks.enumerated().map { ($0.element.id, $0.offset) })
        let invalidatedIDs: Set<String> = renderersLock.withLock {
            var staleIDs: Set<String> = []
            for (oldIndex, oldStock) in _stocks.enumerated() {
                let oldKey = _stockKeys[oldIndex]
                if !newKeys.contains(oldKey) || newIndexByID[oldStock.id] != oldIndex {
                    staleIDs.insert(oldStock.id)
                }
            }
            _stocks = newStocks
            _stockDigests = meta.digests
            _stockRevisions = meta.revisions
            _stockKeys = meta.keys
            _installedKeySet = newKeys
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
                         cropped: Bool = true, decodeSide: Int? = nil) -> RenderedImageKey {
        .film(decode, stock: stock, stockID: entry.stock.id, stockDigest: entry.digest, settings: settings, space: space,
              pixels: maxPixelSize, frameSized: frameSized, refined: refined, cropped: cropped, decodeSide: decodeSide,
              familyDecode: decode.lastIndex(of: "|").map { String(decode[..<$0]) })
    }

    private func neutralKey(_ decode: String, space: OutputSpace, pixels: Int, refined: Bool = false,
                            geometry: GeometrySettings = .identity, cropped: Bool = true,
                            decodeSide: Int? = nil) -> RenderedImageKey {
        .neutral(decode, space: space, pixels: pixels, refined: refined, geometry: geometry, cropped: cropped,
                 decodeSide: decodeSide, familyDecode: decode.lastIndex(of: "|").map { String(decode[..<$0]) })
    }

    /// The render if it is already made.
    public func cachedFilm(_ frame: Frame, stock: Int, stockOverride: (stock: Stock, digest: String)? = nil,
                           settings: DevelopSettings, space: OutputSpace,
                           maxPixelSize: Int) -> CGImage? {
        cachedSheetPicture(frame, stock: stock, stockOverride: stockOverride, settings: settings, space: space,
                           maxPixelSize: maxPixelSize)?.image
    }

    package func cachedSheetPicture(_ frame: Frame, stock: Int, stockOverride: (stock: Stock, digest: String)? = nil,
                                    settings: DevelopSettings, space: OutputSpace, maxPixelSize: Int) -> FilmPicture? {
        guard let stockInfo = stockOverride ?? stockEntry(stock) else { return nil }
        let scene = cachedScene(frame, lens: settings.lens)
        let image = renderedImages.image(for: filmKey(scene.key, stock, stockInfo, settings, space, maxPixelSize))
        return FilmPicture(image: image, snapshot: scene.snapshot, correction: scene.correction)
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
        await sheetPicture(frame, stock: stock, stockOverride: stockOverride, settings: settings, space: space,
                           maxPixelSize: maxPixelSize, priority: priority, frameViewSide: frameViewSide)?.image
    }

    package func sheetPicture(_ frame: Frame, stock: Int, stockOverride: (stock: Stock, digest: String)? = nil,
                              settings: DevelopSettings, space: OutputSpace, maxPixelSize: Int,
                              priority: Operation.QueuePriority = .normal, frameViewSide: Int? = nil) async -> FilmPicture? {
        guard !Task.isCancelled, let stockInfo = stockOverride ?? stockEntry(stock) else { return nil }
        let generation = lock.withLock { decodeGeneration }
        let scene = cachedScene(frame, lens: settings.lens)
        let requestedKey = filmKey(scene.key, stock, stockInfo, settings, space, maxPixelSize)
        let ticket = renderedImages.beginRequest(for: requestedKey)
        if let cached = renderedImages.image(for: requestedKey, ticket: ticket) {
            guard isCurrentDecode(generation) else { return nil }
            return FilmPicture(image: cached, snapshot: scene.snapshot, correction: scene.correction)
        }
        guard let preview = await linearPreview(frame, lens: settings.lens, priority: priority, frameViewSide: frameViewSide, generation: generation),
              let snapshot = preview.snapshot, !Task.isCancelled, isCurrentDecode(generation),
              renderedImages.isCurrent(ticket) else { return nil }
        // Kept under the decoder that made it.
        let key = filmKey(keepKey(frame, madeFrom: preview), stock, stockInfo, settings, space, maxPixelSize)
        let rendered: CGImage? = await QueuedWork.runStoppable(on: renderQueue, priority: priority, prepare: { operation in
            self.renderedImages.attach(operation, to: ticket)
        }) { [self] stopped in
            guard !stopped(), isCurrentDecode(generation), renderedImages.isCurrent(ticket) else { return nil }
            if let cached = renderedImages.image(for: key, ticket: ticket) { return snapshot.isCurrent ? cached : nil }
            note("sheet-render \(frame.name) \(maxPixelSize) +")
            decodeTurns.beginRender()
            defer {
                decodeTurns.endRender()
                note("sheet-render \(frame.name) \(maxPixelSize) -")
            }
            let image: CGImage
            do {
                let renderer = try renderer(for: stockInfo, settings: settings)
                image = try render(preview.frame, with: renderer, settings: settings, space: space, maxPixelSize: maxPixelSize)
            } catch {
                if !stopped() { Self.log.error("sheet render failed for \(frame.name, privacy: .public) at \(maxPixelSize)px: \(error, privacy: .public)") }
                return nil
            }
            guard !stopped(), isCurrentDecode(generation), renderedImages.isCurrent(ticket) else { return nil }
            note("sheet-verify \(frame.name) +")
            let current = snapshot.isCurrent
            note("sheet-verify \(frame.name) -")
            guard current else { return nil }
            let scene = settings.manual.adjustments.masks.isEmpty ? nil : OffWindowPreviews.Scene(preview)
            // Checking the files can take long enough for a trim to finish. Publish under
            // the lock that advances the generation, with no file access inside it.
            return lock.withLock {
                guard decodeGeneration == generation, !stopped(), renderedImages.isCurrent(ticket) else { return nil }
                renderedImages.store(image, for: key, ticket: ticket, scene: scene)
                return image
            }
        }
        guard !Task.isCancelled, isCurrentDecode(generation) else { return nil }
        return FilmPicture(image: rendered, snapshot: snapshot, correction: preview.frame.lens)
    }

    /// Renders an uninstalled LUT import for its sheet's preview (`uninstalledStockPreview`), with the frame's output gamut
    /// mapping (`gamut`), as its other pictures have.
    public func importPreview(_ frame: Frame, stock: Stock, space: OutputSpace, gamut: OutputGamut, pixels: Int) async throws -> CGImage? {
        let labBalance = RollControls(labBalance: .neutral).settings(for: stock).labBalance
        var settings = DevelopSettings(labBalance: labBalance, grain: stock.grain == nil ? 0 : 1,
                                       halation: stock.halation != nil, sharpen: true)
        settings.outputGamut = gamut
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
                                pixels: Int, cropped: Bool = true, maximumDecodeSide: Int? = nil) -> CGImage? {
        cachedFramePicture(frame, stock: stock, stockOverride: stockOverride, settings: settings, space: space,
                           pixels: pixels, cropped: cropped, maximumDecodeSide: maximumDecodeSide)?.image
    }

    package func cachedFramePicture(_ frame: Frame, stock: Int, stockOverride: (stock: Stock, digest: String)? = nil,
                                    settings: DevelopSettings, space: OutputSpace, pixels: Int, cropped: Bool = true,
                                    maximumDecodeSide: Int? = nil) -> FilmPicture? {
        guard let stockInfo = stockOverride ?? stockEntry(stock) else { return nil }
        let scene = cachedScene(frame, lens: settings.lens)
        guard let snapshot = scene.snapshot else { return nil }
        let decodeSide = Self.frameDecodeSide(forPixels: pixels, frame: snapshot.frame, geometry: settings.geometry, cropped: cropped,
                                              maximumSide: maximumDecodeSide ?? Self.maximumInteractiveCropDecodeSide)
        let image = renderedImages.image(for: filmKey(scene.key, stock, stockInfo, settings, space, pixels,
                                                       frameSized: true, refined: true, cropped: cropped, decodeSide: decodeSide))
            ?? renderedImages.image(for: filmKey(scene.key, stock, stockInfo, settings, space, pixels,
                                                 frameSized: true, cropped: cropped, decodeSide: decodeSide))
        return FilmPicture(image: image, snapshot: snapshot, correction: scene.correction)
    }

    /// The frame view's neutral raw, if it is already made at this size, the refined one first.
    public func cachedFrameNeutral(_ frame: Frame, lens: LensSettings, space: OutputSpace, pixels: Int,
                                   geometry: GeometrySettings = .identity, cropped: Bool = true,
                                   maximumDecodeSide: Int? = nil) -> CGImage? {
        let decodeSide = Self.frameDecodeSide(forPixels: pixels, frame: frame, geometry: geometry, cropped: cropped,
                                              maximumSide: maximumDecodeSide ?? Self.maximumInteractiveCropDecodeSide)
        let decode = cachedKey(frame, lens: lens)
        return renderedImages.image(for: neutralKey(decode, space: space, pixels: pixels, refined: true,
                                                    geometry: geometry, cropped: cropped, decodeSide: decodeSide))
            ?? renderedImages.image(for: neutralKey(decode, space: space, pixels: pixels,
                                                    geometry: geometry, cropped: cropped, decodeSide: decodeSide))
    }

    /// Whether `image` is the frame view's film of `frame` rendered from a refined decode, for the
    /// drive hook's measurements.
    public func isRefinedFrameFilm(_ image: CGImage, frame: Frame, stock: Int, stockOverride: (stock: Stock, digest: String)? = nil,
                                   settings: DevelopSettings, space: OutputSpace,
                                   pixels: Int, cropped: Bool = true, maximumDecodeSide: Int? = nil) -> Bool {
        guard let stockInfo = stockOverride ?? stockEntry(stock) else { return false }
        let decodeSide = Self.frameDecodeSide(forPixels: pixels, frame: frame, geometry: settings.geometry, cropped: cropped,
                                              maximumSide: maximumDecodeSide ?? Self.maximumInteractiveCropDecodeSide)
        let decode = cachedKey(frame, lens: settings.lens)
        return renderedImages.image(for: filmKey(decode, stock, stockInfo, settings, space, pixels,
                                                  frameSized: true, refined: true, cropped: cropped, decodeSide: decodeSide)) === image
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
        await framePicture(frame, stock: stock, stockOverride: stockOverride, settings: settings, space: space, pixels: pixels,
                           priority: priority, cropped: cropped, maximumDecodeSide: maximumDecodeSide)?.image
    }

    package func framePicture(_ frame: Frame, stock: Int, stockOverride: (stock: Stock, digest: String)? = nil,
                              settings: DevelopSettings, space: OutputSpace, pixels: Int,
                              priority: Operation.QueuePriority = .veryHigh, cropped: Bool = true,
                              maximumDecodeSide: Int? = nil) async -> FilmPicture? {
        guard !Task.isCancelled, let stockInfo = stockOverride ?? stockEntry(stock) else { return nil }
        let interactive = priority.rawValue >= Operation.QueuePriority.high.rawValue
        if interactive { offWindowLane.beginWindowWork() }
        defer { if interactive { offWindowLane.endWindowWork() } }
        let (generation, tileGeneration) = lock.withLock { (decodeGeneration, learnedTileGeneration) }
        let scene = cachedScene(frame, lens: settings.lens)
        guard let snapshot = scene.snapshot ?? FrameHeaders.shared.current(frame) else { return nil }
        let frame = snapshot.frame
        let decodeSide = Self.frameDecodeSide(forPixels: pixels, frame: frame, geometry: settings.geometry, cropped: cropped,
                                              maximumSide: maximumDecodeSide ?? Self.maximumInteractiveCropDecodeSide)
        let decode = scene.key
        let refined = peekFrameEntry(decode).map { $0.refined && $0.fits(decodeSide) } ?? false
        // A refined render outlives its decode; looked for before the request, which would let it go.
        if !refined, let kept = renderedImages.image(for: filmKey(decode, stock, stockInfo, settings, space, pixels,
                                                                 frameSized: true, refined: true, cropped: cropped, decodeSide: decodeSide)) {
            return lock.withLock {
                decodeGeneration == generation && !(Self.isRaw9DecodeKey(decode) && learnedTileGeneration != tileGeneration)
            } ? FilmPicture(image: kept, snapshot: scene.snapshot, correction: scene.correction) : nil
        }
        let requestedKey = filmKey(decode, stock, stockInfo, settings, space, pixels, frameSized: true, refined: refined,
                                   cropped: cropped, decodeSide: decodeSide)
        let ticket = renderedImages.beginRequest(for: requestedKey)
        if let cached = renderedImages.image(for: requestedKey, ticket: ticket) {
            return lock.withLock {
                decodeGeneration == generation && !(refined && Self.isRaw9DecodeKey(decode) && learnedTileGeneration != tileGeneration)
            } ? FilmPicture(image: cached, snapshot: scene.snapshot, correction: scene.correction) : nil
        }
        guard let entry = await frameDecode(frame, lens: settings.lens, longSide: decodeSide, priority: priority,
                                           generation: generation, verified: snapshot),
              !Task.isCancelled, isCurrentDecode(generation), renderedImages.isCurrent(ticket),
              let decoded = entry.snapshot, decoded.hasSameSource(as: snapshot) else { return nil }
        let isRaw9Refined = entry.refined && DecoderChoice.of(entry.frame) == .raw9
        let key = filmKey(keepKey(frame, madeFrom: entry), stock, stockInfo, settings, space, pixels,
                          frameSized: true, refined: entry.refined, cropped: cropped, decodeSide: decodeSide)
        let rendered: CGImage? = await QueuedWork.runStoppable(on: renderQueue, priority: priority, prepare: { operation in
            self.renderedImages.attach(operation, to: ticket)
        }) { [self] stopped in
            guard !stopped(), isCurrentDecode(generation), renderedImages.isCurrent(ticket) else { return nil }
            if isRaw9Refined, lock.withLock({ learnedTileGeneration != tileGeneration }) { return nil }
            if let cached = renderedImages.image(for: key, ticket: ticket) { return snapshot.isCurrent ? cached : nil }
            note("frame-render \(frame.name) \(pixels) +")
            decodeTurns.beginRender()
            defer {
                decodeTurns.endRender()
                note("frame-render \(frame.name) \(pixels) -")
            }
            let image: CGImage
            do {
                let renderer = try renderer(for: stockInfo, settings: settings)
                image = try renderFrame(entry, stockInfo: stockInfo, with: renderer, settings: settings, space: space,
                                        maxPixelSize: pixels, cropped: cropped, generation: generation)
            } catch {
                if !stopped() { Self.log.error("frame render failed for \(frame.name, privacy: .public) at \(pixels)px: \(error, privacy: .public)") }
                return nil
            }
            guard !stopped(), renderedImages.isCurrent(ticket) else { return nil }
            guard snapshot.isCurrent else { return nil }
            return lock.withLock {
                guard decodeGeneration == generation, !isRaw9Refined || learnedTileGeneration == tileGeneration,
                      !stopped(), renderedImages.isCurrent(ticket) else { return nil }
                let scene = settings.manual.adjustments.masks.isEmpty ? nil : OffWindowPreviews.Scene(entry)
                renderedImages.store(image, for: key, ticket: ticket, scene: scene)
                return image
            }
        }
        guard !Task.isCancelled, isCurrentDecode(generation) else { return nil }
        return FilmPicture(image: rendered, snapshot: decoded, correction: entry.frame.lens)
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
        let refined = peekFrameEntry(decode).map { $0.refined && $0.fits(decodeSide) } ?? false
        if !refined, let kept = renderedImages.image(for: neutralKey(decode, space: space, pixels: pixels,
                                                                    refined: true, geometry: geometry, cropped: cropped, decodeSide: decodeSide)) {
            return lock.withLock {
                decodeGeneration == generation && !(Self.isRaw9DecodeKey(decode) && learnedTileGeneration != tileGeneration)
            } ? kept : nil
        }
        let requestedKey = neutralKey(decode, space: space, pixels: pixels, refined: refined, geometry: geometry,
                                      cropped: cropped, decodeSide: decodeSide)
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
                             refined: entry.refined, geometry: geometry, cropped: cropped, decodeSide: decodeSide)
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
                      try displayImage(output.texture, space: space, gamut: .clip, maxPixelSize: pixels)
                  }) else { return nil }
            guard !stopped(), renderedImages.isCurrent(ticket) else { return nil }
            guard entry.snapshot?.isCurrent == true else { return nil }
            return lock.withLock {
                guard decodeGeneration == generation, !isRaw9Refined || learnedTileGeneration == tileGeneration else { return nil }
                renderedImages.store(image, for: key, ticket: ticket)
                return image
            }
        }
    }

    /// Decodes the frame for the frame view at exactly `longSide`, or waits for a decode of it
    /// already queued, and returns the result; `nil` when the raw cannot be decoded or the task
    /// was cancelled first. A window resized to a new size decodes again.
    private func frameDecode(_ frame: Frame, lens: LensSettings, longSide: Int, priority: Operation.QueuePriority,
                             generation: UInt64, verified: FrameHeaders.Snapshot? = nil) async -> LinearEntry? {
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
            // A request sized from a verified frame cannot switch to a newer base while queued.
            guard let snapshot = verified ?? FrameHeaders.shared.current(frame),
                  verified == nil || snapshot.isCurrent else { return nil }
            // A full-size input kept here may later be borrowed by Auto Defringe or a removal.
            let frame = snapshot.frame
            let source = snapshot.source
            if let entry = frameEntry(self.key(snapshot, lens: lens)), entry.fits(longSide) {
                return entry
            }
            let (previous, tileGeneration) = lock.withLock {
                (frameLinear.last(where: { $0.key.hasPrefix(path + "|") })?.entry, learnedTileGeneration)
            }
            let input: LinearFrame
            let refined: Bool
            let sampling: OffWindowPreviews.Sampling
            if let previous, previous.source == source, previous.fits(longSide), let kept = previous.input,
               previous.snapshot?.membersAreCurrent == true {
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
                let result: LinearFrame?
                do {
                    result = try frames.decode(frame, with: decoder, options: options,
                                               stopped: { stopped() || !self.isCurrentDecode(generation) })
                } catch {
                    if !stopped(), isCurrentDecode(generation) {
                        Self.log.error("frame decode failed for \(frame.name, privacy: .public) at \(longSide)px: \(error, privacy: .public)")
                    }
                    result = nil
                }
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
                  let decoded = try? lensStage.correct(input, with: lensCorrection(for: snapshot, settings: lens)) else { return nil }
            let valid = snapshot.isCurrent
            let entry = LinearEntry(decoded, requested: longSide, snapshot: valid ? snapshot : nil,
                                    refined: refined, input: input, sampling: sampling)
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
            guard let frame = FrameHeaders.shared.current(frame, matching: source)?.frame else { return false }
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
                    let entry = LinearEntry(scene, requested: base.requested, snapshot: base.snapshot, refined: true, input: refined,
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
        let (missing, trims): ([(stock: Stock, key: RendererKey)], UInt64) = renderersLock.withLock {
            var list: [(Stock, RendererKey)] = []
            list.reserveCapacity(_stocks.count)
            for i in _stocks.indices {
                let rKey = RendererKey(stock: _stockKeys[i], resolvedDigest: _stockDigests[i],
                                       renderGraphVersion: RenderGraph.version)
                if renderers[rKey] == nil { list.append((_stocks[i], rKey)) }
            }
            return (list, renderersTrims)
        }
        guard !missing.isEmpty else { return }
        // Build the first renderer on one thread to warm shared FilmPipelines and GrainField kernels.
        // Kept only for a stock still installed: one `reloadStocks` took away meanwhile would otherwise stay among the
        // renderers outside the archived ones' bound until the next reload. `renderer(for:settings:)` makes it if it is asked for.
        // Nor after a develop's trim since it began.
        func keep(_ made: [(RendererKey, FilmRenderer)]) {
            preparedStocksMade?()
            renderersLock.withLock {
                guard renderersTrims == trims else { return }
                for (key, renderer) in made where renderers[key] == nil && isInstalledStockKey(key.stock) {
                    renderers[key] = renderer
                }
            }
        }
        let first = try FilmRenderer(gpu: gpu, stock: missing[0].stock)
        keep([(missing[0].key, first)])
        guard missing.count > 1, renderersLock.withLock({ renderersTrims == trims }) else { return }
        let rest = Array(missing.dropFirst())
        let built = Slots<Result<FilmRenderer, Error>?>(Array(repeating: nil, count: rest.count))
        let gpuBox = UncheckedSendable(gpu)
        DispatchQueue.concurrentPerform(iterations: rest.count) { i in
            built.set(i, Result { try FilmRenderer(gpu: gpuBox.value, stock: rest[i].stock) })
        }
        // Every renderer made is kept, and the first failure in library order is thrown, as one made after another kept
        // those before it and threw that one.
        var pairs: [(RendererKey, FilmRenderer)] = []
        var failure: Error?
        for (i, outcome) in built.all.enumerated() {
            switch outcome {
            case .success(let renderer)?: pairs.append((rest[i].key, renderer))
            case .failure(let error)?: if failure == nil { failure = error }
            case nil: break
            }
        }
        keep(pairs)
        if let failure { throw failure }
    }

    /// `entry`'s stock resolved to the process and print medium `settings` choose, with the digest of that look; the
    /// installed stock and its own digest for settings that choose neither, or a variant the stock does not offer.
    private func stockRenderKey(for entry: (stock: Stock, digest: String)) -> StockRenderKey {
        StockRenderKey(id: entry.stock.id, digest: entry.digest,
                       revision: Self.stockRevisionDigest(entry.stock, baseDigest: entry.digest))
    }

    private func isInstalledStockKey(_ key: StockRenderKey) -> Bool {
        _installedKeySet.contains(key)
    }

    private func resolvedStock(for entry: (stock: Stock, digest: String), stockKey: StockRenderKey, settings: DevelopSettings?)
        -> (stock: Stock, digest: String) {
        guard let settings, settings.processID != nil || settings.printMediumID != nil else { return entry }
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

    private func resolvedStock(for entry: (stock: Stock, digest: String), settings: DevelopSettings?)
        -> (stock: Stock, digest: String) {
        guard let settings, settings.processID != nil || settings.printMediumID != nil else { return entry }
        return resolvedStock(for: entry, stockKey: stockRenderKey(for: entry), settings: settings)
    }

    /// The film passes for `entry` resolved to `settings`' process and print medium, keyed by
    /// `(stock.id, resolved digest, render graph)` with the installed stock's digest, made on first use.
    private func renderer(for entry: (stock: Stock, digest: String), settings: DevelopSettings?) throws -> FilmRenderer {
        let stockKey = stockRenderKey(for: entry)
        let resolved = resolvedStock(for: entry, stockKey: stockKey, settings: settings)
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
        let rendered = try renderer.render(frame, settings: settings, mayHoldGrainStrips: true)
        let image = try withExtendedLifetime(rendered) {
            try displayImage(rendered.image.texture, space: space, gamut: settings.outputGamut, maxPixelSize: side, gpu: gpu,
                             resize: resize, context: context())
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
            renderersTrims &+= 1
            renderers.removeAll()
            archivedRendererOrder.removeAll()
            resolvedStocks.removeAll()
            archivedResolvedOrder.removeAll()
        }
        decodeTurns.trimmed()
    }

    /// Empties every cache, for a new roll, and rejects work begun for the previous roll.
    public func removeAll() {
        refineQueue.cancelAllOperations()
        lensLock.withLock { lenses.removeAll() }
        lock.withLock {
            rollGeneration &+= 1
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
                                         snapshot: large.snapshot, fromFrame: large.sampling,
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
            let source = SourceStamp.of(frame.url)
            guard let source, let lookup = Self.previewSource(frame, at: source) else {
                return SourceStamp.of(frame.url) == source ? .failed(source) : .stopped
            }
            let frame = lookup.frame
            let choice = decoderChoices.choice(for: frame)
            let lens = lensCorrection(for: lookup, settings: lens)
            let decode = Self.key(lookup, choice, lens)
            if let entry = linear.object(forKey: decode as NSString), !(measuring && entry.scaled) {
                return .decoded(entry)
            }
            if !measuring, let large = frameEntry(decode), large.serves(Self.previewLongSide) {
                decodeTurns.beginRender()
                let scaled = try? Self.downscaled(large.frame, longSide: Self.previewLongSide, resize: resize)
                decodeTurns.endRender()
                if let scaled {
                    return storePreview(scaled, lens: nil, of: frame, snapshot: large.snapshot, fromFrame: large.sampling,
                                        generation: generation, stopped: stopped).map { .decoded($0) } ?? .stopped
                }
            }
            // The disk cache is keyed by the raw's whole content, read at the version this decode is of;
            // a request given up on stops the read between megabytes, and decodes nothing.
            var content: SourceDigests.Verified?
            if diskCache != nil {
                note("sheet-digest \(frame.name) +")
                defer { note("sheet-digest \(frame.name) -") }
                do {
                    content = try digests.digest(of: frame.url, stopped: { stopped() || !self.isCurrentDecode(generation) })
                } catch SourceDigests.Failure.stopped {
                    return .stopped
                } catch {}
                if content?.source != source { content = nil }
            }
            func diskKey(_ decoder: DecoderChoice) -> String? {
                content.map { LinearDiskCache.key(sha256: $0.sha256, longSide: Self.previewLongSide,
                                                 decoderVersion: decoder.decoderVersion, lensCorrection: false,
                                                 mergeLaw: frame.isMerged ? BracketMerge.lawVersion : nil) }
            }
            guard !stopped(), isCurrentDecode(generation) else { return .stopped }
            // A merge's key and lens came from the exact members in lookup. Reopening its
            // document here could pick up replacement members with the same document stamp.
            let snapshot: FrameHeaders.Snapshot
            if frame.isMerged {
                guard lookup.isCurrent else { return .stopped }
                snapshot = lookup
            } else if let header = FrameHeaders.shared.current(frame, matching: source) {
                // An ordinary RAW needed only its stamp before the cancellable content read.
                snapshot = header
            } else {
                return SourceStamp.of(frame.url) == source ? .failed(source) : .stopped
            }
            if let key = diskKey(choice), let kept = diskCache?.load(key, pool: gpu.texturePool) {
                lock.withLock { diskHits += 1 }
                return storePreview(kept, lens: lens, of: frame, snapshot: snapshot,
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
            // A decode overtaken by a source change cannot supply a verified picture or cache entry.
            guard snapshot.isCurrent else {
                return (try? lensStage.correct(decoded, with: lens)).map {
                    .decoded(LinearEntry($0, requested: Self.previewLongSide, snapshot: nil))
                } ?? .stopped
            }
            // Kept on disk under the decoder that made it, Apple's where the in-house decoder failed.
            if let key = diskKey(DecoderChoice.of(decoded)) { diskCache?.store(decoded, key: key) }
            return storePreview(decoded, lens: lens, of: frame, snapshot: snapshot,
                                generation: generation, stopped: stopped).map { .decoded($0) } ?? .stopped
        } ?? .stopped
    }

    /// Keeps `decoded`, the sheet's decode of `frame`'s raw at version `source`, under the decoder
    /// that made it, and measures it unless it is a frame view's decode `scaled` down, which is kept
    /// for pictures only; keeps neither for a raw that changed during its decode.
    private func storePreview(_ decoded: LinearFrame, lens: ResolvedLensCorrection?, of frame: Frame,
                              snapshot: FrameHeaders.Snapshot?, fromFrame: OffWindowPreviews.Sampling? = nil,
                              generation: UInt64, stopped: () -> Bool) -> LinearEntry? {
        guard !stopped(), isCurrentDecode(generation) else { return nil }
        let scaled = lens == nil
        guard let scene = try? lens.map({ try lensStage.correct(decoded, with: $0) }) ?? decoded else { return nil }
        guard let snapshot, snapshot.isCurrent else {
            return LinearEntry(scene, requested: Self.previewLongSide, snapshot: nil, scaled: scaled)
        }
        let source = snapshot.source, info = snapshot.frame.info
        let entry = LinearEntry(scene, requested: Self.previewLongSide, snapshot: snapshot, scaled: scaled, sampling: fromFrame)
        let key = Self.measurementKey(frame, source)
        // Measured once per version of the raw, from the first sheet decode, so every later render agrees,
        // with its descriptor from the same grid.
        if !scaled, lock.withLock({ analyses[key] == nil }) {
            let measured = ExposureAnalyzer.measure(decoded, workingSpace: gpu.workingColorSpace, info: info,
                                                    clipFloorStops: FrameDecoder.clipFloorStops(of: frame))
            guard SourceStamp.of(frame.url) == source else {
                return LinearEntry(scene, requested: Self.previewLongSide, snapshot: nil)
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
        let rendered = try renderer.render(frame, settings: settings, reuseToneBase: true, mayHoldGrainStrips: true)
        let output = try applyGeometry(rendered.image, geometry: settings.geometry, applyCrop: applyCrop)
        let image = try withExtendedLifetime(output) {
            try displayImage(output.texture, space: space, gamut: settings.outputGamut, maxPixelSize: maxPixelSize, ownsTexture: true)
        }
        recordRenderTime(since: began, gpuSeconds: rendered.gpuSeconds)
        return image
    }

    private func renderFrame(_ entry: LinearEntry, stockInfo: (stock: Stock, digest: String), with renderer: FilmRenderer,
                             settings: DevelopSettings, space: OutputSpace, maxPixelSize: Int,
                             cropped: Bool, generation: UInt64) throws -> CGImage {
        let began = CACurrentMediaTime()
        let hasCropSession = lock.withLock { cropSessionFilm != nil }
        let sessionKey: UncroppedFilmKey? = (!cropped || hasCropSession) ? Self.uncroppedFilmSettings(settings).map {
            UncroppedFilmKey(entryID: entry.id, stockID: stockInfo.stock.id, stockDigest: stockInfo.digest, settings: $0)
        } : nil
        let (cachedTexture, sessionGeneration) = lock.withLock { () -> (PooledTexture?, UInt64) in
            guard let sessionKey, let cached = cropSessionFilm, cached.key == sessionKey else {
                return (nil, cropSessionGeneration)
            }
            cropSessionHits += 1
            return (cached.texture, cropSessionGeneration)
        }
        let baseTexture: PooledTexture
        let gpuSeconds: Double
        var cachedBase = cachedTexture != nil
        if let cachedTexture {
            baseTexture = cachedTexture
            gpuSeconds = 0
        } else {
            let rendered = try renderer.render(entry.frame, settings: settings, reuseToneBase: true, mayHoldGrainStrips: true)
            baseTexture = rendered.image
            gpuSeconds = rendered.gpuSeconds
            if !cropped, entry.source != nil, let sessionKey, !decodeTurns.isDevelopRunning {
                lock.withLock {
                    guard decodeGeneration == generation, cropSessionGeneration == sessionGeneration else { return }
                    cropSessionFilm = (sessionKey, baseTexture)
                    cropSessionMisses += 1
                    cachedBase = true
                }
            }
        }
        let output = try applyGeometry(baseTexture, geometry: settings.geometry, applyCrop: cropped)
        let ownsTexture = !cachedBase || output.texture !== baseTexture.texture
        let image = try withExtendedLifetime(output) {
            try displayImage(output.texture, space: space, gamut: settings.outputGamut, maxPixelSize: maxPixelSize, ownsTexture: ownsTexture)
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
    /// most `maxPixelSize`, area-resized in linear light as a long-edge develop is. Colours `space`
    /// cannot hold, light above display white among them, come into it by `gamut` as a develop's do
    /// (`OutputGamut`): a film's by its frame's mapping, the neutral scene's by the clip.
    func displayImage(_ texture: MTLTexture, space: OutputSpace, gamut: OutputGamut, maxPixelSize: Int,
                      ownsTexture: Bool = false) throws -> CGImage {
        // While a develop runs, a context of its own, whose surfaces go with it.
        try Self.displayImage(texture, space: space, gamut: gamut, maxPixelSize: maxPixelSize, gpu: gpu, resize: resize,
                              context: decodeTurns.isDevelopRunning ? gpu.makeContext() : gpu.ciContext,
                              ownsTexture: ownsTexture)
    }

    static func displayImage(_ texture: MTLTexture, space: OutputSpace, gamut: OutputGamut, maxPixelSize: Int,
                             gpu: GPU, resize: AreaResize, context: @autoclosure () -> CIContext,
                             ownsTexture: Bool = false) throws -> CGImage {
        // Resized, mapped and converted in one command buffer, into memory the picture reads where it lies: the bytes the
        // three steps made one after another (`GPU.displayImage`).
        try gpu.displayImage(texture, space: space, gamut: gamut, maxPixelSize: maxPixelSize, resize: resize,
                             ownsTexture: ownsTexture, context: context())
    }
}

struct UncheckedSendable<T>: @unchecked Sendable {
    let value: T
    init(_ value: T) { self.value = value }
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
        guard Self.previewSource(plan.snapshot.frame)?.source == plan.source else { throw OffWindowPreviews.Failure.sourceChanged }
        guard isCurrentDecode(plan.generation) else { throw OffWindowPreviews.Failure.unavailable }
        if work.contains(.cover), let coverage = preview.cover, let scene = plan.coverScene,
           let mask = plan.mask, mask.isEnabled, let cover = request.cover, case .film(_, let settings, _) = request.picture {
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
        guard let snapshot = Self.previewSource(request.frame) else { throw OffWindowPreviews.Failure.sourceUnavailable }
        let frame = snapshot.frame
        let scene: (key: String, route: DecoderRoute)? = lensLock.withLock {
            guard let kept = lenses[frame.url.path], kept.snapshot.hasSameSource(as: snapshot), let decoder = kept.decoder else { return nil }
            let settings = request.picture.lens
            let correction = kept.applied.first { $0.settings == settings }?.lens ?? LensResolver.resolve(kept.file, settings: settings)
            return (Self.key(snapshot, decoder, correction), OffWindowPreviews.route(for: decoder))
        }
        let decode = scene?.key, route = scene?.route ?? decoderChoices.route

        switch request.picture {
        case .film(let index, let settings, let stockOverride):
            guard let installed = stockEntry(index) else { throw OffWindowPreviews.Failure.invalidRequest }
            let stock = stockOverride ?? installed
            guard stock.stock.id == installed.stock.id else { throw OffWindowPreviews.Failure.invalidRequest }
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
            let decodeSide = Self.frameDecodeSide(forPixels: request.pixels, frame: frame, geometry: settings.geometry)
            let picture = decode.flatMap { decode in
                renderedImages.peekPicture(filmKey(decode, index, stock, settings, request.space, request.pixels,
                                                   frameSized: true, refined: true, decodeSide: decodeSide))
                    ?? renderedImages.peekPicture(filmKey(decode, index, stock, settings, request.space, request.pixels,
                                                          frameSized: true, decodeSide: decodeSide))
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
            return .init(snapshot: snapshot, generation: generation, route: route, stock: resolvedStock(for: stock, settings: settings).stock,
                         image: picture?.image,
                         coverScene: picture?.scene, mask: mask, coverage: coverage, probe: probe, limits: limits)
        case .neutral:
            guard request.cover == nil else { throw OffWindowPreviews.Failure.invalidRequest }
            let image = decode.flatMap { decode in
                renderedImages.peek(neutralKey(decode, space: request.space, pixels: request.pixels, refined: true))
                    ?? renderedImages.peek(neutralKey(decode, space: request.space, pixels: request.pixels))
            }
            return .init(snapshot: snapshot, generation: generation, route: route, stock: nil, image: image,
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
    /// When a plan has waited in the removal queue, its box applies only to the version it was drawn on.
    public func removalInput(_ frame: Frame, lens: LensSettings, box: RemovalPatch.Box,
                             matching stamp: SourceStamp? = nil) async throws -> RemovalPipeline.Crop {
        try await withFullDecode(frame, for: .removal, matching: stamp) { [self] decoded, _ in
            try RemovalPipeline.Crop(box: box, rgb: lensStage.removalInput(decoded, removals: lens.removals, box: box),
                                     decoder: decoded.decoderVersion)
        }
    }

    public func automaticDefringe(_ frame: Frame, settings: LensSettings) async throws -> LensSettings.Defringe {
        try await withFullDecode(frame, for: .defringe) { [self] decoded, snapshot in
            try lensStage.automaticDefringe(decoded, with: lensCorrection(for: snapshot, settings: settings))
        }
    }

    private enum FullDecodeUse: String {
        case removal = "removal-input"
        case defringe = "auto-defringe"
    }

    private static func removalMatches(_ frame: Frame, expected: SourceStamp?, snapshot: FrameHeaders.Snapshot) -> Bool {
        if let expected, expected != snapshot.source { return false }
        guard let drawn = frame.merge?.document else { return true }
        guard let current = snapshot.frame.merge?.document else { return false }
        // A newly written merge can still have the camera's finer capture times in memory. The document keeps milliseconds.
        return drawn == current || (try? drawn.encoded()) == (try? current.encoded())
    }

    private func withFullDecode<T: Sendable>(_ frame: Frame, for use: FullDecodeUse, matching expected: SourceStamp? = nil,
                                              process: @escaping @Sendable (LinearFrame, FrameHeaders.Snapshot) throws -> T) async throws -> T {
        try Task.checkCancellation()
        let operation = use.rawValue
        let generation = lock.withLock { decodeGeneration }
        let path = frame.url.path
        // The decode before the stage is one whatever the lens settings, so the frame view's is found by its file, not its key.
        let held: LinearEntry? = lock.withLock { frameLinear.last(where: { $0.key.hasPrefix(path + "|") })?.entry }.flatMap { entry in
            guard let input = entry.input, input.lens == nil, LensStage.isFullSize(input),
                  let stamp = entry.source, stamp == SourceStamp.of(frame.url) else { return nil }
            return entry
        }
        let queue = held == nil ? decodeQueue : renderQueue
        let made: Result<T, any Error>? = await QueuedWork.runStoppable(on: queue, priority: .high) { [self] stopped in
            func halted() -> Bool { stopped() || !isCurrentDecode(generation) }
            guard !halted() else { return nil }
            // The stamp, merge members and base lens must all come from the same version of the document.
            guard let snapshot = FrameHeaders.shared.current(frame, matching: held?.source) else {
                return .failure(use == .removal ? RemovalError.invalid("the raw cannot be read") : SourceDigests.Failure.unreadable(frame.name))
            }
            // Auto Defringe can measure a replacement. A removal box belongs to the composition it was drawn on.
            if use == .removal, !Self.removalMatches(frame, expected: expected, snapshot: snapshot) {
                return .failure(RemovalError.invalid("the raw changed while it was read"))
            }
            let decoded: LinearFrame
            if let input = held?.input {
                decoded = input
            } else {
                note("\(operation)-turn \(frame.name) +")
                guard decodeTurns.beginPreview(stopped: halted) else {
                    note("\(operation)-turn \(frame.name) -")
                    return nil
                }
                note("\(operation)-turn \(frame.name) -")
                note("\(operation)-decode \(frame.name) +")
                // The same tiles as a develop, so the tools see the pixels the lens stage will receive.
                var options = DecodeOptions()
                options.tileSize = RollDeveloper.decodeTile
                options.learnedTileSize = lock.withLock { _learnedDecodeTile }
                options.lensCorrection = false
                let result = Result { try frames.decode(snapshot.frame, with: decoder, options: options, stopped: halted) }
                decodeTurns.endPreview()
                note("\(operation)-decode \(frame.name) -")
                trimWhenIdle()
                switch result {
                case .failure(let error): return .failure(error)
                case .success(let whole):
                    if use == .removal { lock.withLock { _lastRemovalInputTile = whole.pins?.tileSize } }
                    decoded = whole
                }
            }
            guard !halted() else { return nil }
            note("\(operation) \(frame.name) +")
            decodeTurns.beginRender()
            let result = Result { try process(decoded, snapshot) }
            decodeTurns.endRender()
            note("\(operation) \(frame.name) -")
            // Check the document and its members again after analysis, including when the input was held.
            guard !halted() else { return nil }
            guard FrameHeaders.shared.current(snapshot.frame, matching: snapshot.source) != nil else {
                return .failure(use == .removal ? RemovalError.invalid("the raw changed while it was read") : SourceDigests.Failure.changedWhileRead)
            }
            return result
        }
        guard let made else { throw CancellationError() }
        return try made.get()
    }

    struct MaskInputRequest: Sendable {
        let snapshot: FrameHeaders.Snapshot
        let generation: UInt64
        fileprivate let roll: UInt64
    }

    /// Each attempt belongs to the generation in which validation began. A smart-mask click may try
    /// again after a trim, but only for the same roll, RAW or merge document, and member versions.
    func maskInputRequest(_ frame: Frame, retrying previous: MaskInputRequest? = nil) -> MaskInputRequest? {
        guard !Task.isCancelled else { return nil }
        let (generation, roll) = lock.withLock { (decodeGeneration, rollGeneration) }
        if let previous {
            guard previous.roll == roll, previous.generation != generation else { return nil }
        }
        guard let source = previous?.snapshot.source ?? SourceStamp.of(frame.url) else { return nil }
        note("mask-input-header \(frame.name) +")
        defer { note("mask-input-header \(frame.name) -") }
        guard let snapshot = FrameHeaders.shared.current(frame, matching: source), !Task.isCancelled,
              previous?.snapshot.membersAreCurrent != false else { return nil }
        return MaskInputRequest(snapshot: snapshot, generation: generation, roll: roll)
    }

    func isCurrent(_ request: MaskInputRequest) -> Bool { isCurrentDecode(request.generation) }

    /// The picture smart masks are made from for `frame` (`MaskInputPicture`, docs/masking-plan.md section 3): made from the decode the
    /// frame view holds of it when that is at least `MaskInputPicture.longSide` long or the whole raw, and otherwise from a decode of
    /// its own at that size, which nothing keeps, so the frame view's decode stays as it was. The last one made is kept for the next
    /// mask on the frame (17.5 MB at 2560 × 1707, counted by the develop's gate and let go by `trimForDevelop`). From a held decode
    /// it costs the print's pass, the resize and the read back (S1b: 3 to 5 ms of GPU and 2 ms); a decode of its own adds the
    /// decode, while a develop runs after its frames (`DecodeTurns`). `nil` when the raw cannot be decoded, changed meanwhile, or the
    /// task was cancelled.
    public func maskInputPicture(_ frame: Frame, lens: LensSettings, priority: Operation.QueuePriority = .high) async -> MaskInputPicture? {
        guard let request = maskInputRequest(frame) else { return nil }
        return await maskInputPicture(request, lens: lens, priority: priority)
    }

    func maskInputPicture(_ request: MaskInputRequest, lens: LensSettings,
                          priority: Operation.QueuePriority = .high) async -> MaskInputPicture? {
        guard !Task.isCancelled, isCurrent(request) else { return nil }
        let snapshot = request.snapshot, generation = request.generation
        let frame = snapshot.frame
        let decodeKey = cachedKey(frame, lens: lens, source: snapshot.source)
        if let kept = lock.withLock({ decodeGeneration == generation ? maskInput : nil }), kept.key == decodeKey { return kept.picture }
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
                note("mask-input-turn \(frame.name) +")
                guard decodeTurns.beginPreview(stopped: halted) else {
                    note("mask-input-turn \(frame.name) -")
                    return nil
                }
                note("mask-input-turn \(frame.name) -")
                note("mask-input-decode \(frame.name) +")
                let lens = lensCorrection(for: snapshot, settings: lens)
                var options = Self.frameDecodeOptions(longSide: MaskInputPicture.longSide)
                options.lensCorrection = false
                let result = try? lensStage.correct(frames.decode(frame, with: decoder, options: options, stopped: halted), with: lens)
                decodeTurns.endPreview()
                note("mask-input-decode \(frame.name) -")
                trimWhenIdle()
                // A raw that changed during its decode gives a picture of neither version: no mask is made from it.
                guard let result, !halted(), SourceStamp.of(frame.url) == snapshot.source else { return nil }
                entry = LinearEntry(result, requested: MaskInputPicture.longSide, snapshot: snapshot)
            }
            note("mask-input \(frame.name) +")
            decodeTurns.beginRender()
            let picture = try? maskInputLock.withLock { () throws -> MaskInputPicture in
                if maskInputMaker == nil { maskInputMaker = try MaskInputPictureMaker(gpu: gpu) }
                return try maskInputMaker!.make(from: entry.frame)
            }
            decodeTurns.endRender()
            note("mask-input \(frame.name) -")
            guard let picture, !halted(), SourceStamp.of(frame.url) == snapshot.source, snapshot.membersAreCurrent else { return nil }
            return lock.withLock {
                guard !stopped(), decodeGeneration == generation else { return nil }
                maskInput = (keepKey(frame, madeFrom: entry), picture)
                return picture
            }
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
        guard let snapshot = Self.previewSource(frame),
              let entry = peekFrameEntry(cachedKey(snapshot.frame, lens: lens, source: snapshot.source)), entry.source == snapshot.source,
              let picture = try? entry.frame.maskPicture,
              let made = try? Self.maskFrame(of: snapshot.frame, pictureWidth: picture.width, pictureHeight: picture.height,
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

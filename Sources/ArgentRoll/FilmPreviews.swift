import ArgentCore
import CoreGraphics
import CoreImage
import CryptoKit
import Foundation
import Metal
import os
import QuartzCore
import simd

/// Apple's scaled decode, RAW 8's or RAW 9's, resolves fine texture differently from its full decode
/// area-resized, which is what a develop resized to the same pixels shows. So once its film is up,
/// the frame on screen is decoded again the develop's way and that decode replaces the scaled one
/// (`refineFrame`); the in-house decoder's scaled decodes are made that way already.
public final class FilmPreviews: @unchecked Sendable {
    private static let log = Logger(subsystem: "camera.argent.Argent", category: "previews")
    public static let previewLongSide = 960
    public static let maximumInteractiveCropDecodeSide = 4912
    public static let concurrentDecodes = 2
    static func measurementLimit(physicalMemory: UInt64 = ProcessInfo.processInfo.physicalMemory,
                                 activeProcessorCount: Int = ProcessInfo.processInfo.activeProcessorCount) -> Int {
        physicalMemory >= 24 << 30 && activeProcessorCount >= 12 ? 4 : concurrentDecodes
    }
    public static func idlePoolBytes(physicalMemory: UInt64 = ProcessInfo.processInfo.physicalMemory) -> Int {
        min(384 << 20, max(64 << 20, Int(min(UInt64(Int.max), physicalMemory / 64))))
    }
    public static let inHouseDecodesAtOnce: Int? = 1

    private struct StockRenderKey: Hashable, Sendable {
        let id: String
        let digest: String
        let revision: String
    }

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

    private struct RendererKey: Hashable, Sendable {
        let stock: StockRenderKey
        let resolvedDigest: String
        let renderGraphVersion: String
    }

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
    public var stocks: [Stock] { renderersLock.withLock { _stocks } }
    public var stockDigests: [String] { renderersLock.withLock { _stockDigests } }

    final class LinearEntry: @unchecked Sendable {
        let id = UUID()
        let sampling: OffWindowPreviews.Sampling
        let downscaledTo: Int?
        let frame: LinearFrame
        let input: LinearFrame?
        let requested: Int
        let snapshot: FrameHeaders.Snapshot?
        var source: SourceStamp? { snapshot?.source }
        var info: ARWFrameInfo? { snapshot?.frame.info }
        let refined: Bool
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

        func serves(_ longSide: Int) -> Bool { requested >= longSide || frame.scale >= 1 }

        func fits(_ longSide: Int) -> Bool { requested == longSide || (frame.scale >= 1 && longSide >= self.longSide) }
    }

    private let gpu: GPU
    private let decoder: ChosenDecoder
    private let frames: FrameDecoder
    public let decoderChoices: DecoderChoices
    private var renderers: [RendererKey: FilmRenderer] = [:]
    private var archivedRendererOrder: [RendererKey] = []
    private static let maxArchivedRenderers = 8
    private var resolvedStocks: [VariantKey: (stock: Stock, digest: String)] = [:]
    private var archivedResolvedOrder: [VariantKey] = []
    private static let maxArchivedResolvedStocks = 16
    private let renderersLock = NSLock()
    private var renderersTrims: UInt64 = 0
    var preparedStocksMade: (@Sendable () -> Void)?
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
    private let measurementCeiling: Int
    private var runningMeasurements = (total: 0, classic: 0)
    private let renderQueue = OperationQueue()
    private let linear = NSCache<NSString, LinearEntry>()
    private let renderedImages: RenderedImageCache
    private let offWindowLane = OffWindowPreviews.Lane()
    private let patches: (any RemovalPatchSource)?
    private let renderedBytes: Int
    /// The frame view's decodes, least recently used first, at most `framesKept`, keyed like
    /// `linear`; under `lock`. A plain list rather than an `NSCache`, which may evict the entry it
    /// has just stored and so decode the frame on screen twice.
    private var frameLinear: [(key: String, entry: LinearEntry)] = []
    private let framesKept: Int
    private var cropSessionFilm: (key: UncroppedFilmKey, texture: PooledTexture)?
    private var focusedFramePath: String?
    private var cropSessionHits = 0
    private var cropSessionMisses = 0
    private var cropSessionGeneration: UInt64 = 0
    private struct KeptMaskInput {
        let key: String
        let picture: MaskInputPicture
        /// The frame view's decode it was made from; nil for one made from a decode of its own.
        let decode: UUID?
        /// The files it was made from, a merged frame's exposures among them.
        let snapshot: FrameHeaders.Snapshot
        /// The last picture anyone asked for stays its frame's, whatever the frame view decodes next. One made ahead, or stepped
        /// from, answers an ask only while the ask would have it made from the same decode: another decode has other pixels, and a
        /// mask may not depend on what was made before it was asked for.
        var isAsked = false
    }

    /// Least recently used first, at most `maskInputsKept`: this frame's and the one stepped from.
    private var maskInputs: [KeptMaskInput] = []
    private static let maskInputsKept = 2
    private let maskInputWork = SharedWork<String, KeptMaskInput>()
    private var refinedOverlays: [(key: RefinedOverlayKey, values: [UInt8])] = []
    static let refinedOverlaysKept = 4
    private var refinedOverlayCounts = (made: 0, kept: 0)
    private var regionCoverageFailure: String?
    private var renderTimes: [(ended: CFTimeInterval, gpu: Double, whole: Double)] = []
    private var maskInputMaker: MaskInputPictureMaker?
    private let maskInputLock = NSLock()
    private let lock = NSLock()
    private var decodeGeneration: UInt64 = 0
    private var rollGeneration: UInt64 = 0
    private var decodes = 0
    private var diskHits = 0
    private var analyses: [String: ExposureAnalysis] = [:]
    private var descriptors: [String: SequenceDescriptor] = [:]
    private let diskCache: LinearDiskCache?
    private let digests: SourceDigests
    private var frameDecodes: [String: Operation] = [:]
    private var sheetDecodes: [String: Operation] = [:]
    private var decodesFinished = 0
    public static let idleTrimDelay: Duration = .seconds(2)
    public static let refineSettle: Duration = .milliseconds(300)
    public static let developRenderedBytes = 64 << 20
    public static let developMaskFieldBytes = MaskFieldCache.defaultMaximumBytes / 2
    public static let developRefinerBytes = MaskRefiner.defaultMaximumBytes / 2
    public static let developPatchBytes = LensStage.defaultKeptPatchBytes / 2

    private let fullDecoder: AppleRawDecoder
    public let decodeTurns = DecodeTurns()
    private let refineQueue = OperationQueue()
    private var refines = true
    private var refinementPaused = false
    private var refinementsStarted = 0, refinementsInstalled = 0, refinementsDropped = 0
    private var _learnedDecodeTile: Int?
    private var learnedTileGeneration: UInt64 = 0
    private var _lastRemovalInputTile: Int?
    var lastRemovalInputTile: Int? { lock.withLock { _lastRemovalInputTile } }
    private var observer: (@Sendable (String) -> Void)?
    private let observerLock = NSLock()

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
        measurementCeiling = decoderChoices.route == .raw9 ? Self.measurementLimit() : Self.concurrentDecodes
        self._learnedDecodeTile = learnedDecodeTile
        renderedBytes = RenderedImageCache.budget(filmBytes: filmCacheBytes, frameBytes: frameImageBytes)
        renderedImages = RenderedImageCache(byteLimit: renderedBytes)
        let gpu = try GPU(maxIdlePoolBytes: Self.idlePoolBytes())
        self.gpu = gpu
        // Every Apple decode in a Core Image context of its own: one rendered through a shared context
        // makes a later decode in a context of its own, as the frame view's refinement, 1.6 to 3.2 times
        // as slow while that shared context lives (measured, docs/decoder.md section 18), at no cost to
        // the sheet's own decodes.
        decoder = ChosenDecoder(gpu: gpu, choices: decoderChoices, contextPerDecode: true, inHouseAtOnce: inHouseDecodesAtOnce)
        fullDecoder = AppleRawDecoder(gpu: gpu, contextPerDecode: true)
        frames = FrameDecoder(gpu: gpu, digests: digests)
        _ = try gpu.shaderLibrary()
        resize = try AreaResize(gpu: gpu)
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

    public var maskSeeds: MaskSeedProvider? {
        get { gpu.maskRefiner.seeds }
        set { gpu.maskRefiner.seeds = newValue }
    }

    public var decodeCount: Int { lock.withLock { decodes } }

    var lensCount: Int { lensLock.withLock { lenses.count } }

    public var diskHitCount: Int { lock.withLock { diskHits } }

    public var renderedCacheBytes: Int { renderedImages.storedBytes }
    public var renderedCacheCount: Int { renderedImages.count }
    public var renderedCacheLimit: Int { renderedImages.byteLimit }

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

    private func invalidateCropSession() {
        cropSessionFilm = nil
        cropSessionGeneration &+= 1
    }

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
        guard let scaled = Int(exactly: (Double(requested) / fraction).rounded()), scaled < cap else { return cap }
        // The side whose crop has the pixels asked for: a crop a pixel over is reduced to them, and a reduction that small blurs.
        let side = [scaled, scaled + 1, scaled - 1].first { side in
            // A decode's short side is rounded up (`InHouseDecoder.scaledSize`, and Core Image's own).
            let short = Int((Double(side) * min(aspect, 1 / aspect) - 1e-3).rounded(.up))
            let canvas = canvasAspect >= 1 ? (side, short) : (short, side)
            let crop = geometry.crop.pixelSize(canvasWidth: canvas.0, canvasHeight: canvas.1)
            return max(crop.width, crop.height) == requested
        }
        return max(requested, side ?? scaled)
    }

    public static func sourceAspect(for frame: Frame) -> Double {
        frame.info.isPortrait ? 2.0 / 3.0 : 3.0 / 2.0
    }

    public static func frameDecodeSide(forPixels pixels: Int, frame: Frame, geometry: GeometrySettings, cropped: Bool = true,
                                       maximumSide: Int = maximumInteractiveCropDecodeSide) -> Int {
        frameDecodeSide(forPixels: pixels, geometry: geometry, cropped: cropped,
                        sourceAspect: sourceAspect(for: frame), maximumSide: maximumSide)
    }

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
            guard let snapshot = Self.previewSource(frame, at: source), snapshot.frame.baseURL == frame.baseURL else {
                return LensFile(reading: frame.baseURL)
            }
            return resolveLens(snapshot, .default).file
        }.value
    }

    private static func previewSource(_ frame: Frame, at source: SourceStamp? = nil) -> FrameHeaders.Snapshot? {
        if frame.isMerged { return FrameHeaders.shared.current(frame, matching: source) }
        return (source ?? SourceStamp.of(frame.url)).map { .init(frame: frame, source: $0) }
    }

    private static func key(_ snapshot: FrameHeaders.Snapshot, _ decoder: DecoderChoice,
                            _ lens: ResolvedLensCorrection?) -> String {
        let version = snapshot.members.reduce(into: snapshot.source.key) { $0 += "+\($1.source.key)" }
        return "\(snapshot.frame.url.path)|\(version)|\(decoder.rawValue)|\(lens?.digest ?? "no-scene")"
    }

    private static func unresolvedKey(_ frame: Frame, _ source: SourceStamp? = nil) -> String {
        "\(frame.url.path)|\(source?.key ?? "none")|\(DecoderChoice.apple.rawValue)|no-scene"
    }

    func key(_ frame: Frame, lens: LensSettings) -> String {
        guard let snapshot = Self.previewSource(frame) else { return Self.unresolvedKey(frame) }
        return key(snapshot, lens: lens)
    }

    func key(_ snapshot: FrameHeaders.Snapshot, lens: LensSettings) -> String {
        let frame = snapshot.frame
        return Self.key(snapshot, decoderChoices.choice(for: frame), lensCorrection(for: snapshot, settings: lens))
    }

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
        guard let (snapshot, decoder, correction) = scene, snapshot.membersAreCurrent else {
            return (Self.unresolvedKey(frame, source), nil, nil)
        }
        return (Self.key(snapshot, decoder, correction), snapshot, correction)
    }

    private func cachedKey(_ frame: Frame, lens settings: LensSettings, source: SourceStamp? = nil) -> String {
        cachedScene(frame, lens: settings, source: source).key
    }

    private func keepKey(_ frame: Frame, madeFrom entry: LinearEntry) -> String {
        guard let snapshot = entry.snapshot else { return Self.unresolvedKey(frame) }
        let decoder = DecoderChoice.of(entry.frame)
        let path = snapshot.frame.url.path
        lensLock.withLock {
            if lenses[path]?.snapshot.hasSameSource(as: snapshot) == true {
                lenses[path]?.snapshot = snapshot
                lenses[path]?.decoder = decoder
            }
        }
        return Self.key(snapshot, decoder, entry.frame.lens)
    }

    private static func measurementKey(_ frame: Frame, _ source: SourceStamp) -> String { "\(frame.url.path)|\(source.key)" }

    private func stockEntry(_ index: Int) -> (stock: Stock, digest: String)? {
        renderersLock.withLock {
            guard _stocks.indices.contains(index) else { return nil }
            return (_stocks[index], _stockDigests[index])
        }
    }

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

    public func hasLinearPreview(_ frame: Frame, lens: LensSettings) -> Bool {
        linear.object(forKey: cachedKey(frame, lens: lens) as NSString) != nil
    }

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
            return lock.withLock {
                guard decodeGeneration == generation, !stopped(), renderedImages.isCurrent(ticket) else { return nil }
                renderedImages.store(image, for: key, ticket: ticket, scene: scene)
                return image
            }
        }
        guard !Task.isCancelled, isCurrentDecode(generation) else { return nil }
        return FilmPicture(image: rendered, snapshot: snapshot, correction: preview.frame.lens)
    }

    public func importPreview(_ frame: Frame, stock: Stock, space: OutputSpace, gamut: OutputGamut, pixels: Int) async throws -> CGImage? {
        let labBalance = RollControls(labBalance: .neutral).settings(for: stock).labBalance
        var settings = DevelopSettings(labBalance: labBalance, grain: stock.grain == nil ? 0 : 1,
                                       halation: stock.halation != nil, sharpen: true)
        settings.outputGamut = gamut
        return try await uninstalledStockPreview(frame, stock: stock, settings: settings, space: space, pixels: pixels)
    }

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

    public enum MeasurementOutcome: Sendable, Equatable {
        case measured(FrameMeasurement, SequenceDescriptor?)
        case failed(SourceStamp?)
        case stopped
    }

    public func cachedMeasurement(_ frame: Frame) -> FrameMeasurement? {
        guard let source = SourceStamp.of(frame.url) else { return nil }
        return lock.withLock { analyses[Self.measurementKey(frame, source)] }.map { FrameMeasurement(analysis: $0, source: source) }
    }

    public func cachedDescriptor(_ frame: Frame) -> SequenceDescriptor? {
        guard let source = SourceStamp.of(frame.url) else { return nil }
        return lock.withLock { descriptors[Self.measurementKey(frame, source)] }
    }

    public func analysis(_ frame: Frame, priority: Operation.QueuePriority = .normal) async -> ExposureAnalysis? {
        await measurement(frame, priority: priority)?.analysis
    }

    public func measurement(_ frame: Frame, priority: Operation.QueuePriority = .normal) async -> FrameMeasurement? {
        guard case .measured(let measured, _) = await measure(frame, priority: priority) else { return nil }
        return measured
    }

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

    private static func describe(_ decoded: LinearFrame, info: ARWFrameInfo, clipFloorStops: Float) -> SequenceDescriptor {
        let noise = DecodedNoise.appleDecode(model: info.model, iso: info.iso, pins: decoded.pins)
        return SequenceDescriptor(grid: ExposureAnalyzer.grid(pixels: ExposureAnalyzer.pixels(of: decoded.texture),
                                                              width: decoded.width, height: decoded.height, noise: noise,
                                                              clipFloorStops: clipFloorStops), noise: noise)
    }

    public func seedAnalysis(_ analysis: ExposureAnalysis, for frame: Frame, source: SourceStamp) {
        guard analysis.isCurrent else { return }
        let key = Self.measurementKey(frame, source)
        lock.withLock { if analyses[key] == nil { analyses[key] = analysis } }
    }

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

    public func prepareMaskKernels() async {
        let cache = gpu.maskFields, refiner = gpu.maskRefiner
        await Task.detached(priority: .userInitiated) {
            try? cache.prepareBrushLibrary()
            try? cache.prepareFollowEdges()
            try? refiner.prepare()
        }.value
    }

    public func holdFrameDecode(_ frame: Frame, lens: LensSettings, pixels: Int) async {
        guard peekFrameEntry(cachedKey(frame, lens: lens)) == nil else { return }
        let generation = lock.withLock { decodeGeneration }
        _ = await frameDecode(frame, lens: lens, longSide: Self.frameDecodeSide(forPixels: pixels), priority: .veryHigh, generation: generation)
    }

    public func wantFrameDecode(_ frame: Frame, lens: LensSettings, pixels: Int) { Task { await holdFrameDecode(frame, lens: lens, pixels: pixels) } }

    public func keepsFrameDecode(_ frame: Frame, lens: LensSettings, pixels: Int) -> Bool {
        peekFrameEntry(cachedKey(frame, lens: lens))?.fits(Self.frameDecodeSide(forPixels: pixels)) == true
    }

    public func hasFrameDecode(_ frame: Frame, lens: LensSettings, pixels: Int) -> Bool {
        frameEntry(cachedKey(frame, lens: lens))?.fits(Self.frameDecodeSide(forPixels: pixels)) == true
    }

    public func isFrameDecodeRefined(_ frame: Frame, lens: LensSettings, pixels: Int,
                                     geometry: GeometrySettings = .identity, cropped: Bool = true,
                                     maximumDecodeSide: Int? = nil) -> Bool {
        guard let entry = peekFrameEntry(cachedKey(frame, lens: lens)) else { return false }
        let decodeSide = Self.frameDecodeSide(forPixels: pixels, frame: frame, geometry: geometry, cropped: cropped,
                                              maximumSide: maximumDecodeSide ?? Self.maximumInteractiveCropDecodeSide)
        return entry.refined && entry.fits(decodeSide)
    }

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
            self.lock.withLock {
                guard self.decodeGeneration == generation else { operation.cancel(); return }
                if let pending = self.pendingFrameDecode(path, raisingTo: priority) { operation.addDependency(pending) }
                self.frameDecodes[path] = operation
                queued = operation
            }
        }) { [self] stopped in
            guard !stopped(), isCurrentDecode(generation) else { return nil }
            guard let snapshot = verified ?? FrameHeaders.shared.current(frame),
                  verified == nil || snapshot.isCurrent else { return nil }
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
            guard decodeTurns.beginPreview(stopped: halted) else { return false }
            defer { decodeTurns.endPreview() }
            lock.withLock { refinementsStarted += 1 }
            note("refine \(frame.name) \(width) +")
            defer { note("refine \(frame.name) \(width) -") }
            decoder.trim()
            var options = DecodeOptions()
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

    public var refinesFrameDecodes: Bool {
        get { lock.withLock { refines } }
        set { lock.withLock { refines = newValue } }
    }

    public var pausesRefinement: Bool {
        get { lock.withLock { refinementPaused } }
        set { lock.withLock { refinementPaused = newValue } }
    }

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

    public var refinementCounts: (started: Int, installed: Int, dropped: Int) {
        lock.withLock { (refinementsStarted, refinementsInstalled, refinementsDropped) }
    }

    private func isCurrentDecode(_ generation: UInt64) -> Bool { lock.withLock { decodeGeneration == generation } }

    public var observeWork: (@Sendable (String) -> Void)? {
        get { observerLock.withLock { observer } }
        set { observerLock.withLock { observer = newValue } }
    }

    private func note(_ what: @autoclosure () -> String) {
        guard let observer = observerLock.withLock({ observer }) else { return }
        observer(what())
    }

    public func releaseCoreImageMemory(_ how: String) {
        switch how {
        case "reclaim": gpu.ciContext.reclaimResources()
        case "renew": gpu.renewContext()
        default: gpu.ciContext.clearCaches()
        }
    }

    var heldBytes: Int {
        lock.withLock {
            frameLinear.reduce(0) { $0 + $1.entry.heldBytes } + maskInputs.reduce(0) { $0 + $1.picture.byteCount }
                + refinedOverlays.reduce(0) { $0 + $1.values.count }
                + (cropSessionFilm.map { $0.texture.width * $0.texture.height * 8 } ?? 0)
        }
            + renderedImages.storedBytes + maskBytes.coverage + maskBytes.tables + maskBytes.refinements
            + gpu.presenceAnalyses.residentBytes + lensStage.keptPatchBytes
    }

    var removalStatistics: (uploads: Int, composites: Int) { lensStage.removalStatistics }
    var keptPatchLimit: Int { lensStage.maximumKeptPatchBytes }

    var maskBytes: (coverage: Int, tables: Int, refinements: Int) {
        (gpu.maskFields.residentBytes, renderersLock.withLock { renderers.values.reduce(0) { $0 + $1.localTableBytes } },
         gpu.maskRefiner.residentBytes)
    }

    public var maskFieldStatistics: MaskFieldCache.Statistics { gpu.maskFields.statistics }
    public var maskRefinerStatistics: MaskRefiner.Statistics { gpu.maskRefiner.statistics }
    public var regionCoverageFailureDescription: String? { lock.withLock { regionCoverageFailure } }

    public var frameDecodeStatistic: String {
        lock.withLock { frameLinear.map { "\($0.entry.frame.width)x\($0.entry.frame.height)\($0.entry.refined ? " refined" : "")" }.joined(separator: ", ") }
    }

    public var refinedOverlayStatistics: (made: Int, kept: Int) { lock.withLock { refinedOverlayCounts } }

    var maskFieldLimit: Int { gpu.maskFields.maximumBytes }
    var presenceAnalysisLimit: Int { gpu.presenceAnalyses.maximumBytes }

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

    private func frameEntry(_ key: String) -> LinearEntry? {
        lock.withLock {
            guard let index = frameLinear.firstIndex(where: { $0.key == key }) else { return nil }
            let item = frameLinear.remove(at: index)
            frameLinear.append(item)
            return item.entry
        }
    }

    private func peekFrameEntry(_ key: String) -> LinearEntry? {
        lock.withLock { frameLinear.first { $0.key == key }?.entry }
    }

    func frameDecode(of frame: Frame, lens: LensSettings, pixels: Int) -> LinearFrame? {
        guard let entry = peekFrameEntry(cachedKey(frame, lens: lens)), entry.fits(Self.frameDecodeSide(forPixels: pixels)) else { return nil }
        return entry.frame
    }

    private func pendingFrameDecode(_ path: String, raisingTo priority: Operation.QueuePriority) -> Operation? {
        guard let operation = frameDecodes[path], !operation.isFinished else { return nil }
        if !operation.isExecuting, operation.queuePriority.rawValue < priority.rawValue {
            operation.queuePriority = priority
        }
        return operation
    }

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

    var rendererKeys: Set<[String]> {
        renderersLock.withLock { Set(renderers.keys.map { [$0.stock.id, $0.resolvedDigest, $0.renderGraphVersion] }) }
    }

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

    static func printLimitsProbe(_ settings: DevelopSettings) -> DevelopSettings? {
        var probe = settings
        probe.grain = 0
        probe.grainSeed = 0
        probe.halation = false
        probe.halationAmount = 1
        probe.sharpen = false
        let manual = settings.manual
        if !manual.adjustments.masks.isEmpty || !manual.adjustments.lens.isDefault || manual.adjustments.geometry != .identity {
            guard let unmasked = try? ManualRenderSettings(
                adjustments: manual.adjustments.settingMasks(.empty).settingLens(.default).settingGeometry(.identity).withoutRemovals,
                referenceStops: manual.referenceStops, version: manual.version
            ) else { return nil }
            probe.manual = unmasked
        }
        return probe
    }

    static let printWhiteLight: Float = 0.18 * 65536

    static func probeLimits(renderer: FilmRenderer, settings: DevelopSettings, space: OutputSpace,
                            gpu: GPU, resize: AreaResize, context: @autoclosure () -> CIContext) throws -> PrintLimits {
        try PrintLimits(
            white: probeCodes(printWhiteLight, renderer: renderer, settings: settings, space: space, gpu: gpu, resize: resize, context: context()),
            black: probeCodes(0, renderer: renderer, settings: settings, space: space, gpu: gpu, resize: resize, context: context())
        )
    }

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

    /// The shared Core Image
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
            maskInputs.removeAll()
            refinedOverlays.removeAll()
        }
        decoder.trim()
        gpu.texturePool.trim()
        gpu.maskFields.removeAll()
        gpu.maskRefiner.removeAll()
        gpu.presenceAnalyses.removeAll()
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
            maskInputs.removeAll()
            refinedOverlays.removeAll()
            frameDecodes.removeAll()
            sheetDecodes.removeAll()
        }
        gpu.maskFields.removeAll()
        gpu.maskRefiner.removeAll()
        gpu.presenceAnalyses.removeAll()
        renderersLock.withLock { renderers.values.forEach { $0.clearToneBase() } }
        lensStage.removeKeptPatches()
    }

    private enum SheetDecode {
        case decoded(LinearEntry)
        case failed(SourceStamp?)
        case stopped
    }

    private func linearPreview(_ frame: Frame, lens: LensSettings, priority: Operation.QueuePriority, frameViewSide: Int?,
                               generation: UInt64) async -> LinearEntry? {
        guard isCurrentDecode(generation) else { return nil }
        if let entry = linear.object(forKey: cachedKey(frame, lens: lens) as NSString) { return entry }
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

    private func adjustMeasurements(_ choice: DecoderChoice, by delta: Int) {
        runningMeasurements.total += delta
        if choice == .apple { runningMeasurements.classic += delta }
        let ceiling = measurementCeiling + min(2, runningMeasurements.classic / 2)
        let width = min(ceiling, Self.concurrentDecodes + runningMeasurements.total)
        if decodeQueue.maxConcurrentOperationCount != width { decodeQueue.maxConcurrentOperationCount = width }
    }

    private func beginParallelMeasurement(_ frame: Frame, choice: DecoderChoice) -> Bool {
        guard measurementCeiling > Self.concurrentDecodes, !frame.isMerged, !MergeDocument.isDocument(frame.url),
              !decodeTurns.isDevelopRunning else { return false }
        return lock.withLock {
            guard focusedFramePath == nil, !analyses.isEmpty else { return false }
            adjustMeasurements(choice, by: 1)
            return true
        }
    }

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
            let parallel = measuring && beginParallelMeasurement(frame, choice: choice)
            defer { if parallel { lock.withLock { adjustMeasurements(choice, by: -1) } } }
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
            let snapshot: FrameHeaders.Snapshot
            if frame.isMerged {
                guard lookup.isCurrent else { return .stopped }
                snapshot = lookup
            } else if let header = FrameHeaders.shared.current(frame, matching: source) {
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
            func halted() -> Bool { stopped() || !isCurrentDecode(generation) }
            guard decodeTurns.beginPreview(stopped: halted) else { return .stopped }
            note("sheet-decode \(frame.name) +")
            let result = try? frames.decode(frame, stopped: halted) {
                try decoder.decode($0, options: options, stopped: halted)
            }
            decodeTurns.endPreview()
            note("sheet-decode \(frame.name) -")
            trimWhenIdle()
            guard let decoded = result else {
                return !stopped() && isCurrentDecode(generation) && SourceStamp.of(frame.url) == source ? .failed(source) : .stopped
            }
            lock.withLock { decodes += 1 }
            guard !stopped(), isCurrentDecode(generation) else { return .stopped }
            guard snapshot.isCurrent else {
                return (try? lensStage.correct(decoded, with: lens)).map {
                    .decoded(LinearEntry($0, requested: Self.previewLongSide, snapshot: nil))
                } ?? .stopped
            }
            if let key = diskKey(DecoderChoice.of(decoded)) { diskCache?.store(decoded, key: key) }
            return storePreview(decoded, lens: lens, of: frame, snapshot: snapshot,
                                generation: generation, stopped: stopped).map { .decoded($0) } ?? .stopped
        } ?? .stopped
    }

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
        let keeps = !(diskCache != nil && decodeTurns.isDevelopRunning)
        return lock.withLock {
            guard !stopped(), decodeGeneration == generation else { return nil }
            if keeps {
                linear.setObject(entry, forKey: keepKey(frame, madeFrom: entry) as NSString, cost: decoded.width * decoded.height * 8)
            }
            return entry
        }
    }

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

    public func renderTimes(since: CFTimeInterval) -> [(gpu: Double, whole: Double)] {
        lock.withLock { renderTimes.filter { $0.ended >= since }.map { ($0.gpu, $0.whole) } }
    }

    func displayImage(_ texture: MTLTexture, space: OutputSpace, gamut: OutputGamut, maxPixelSize: Int,
                      ownsTexture: Bool = false) throws -> CGImage {
        try Self.displayImage(texture, space: space, gamut: gamut, maxPixelSize: maxPixelSize, gpu: gpu, resize: resize,
                              context: decodeTurns.isDevelopRunning ? gpu.makeContext() : gpu.ciContext,
                              ownsTexture: ownsTexture)
    }

    static func displayImage(_ texture: MTLTexture, space: OutputSpace, gamut: OutputGamut, maxPixelSize: Int,
                             gpu: GPU, resize: AreaResize, context: @autoclosure () -> CIContext,
                             ownsTexture: Bool = false) throws -> CGImage {
        try gpu.displayImage(texture, space: space, gamut: gamut, maxPixelSize: maxPixelSize, resize: resize,
                             ownsTexture: ownsTexture, context: context())
    }
}

struct UncheckedSendable<T>: @unchecked Sendable {
    let value: T
    init(_ value: T) { self.value = value }
}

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
            // The window's own picture of the frame serves unless its geometry resampled it at that size (`OffWindowPreviews.decodeSide`),
            // and the sheet's unless a crop left it short of the pixels asked for, or a straighten resampled its smaller decode.
            let geometry = settings.geometry
            let sheetServes = geometry.isExactPixelMap
                || OffWindowPreviews.decodeSide(forPixels: request.pixels, frame: frame, geometry: geometry) <= Self.previewLongSide
            let picture = decode.flatMap { decode in
                let frameSized = [true, false].map { refined in
                    filmKey(decode, index, stock, settings, request.space, request.pixels, frameSized: true, refined: refined, decodeSide: decodeSide)
                }
                let keys = (geometry.isExactPixelMap ? frameSized : [])
                    + (sheetServes ? [filmKey(decode, index, stock, settings, request.space, request.pixels)] : [])
                return keys.lazy.compactMap(renderedImages.peekPicture).first { picture in
                    geometry.isIdentity || max(picture.image.width, picture.image.height) >= request.pixels
                }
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

extension FilmPreviews {
    public func removalInput(_ frame: Frame, lens: LensSettings, box: RemovalPatch.Box,
                             matching stamp: SourceStamp? = nil) async throws -> RemovalPipeline.Crop {
        try await withFullDecode(frame, for: .removal, matching: stamp, alone: (box, { [self] decoded in
            try RemovalPipeline.Crop(box: box, rgb: lensStage.removalInput(decoded, removals: lens.removals), decoder: decoded.decoderVersion)
        })) { [self] decoded, _ in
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
        return drawn == current || (try? drawn.encoded()) == (try? current.encoded())
    }

    /// `alone` takes a box decoded without the rest of the frame, where the decoder has the whole decode's bits for one and no whole
    /// decode is held.
    private func withFullDecode<T: Sendable>(_ frame: Frame, for use: FullDecodeUse, matching expected: SourceStamp? = nil,
                                              alone: (box: RemovalPatch.Box, process: @Sendable (DecodedBox) throws -> T)? = nil,
                                              process: @escaping @Sendable (LinearFrame, FrameHeaders.Snapshot) throws -> T) async throws -> T {
        try Task.checkCancellation()
        let operation = use.rawValue
        let generation = lock.withLock { decodeGeneration }
        let path = frame.url.path
        let held: LinearEntry? = lock.withLock { frameLinear.last(where: { $0.key.hasPrefix(path + "|") })?.entry }.flatMap { entry in
            guard let input = entry.input, input.lens == nil, LensStage.isFullSize(input),
                  let stamp = entry.source, stamp == SourceStamp.of(frame.url) else { return nil }
            return entry
        }
        let queue = held == nil ? decodeQueue : renderQueue
        let made: Result<T, any Error>? = await QueuedWork.runStoppable(on: queue, priority: .high) { [self] stopped in
            func halted() -> Bool { stopped() || !isCurrentDecode(generation) }
            guard !halted() else { return nil }
            guard let snapshot = FrameHeaders.shared.current(frame, matching: held?.source) else {
                return .failure(use == .removal ? RemovalError.invalid("the raw cannot be read") : SourceDigests.Failure.unreadable(frame.name))
            }
            if use == .removal, !Self.removalMatches(frame, expected: expected, snapshot: snapshot) {
                return .failure(RemovalError.invalid("the raw changed while it was read"))
            }
            let processed: () throws -> T
            if let input = held?.input {
                processed = { try process(input, snapshot) }
            } else {
                note("\(operation)-turn \(frame.name) +")
                guard decodeTurns.beginPreview(stopped: halted) else {
                    note("\(operation)-turn \(frame.name) -")
                    return nil
                }
                note("\(operation)-turn \(frame.name) -")
                note("\(operation)-decode \(frame.name) +")
                var options = DecodeOptions()
                options.tileSize = RollDeveloper.decodeTile
                options.learnedTileSize = lock.withLock { _learnedDecodeTile }
                options.lensCorrection = false
                let isMerged = snapshot.frame.isMerged || MergeDocument.isDocument(snapshot.frame.url)
                let result = Result { () throws -> (tile: Int?, processed: () throws -> T) in
                    if let alone, !isMerged, let box = try decoder.decode(snapshot.frame.url, options: options, box: alone.box, stopped: halted) {
                        return (box.pins.tileSize, { try alone.process(box) })
                    }
                    let whole = try frames.decode(snapshot.frame, with: decoder, options: options, stopped: halted)
                    return (whole.pins?.tileSize, { try process(whole, snapshot) })
                }
                decodeTurns.endPreview()
                note("\(operation)-decode \(frame.name) -")
                trimWhenIdle()
                guard !halted() else { return nil }
                switch result {
                case .failure(let error): return .failure(error)
                case .success(let made):
                    if use == .removal { lock.withLock { _lastRemovalInputTile = made.tile } }
                    processed = made.processed
                }
            }
            guard !halted() else { return nil }
            note("\(operation) \(frame.name) +")
            decodeTurns.beginRender()
            let result = Result { try processed() }
            decodeTurns.endRender()
            note("\(operation) \(frame.name) -")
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

    /// `ahead` is for a picture made before anyone needs it: the ask that comes later uses it if it is what the ask would make.
    public func maskInputPicture(_ frame: Frame, lens: LensSettings, priority: Operation.QueuePriority = .high,
                                 ahead: Bool = false) async -> MaskInputPicture? {
        guard let request = maskInputRequest(frame) else { return nil }
        return await maskInputPicture(request, lens: lens, priority: priority, ahead: ahead)
    }

    func maskInputPicture(_ request: MaskInputRequest, lens: LensSettings, priority: Operation.QueuePriority = .high,
                          ahead: Bool = false) async -> MaskInputPicture? {
        guard !Task.isCancelled, isCurrent(request), request.snapshot.isCurrent else { return nil }
        let key = cachedKey(request.snapshot.frame, lens: lens, source: request.snapshot.source)
        let held = peekFrameEntry(key).flatMap { entry in
            MaskInputPicture.canBeMade(fromDecodeLongSide: entry.longSide, scale: entry.frame.scale)
                && entry.snapshot?.hasSameSource(as: request.snapshot) == true ? entry : nil
        }
        if let kept = keptMaskInput(key, request, decode: held?.id, ahead: ahead) { return kept }
        let work = "\(request.generation)|\(held?.id.uuidString ?? "own")|\(self.key(request.snapshot, lens: lens))"
        let made = await maskInputWork.value(for: work) { [self] in
            await makeMaskInputPicture(request, lens: lens, from: held, priority: priority)
        }
        // It was right when it was made, and this one may have waited since.
        guard !Task.isCancelled, let made, made.snapshot.hasSameSource(as: request.snapshot), made.snapshot.isCurrent else { return nil }
        return ahead ? made.picture : askedMaskInput(made, generation: request.generation)
    }

    /// Everything here is made from files that were read before; the request has just looked at what they are now.
    private func keptMaskInput(_ key: String, _ request: MaskInputRequest, decode: UUID?, ahead: Bool) -> MaskInputPicture? {
        lock.withLock {
            guard decodeGeneration == request.generation, let index = maskInputs.firstIndex(where: {
                $0.key == key && ($0.isAsked || $0.decode == decode) && $0.snapshot.hasSameSource(as: request.snapshot)
            }) else { return nil }
            let found = maskInputs.remove(at: index)
            maskInputs.append(found)
            if !ahead { askedLast() }
            return found.picture
        }
    }

    /// The frame's picture from now on. One made ahead from another decode may have taken its place since it was made, and gives way;
    /// one asked for before it does not.
    private func askedMaskInput(_ made: KeptMaskInput, generation: UInt64) -> MaskInputPicture? {
        lock.withLock {
            guard !Task.isCancelled, decodeGeneration == generation else { return nil }
            let asked = maskInputs.first { $0.key == made.key && $0.isAsked && $0.snapshot.hasSameSource(as: made.snapshot) } ?? made
            maskInputs.removeAll { $0.key == asked.key }
            maskInputs.append(asked)
            askedLast()
            trimMaskInputs()
            return asked.picture
        }
    }

    private func askedLast() {
        for index in maskInputs.indices { maskInputs[index].isAsked = index == maskInputs.count - 1 }
    }

    private func trimMaskInputs() {
        while maskInputs.count > Self.maskInputsKept, let first = maskInputs.firstIndex(where: { !$0.isAsked }) { maskInputs.remove(at: first) }
    }

    private func makeMaskInputPicture(_ request: MaskInputRequest, lens: LensSettings, from held: LinearEntry?,
                                      priority: Operation.QueuePriority) async -> KeptMaskInput? {
        let snapshot = request.snapshot, generation = request.generation
        let frame = snapshot.frame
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
                let made = KeptMaskInput(key: keepKey(frame, madeFrom: entry), picture: picture, decode: held?.id, snapshot: snapshot)
                maskInputs.removeAll { $0.key == made.key && !($0.isAsked && $0.snapshot.hasSameSource(as: snapshot)) }
                guard !maskInputs.contains(where: { $0.key == made.key }) else { return made }
                maskInputs.append(made)
                trimMaskInputs()
                return made
            }
        }
    }
}

public struct PrintLimits: Sendable, Equatable {
    public var white: SIMD3<UInt8>
    public var black: SIMD3<UInt8>

    public init(white: SIMD3<UInt8>, black: SIMD3<UInt8>) {
        self.white = white
        self.black = black
    }

    public static let display = PrintLimits(white: SIMD3(repeating: 255), black: .zero)
}

private struct PrintLimitsKey: Hashable {
    var stockID: String
    var stockDigest: String
    var settings: DevelopSettings
    var space: OutputSpace
}

extension FilmPreviews {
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

    public static func maskFrame(of frame: Frame, pictureWidth: Int, pictureHeight: Int, decoderVersion: String,
                                 lensCorrection: Bool, geometry: LensGeometry?) throws -> MaskFrame {
        try MaskFrame(orientation: Int(frame.info.orientation.rawValue), width: pictureWidth, height: pictureHeight,
                      decoder: DecoderChoice.of(decoderVersion: decoderVersion), lensCorrection: lensCorrection, geometry: geometry)
    }

    public func brushStrokeSession(frame: Frame, lens: LensSettings, picture: MaskSpace, mask: Mask, component: Int, settings: BrushSettings,
                                   constraint: StrokeSampler.Constraint) throws -> BrushStrokeSession {
        var refinement: MaskRefinementSession?
        if BrushStrokeSession.needsRefinement(mask: mask, settings: settings), let entry = peekFrameEntry(cachedKey(frame, lens: lens)), entry.source != nil {
            refinement = gpu.maskRefiner.session(for: entry.frame, picture: picture, seeds: maskSeeds)
        }
        return try BrushStrokeSession(gpu: gpu, picture: picture, mask: mask, component: component, settings: settings,
                                      constraint: constraint, refinement: refinement)
    }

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

    static func sampled(_ field: MTLTexture, width: Int, height: Int) -> [UInt8] {
        let fw = field.width, fh = field.height
        var halves = [Float16](repeating: 0, count: fw * fh)
        halves.withUnsafeMutableBytes {
            field.getBytes($0.baseAddress!, bytesPerRow: fw * 2, from: MTLRegionMake2D(0, 0, fw, fh), mipmapLevel: 0)
        }
        var out = [UInt8](repeating: 0, count: width * height)
        halves.withUnsafeBufferPointer { plane in
            for y in 0..<height {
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

struct RefinedOverlayKey: Hashable {
    var guide: MaskGuideID
    var raster: RasterID
    var kind: SmartKind
    var feather: Float
    var edge: SmartEdge
    var width: Int
    var height: Int
}

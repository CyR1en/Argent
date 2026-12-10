import ArgentCore
import CoreGraphics
import Foundation
import os

/// Develops a roll to files: each frame's raw at full size through the stock and settings its
/// recipe names, resized and encoded, with the recipe written back beside the raw.
///
/// Each frame is decoded by the decoder `DecoderChoices` gives it, RAW 9 for the a7 IV's Bayer modes
/// and RAW 8 for the rest (docs/decoder.md, section 18; the in-house decoder on M8's route), and a
/// frame developed by another decoder is developed again.
///
/// Memory decides the shape (docs/M2-shell.md sections 5 and 10). Apple's decoder keeps working
/// surfaces in its Core Image context, so each decode gets a context of its own and renders in
/// tiles: RAW 8 in 768-pixel tiles, 212 MB of surfaces beside its frame, RAW 9 in 1024-pixel tiles,
/// 630 MB beside it. Two frames decode at once, one of them at
/// most in-house; the film passes and the picture run one frame at a time, the print written over
/// the decode's own texture, and hand the frame back before the encode, which overlaps the next
/// decodes; two finished pictures wait at most at 8 bits, one at 16. A frame starts only when its
/// format's plan has room for another in flight and the app's footprint has room for its decode under
/// the target, 2 GB or an eighth of the memory, less what the app holds beyond the idle sheet's floor
/// (`DevelopBudget`, `MemoryGate`), and while none of the previews' decodes waits or runs
/// (`DecodeTurns`); a frame with masks is weighed with their coverage, which goes with its render (`DevelopBudget.maskCost`).
/// That kept the running app with its
/// sheet under 1.9 GB for every format, at 3.1 frames a second for a mixed roll to JPEG and 10.2 for
/// lossless L frames (measured on the M4). A develop stops at frame boundaries: frames already
/// decoding finish, the rest are left for the next develop, which skips every frame whose file is
/// there from the same recipe and the same raw, byte for byte (`checkingSource`).
public final class RollDeveloper: @unchecked Sendable {
    private static let log = Logger(subsystem: "camera.argent.Argent", category: "develop")
    public static let lanes = 2
    /// How many frames decode and render at once, `lanes` unless a measurement says otherwise.
    public let laneCount: Int
    /// Finished pictures waiting for their encode, at 8 and at 16 bits a channel.
    public let picturesInFlight: (eight: Int, sixteen: Int)
    /// The decode's tile size; see `DecodeOptions.tileSize`. 768 pixels: Apple's decode holds 212 MB of
    /// surfaces beside its frame, against 387 at 1024, for 19 to 21 percent more time (measured,
    /// docs/M2-shell.md section 10), so two decodes at once fit beside the sheet under 2 GB.
    public static let decodeTile: Int? = 768
    /// RAW 9's default-target tile size: 1024 pixels, used when a develop's memory target is under
    /// 3000 MiB; develops at 3000 MiB and above use 2048 (`DevelopBudget.learnedDecodeTile(forMemoryTarget:)`).
    /// Over 60 lossless L frames at the 2000 MiB default on the M5 Pro (2026-11-22), 2048-pixel tiles
    /// lost 5 to 10 percent on HEIC and 16-bit TIFF against 1024, while at 3000 and 4000 MiB 2048 raised
    /// throughput across all three formats. A frame RAW 9 fails on decodes with RAW 8 in RAW 8's tiles
    /// (`DecodeOptions.learnedTileSize`), weighed still as RAW 9's.
    public static let learnedDecodeTile: Int? = 1024
    /// In-house decodes at once among the lanes, so the second lane decodes an Apple frame or waits.
    /// Two at once share the GPU and gained nothing (11.6 to 11.8 frames a second on a roll of
    /// lossless L frames against 12.0 to 12.3 one at a time), and one at a time peaked 0.05 to 0.1 GB
    /// lower (measured, docs/decoder.md, section 14).
    public static let inHouseDecodesAtOnce: Int? = 1
    public let decodeTile: Int?
    /// Explicit RAW 9 tile override given at init (`.some(nil)` for decodes rendered whole), or `nil`
    /// to follow each develop's memory target (`DevelopBudget.learnedDecodeTile(forMemoryTarget:)`).
    private let explicitLearnedDecodeTile: Int??
    /// RAW 9's tile size for this developer's default `memoryTarget`, or the explicit override given at init.
    public var learnedDecodeTile: Int? { learnedDecodeTile(forMemoryTarget: memoryTarget) }

    /// One frame to develop, with the recipe it is developed from.
    public struct Job: Sendable {
        public var frame: Frame
        public var recipe: Recipe
        /// The version of the raw the recipe's measurement was made from, when the caller measured
        /// it; a raw no longer at that version fails rather than print from another raw's measurement.
        public var measuredFrom: SourceStamp?
        /// The version of the raw its frame header was read from, when the caller captured it.
        /// Checked even without a measurement, so another raw cannot inherit its grain seed or header.
        public var frameSource: SourceStamp?
        /// The revision of the roll's settled Auto decision the recipe's aim is from, recorded in the
        /// receipt and compared by the next develop (`Recipe.lastDevelopMatches`).
        public var autoRevision: String?
        /// A merged frame's included members at the versions its check read them whole (`checkingSource`), by their files;
        /// its decode merges only these.
        var verifiedMembers: [URL: SourceStamp] = [:]

        public init(frame: Frame, recipe: Recipe, measuredFrom: SourceStamp? = nil, frameSource: SourceStamp? = nil,
                    autoRevision: String? = nil) {
            self.frame = frame
            self.recipe = recipe
            self.measuredFrom = measuredFrom
            self.frameSource = frameSource
            self.autoRevision = autoRevision
        }
    }

    /// Raws read whole at once to check them before a develop: their reads, not their hashing,
    /// are the cost, and a card reads no faster for more.
    public static let checkLanes = 3
    /// The raws' SHA-256, shared with the recipes and the sheet's disk cache.
    public let digests: SourceDigests
    /// Called as each frame's raw begins its check, for tests.
    var observeCheck: (@Sendable (Int) -> Void)?

    public enum Outcome: Sendable, Equatable {
        /// Written, with its recipe.
        case developed(URL)
        /// Its file was already there from the same recipe and settings.
        case alreadyDeveloped(URL)
        case failed(String)
        /// Not started before the develop was stopped.
        case stopped

        public var file: URL? {
            switch self {
            case .developed(let url), .alreadyDeveloped(let url): return url
            case .failed, .stopped: return nil
            }
        }
    }

    /// The app and version recorded in each file and recipe, for example "Argent 0.1.0".
    public let software: String
    public let library: URL
    public let recipeWriter: RecipeWriter
    private let gpu: GPU
    private let decoder: ChosenDecoder
    /// Every frame's decode: a raw's as `decoder` gives it, a merged frame's members each so decoded and merged.
    private let frames: FrameDecoder
    /// Which decoder each file goes to, shared with the sheet's previews.
    public let decoderChoices: DecoderChoices
    private let encoder: ImageEncoder
    private let lensStage: LensStage
    private let geometryStage: GeometryStage
    /// The grain strips the film passes print structural grain from (`FilmGrainStrips`), used under `renderLock`: the lanes render
    /// one frame at a time, so one set serves them all. It keeps the last frame's strips for the next, which a pool that keeps nothing
    /// idle could not, never more than that frame's plan (`DevelopBudget.filmLookWorking`), 18.2 MB at 33 MP, and lets them go with
    /// `trim()`, once a develop is over.
    private let grainStrips: FilmGrainStrips
    /// Where the lens stage reads a frame's removals' patches: the library's store behind its cache (`PatchStore.source`), kept
    /// here by its own type so `trim` can empty it. It holds nothing until a frame with a removal develops.
    private let patches: PatchStore.Cache
    private let stocks: [String: (stock: Stock, digest: String)]
    /// Released revisions of the stocks, for a recipe that names a digest the installed stock no longer has.
    public let archive: StockArchive
    /// Under `archivedLock`: the archived revisions looked up so far by `(id, digest)`, a miss included, so a roll of
    /// frames on one old revision reads it from disk once.
    private var archived: [StockRevision: Stock?] = [:]
    private let archivedLock = NSLock()
    /// Each stock's film passes, made the first time a develop uses the stock: each holds its two
    /// LUTs on the GPU, 12 MB, so a develop of one stock does not carry the five others'. Kept by the stock's id, the
    /// digest of the look it resolves to and the render graph, never by its id alone: an archived revision, or a process
    /// or print medium of the same stock, is other tables.
    private var renderers: [RendererKey: FilmRenderer] = [:]
    private var rendererOrder: [RendererKey] = []
    private static let maxCachedRenderers = 12
    private let renderersLock = NSLock()

    private struct StockRevision: Hashable {
        let id: String
        let digest: String
    }

    struct RendererKey: Hashable {
        let stockID: String
        let resolvedDigest: String
        let renderGraphVersion: String
    }
    /// The default footprint a develop keeps the app under when `develop(...)` is not given one; see `DevelopBudget`.
    public let memoryTarget: Int
    /// The turns its frames take with the previews' decodes, the previews' own (`DecodeTurns`).
    private let decodeTurns: DecodeTurns
    private let laneQueue = OperationQueue()
    private let encodeQueue = OperationQueue()
    /// A frame's stages as they begin and end, by its index in the develop, for measuring memory.
    public enum Stage: String, Sendable { case admit, decode, waitPicture, render, encode }
    public var observeStage: (@Sendable (Int, Stage, Bool) -> Void)?
    private let reportLock = NSLock()
    /// Under `reportLock`: the last develop's frames let in, its floor, its budget, its RAW 9 tile,
    /// its gate's ceiling and the last frame's weighed decode cost.
    private var _lastAdmissions: (admitted: Int, waited: Int, alone: Int)?
    private var _lastFloor: (floor: Int?, readAfter: TimeInterval?, quiet: Bool, largestExcess: Int)?
    private var _lastMemoryTarget: Int?
    private var _lastLearnedDecodeTile: Int??
    private var _lastGateCeiling: Int?
    private var _lastWeighedDecodeCost: Int?
    /// The last develop's frames let in, and how many waited first, for measuring.
    var lastAdmissions: (admitted: Int, waited: Int, alone: Int)? { reportLock.withLock { _lastAdmissions } }
    /// The last develop's floor, when it was read and the largest excess, for measuring.
    var lastFloor: (floor: Int?, readAfter: TimeInterval?, quiet: Bool, largestExcess: Int)? { reportLock.withLock { _lastFloor } }
    /// The memory target the last develop ran with, in bytes; `nil` before any develop starts.
    public var lastMemoryTarget: Int? { reportLock.withLock { _lastMemoryTarget } }
    /// RAW 9's decode tile size the last develop ran with (`nil` for whole decodes or before any develop starts).
    public var lastLearnedDecodeTile: Int? { reportLock.withLock { _lastLearnedDecodeTile ?? nil } }
    /// The ceiling the last develop's memory gate enforced, in bytes, for tests.
    var lastGateCeiling: Int? { reportLock.withLock { _lastGateCeiling } }
    /// The decode cost the last develop weighed a frame at before admitting it to the gate, in bytes, for tests.
    var lastWeighedDecodeCost: Int? { reportLock.withLock { _lastWeighedDecodeCost } }
    /// The film passes and the picture, one frame at a time.
    private let renderLock = NSLock()

    public init(stocks: [Stock], software: String, library: URL = RecipeStore.defaultLibrary, digests: SourceDigests = .shared,
                lanes: Int = RollDeveloper.lanes, picturesInFlight: (eight: Int, sixteen: Int) = (2, 1),
                maxIdlePoolBytes: Int = 0, decodeTile: Int? = RollDeveloper.decodeTile,
                learnedDecodeTile: Int?? = nil,
                decoderChoices: DecoderChoices = DecoderChoices(),
                inHouseDecodesAtOnce: Int? = RollDeveloper.inHouseDecodesAtOnce,
                memoryTarget: Int = DevelopBudget.target(), recipeWriter: RecipeWriter = .shared,
                decodeTurns: DecodeTurns = DecodeTurns(), archive: StockArchive? = nil) throws {
        self.software = software
        self.memoryTarget = memoryTarget
        self.decodeTurns = decodeTurns
        self.library = library
        self.recipeWriter = recipeWriter
        self.digests = digests
        laneCount = lanes
        self.picturesInFlight = picturesInFlight
        self.decodeTile = decodeTile
        self.explicitLearnedDecodeTile = learnedDecodeTile
        self.decoderChoices = decoderChoices
        // Its own GPU context, apart from the sheet's. Its pool keeps no texture between frames by
        // default: a frame-sized texture kept idle peaked 0.06 to 0.1 GB higher than one let go and made
        // again, for 6 percent of the speed of a roll of lossless L frames (docs/M2-shell.md section 10).
        let gpu = try GPU(maxIdlePoolBytes: maxIdlePoolBytes)
        // And it keeps no masks' coverage between frames: a frame's array, 21 to 85 MB on a 3:2 frame, goes with its render, so it is
        // never held beside the next frame's decode, where a develop peaks. Another frame's masks rarely share a field, and a bake
        // takes a millisecond or two (`DevelopBudget.maskCost`).
        gpu.maskFields.maximumBytes = 0
        // Nor smart masks' refinements: a frame's coefficients, 2 to 6 MB a seed, are built on its own decode and are another frame's
        // never (`DevelopBudget.maskCost` counts them while they live).
        gpu.maskRefiner.maximumBytes = 0
        // Nor Presence's analyses: a frame's is made from its own decode and is another frame's never
        // (`DevelopBudget.presenceCost` counts it while it lives).
        gpu.presenceAnalyses.maximumBytes = 0
        self.gpu = gpu
        decoder = ChosenDecoder(gpu: gpu, choices: decoderChoices, contextPerDecode: true, inHouseAtOnce: inHouseDecodesAtOnce)
        frames = FrameDecoder(gpu: gpu, digests: digests)
        encoder = try ImageEncoder(gpu: gpu)
        // Compiled here, on one thread: the shader library compiles lazily and is not thread-safe.
        _ = try gpu.shaderLibrary()
        // And the strip grain's kernels started here, in the background, so the first frame's render waits for what is left of a
        // compile that ran beside its source check and decode, and no frame prints its grain the slower per-tile way for want of it.
        grainStrips = FilmGrainStrips(gpu: gpu)
        // The patches come from the library the seeds are in, so a test's develop reads its own.
        patches = PatchStore.Cache(PatchStore(library: library))
        lensStage = try LensStage(gpu: gpu, patches: patches)
        geometryStage = try GeometryStage(gpu: gpu)
        // Each stock's tables hashed at once, on this thread and others, rather than one stock after another.
        let digests = Slots<String>(Array(repeating: "", count: stocks.count))
        DispatchQueue.concurrentPerform(iterations: stocks.count) { digests.set($0, stocks[$0].digest) }
        self.stocks = Dictionary(zip(stocks, digests.all).map { ($0.0.id, ($0.0, $0.1)) }, uniquingKeysWith: { first, _ in first })
        // Without one given, the archive beside the bundled stocks' own folder.
        self.archive = archive ?? StockArchive.inferred(from: stocks)
        laneQueue.maxConcurrentOperationCount = lanes
        laneQueue.qualityOfService = .userInitiated
        laneQueue.name = "Argent develop: decode and render"
        encodeQueue.maxConcurrentOperationCount = ProcessInfo.processInfo.activeProcessorCount
        encodeQueue.qualityOfService = .userInitiated
        encodeQueue.name = "Argent develop: encode"
    }

    /// The digest a recipe records for the stock with `id`, if it is installed.
    public func digest(ofStock id: String) -> String? { stocks[id]?.digest }

    /// Why a recipe's stock cannot be developed, worded for the frame's failure.
    enum StockResolution: Error, Equatable {
        case notInstalled
        /// The installed stock has another digest and no archive root holds the one the recipe names; `hasArchive` when
        /// there was an archive to look in.
        case changed(hasArchive: Bool)
    }

    /// The stock with `id` at the revision whose digest is `digest`: the installed stock when it is that revision, else
    /// the archived one (`StockArchive`).
    func stock(id: String, digest: String) -> Result<Stock, StockResolution> {
        if let installed = stocks[id], installed.digest == digest { return .success(installed.stock) }
        let key = StockRevision(id: id, digest: digest)
        let found: Stock? = archivedLock.withLock {
            if let cached = archived[key] { return cached }
            let loaded = archive.revision(id: id, digest: digest)
            archived[key] = loaded
            return loaded
        }
        if let found { return .success(found) }
        return .failure(stocks[id] == nil ? .notInstalled : .changed(hasArchive: !archive.roots.isEmpty))
    }

    /// The stock with `id` at the revision whose digest is `digest`, resolved from the installed stocks or archive, or `nil`.
    public func archivedStock(id: String, digest: String) -> Stock? {
        if case .success(let found) = stock(id: id, digest: digest) { return found }
        return nil
    }

    /// The film passes for `stock` resolved by `settings` (its process and print medium), made on first use and kept by
    /// `(id, resolved digest, render graph)` up to `maxCachedRenderers`.
    /// `knownDigest` is `stock`'s own digest where the caller has it (a develop has the recipe's, which found the stock), so a frame
    /// on the stock as it is installed does not hash its tables again.
    func renderer(for stock: Stock, settings: DevelopSettings, knownDigest: String? = nil) throws -> FilmRenderer {
        let resolved = try stock.resolved(processID: settings.processID, printMediumID: settings.printMediumID)
        let choosesVariant = settings.processID != nil || settings.printMediumID != nil
        let resolvedDigest = choosesVariant ? resolved.digest : knownDigest ?? resolved.digest
        let key = RendererKey(stockID: stock.id, resolvedDigest: resolvedDigest, renderGraphVersion: RenderGraph.version)
        return try renderersLock.withLock {
            if let made = renderers[key] {
                if let index = rendererOrder.firstIndex(of: key) {
                    rendererOrder.remove(at: index)
                    rendererOrder.append(key)
                }
                return made
            }
            let made = try FilmRenderer(gpu: gpu, stock: resolved)
            if renderers.count >= Self.maxCachedRenderers, !rendererOrder.isEmpty {
                let evicted = rendererOrder.removeFirst()
                renderers.removeValue(forKey: evicted)
            }
            renderers[key] = made
            rendererOrder.append(key)
            return made
        }
    }

    /// The renderers made so far, by key, for tests.
    var rendererKeys: Set<RendererKey> { renderersLock.withLock { Set(renderers.keys) } }

    /// The pixels of the raw at `url` as its header gives them, or a full-frame a7 IV's when it
    /// cannot be read, the largest the app opens. A merged frame's are its base's (`Frame.baseURL`).
    static func pixelSize(of url: URL) -> (width: Int, height: Int) {
        guard let layout = try? ARWLayout.read(from: url), layout.cropSize.width > 0, layout.cropSize.height > 0
        else { return (7008, 4672) }
        return (layout.cropSize.width, layout.cropSize.height)
    }

    /// The last develop's memory gate: the floor it read, when and whether the previews were quiet,
    /// the largest excess it weighed a frame against, and the frames it let in and how many waited,
    /// for the drive hook's memory measurements.
    public var lastGateReport: String? {
        let (floor, admissions) = reportLock.withLock { (_lastFloor, _lastAdmissions) }
        guard let floor, let admissions else { return nil }
        let read = floor.readAfter.map { String(format: "%.3f s", $0) } ?? "never"
        return "gate floor \(floor.floor.map { "\($0 >> 20) MB" } ?? "none") read after \(read)"
            + (floor.quiet ? " quiet" : " not quiet") + ", largest excess \(floor.largestExcess >> 20) MB,"
            + " admitted \(admissions.admitted), waited \(admissions.waited), alone \(admissions.alone)"
    }

    /// The bytes of grain strips the developer holds now, as the GPU allocated them, for tests and measurements.
    var grainStripBytes: Int { grainStrips.heldBytes }
    /// Whether the last frame rendered printed its grain from strips, for tests.
    var lastRenderTookGrainStrips: Bool { grainStrips.lastRenderTookStrips }

    /// What the developer holds between develops, for the drive hook's memory measurements.
    public var heldReport: String {
        "developer pool idle \(gpu.texturePool.idleByteCount >> 20) MB, grain strips \(grainStrips.heldBytes >> 20) MB,"
            + " in-house kept \(decoder.inHouseKeptBytes >> 20) MB,"
            + " film passes \(renderersLock.withLock { renderers.count }), mask fields \(gpu.maskFields.residentBytes >> 20) MB"
            + " (\(gpu.maskFields.statistics.allocations) made), patches \(patches.residentBytes >> 20) MB"
    }

    /// Frees the full-size textures, cached film renderers, grain strips, the decoders' buffers and the removals' patches kept for reuse, once a
    /// develop is over.
    public func trim() {
        gpu.texturePool.trim()
        grainStrips.release()
        renderersLock.withLock {
            renderers.removeAll()
            rendererOrder.removeAll()
        }
        decoder.trim()
        patches.trim()
    }

    /// The file each job develops to in `destination`: its newest recorded name there in this
    /// format, or its raw's name with the format's extension. Recorded names are reserved first,
    /// even where their file is missing, so another frame cannot take them. A stamped output
    /// replaced since its receipt is unrelated too. A new name already taken by another frame
    /// or an unrelated file gets a number, "DSC00601 2.jpg".
    public static func files(for jobs: [Job], in destination: URL, output: OutputSettings) -> [URL] {
        files(for: jobs.map { ($0.frame, $0.recipe.develops) }, in: destination, output: output)
    }

    /// The existing files the selected output names may replace, with the version of each at review.
    public static func existingOutputs(for frames: [Frame], recipes: [URL: Recipe], in destination: URL,
                                       output: OutputSettings, library: URL) -> [URL: SourceStamp] {
        let jobs = frames.map { frame in
            let saved = RecipeStore.checked(for: frame, library: library, check: .knownOnly)?.recipe
            guard let recipe = recipes[frame.url], !recipe.develops.isEmpty else {
                return (frame, saved?.develops ?? [])
            }
            guard let saved, recipe.raw.sha256 == saved.raw.sha256 else { return (frame, recipe.develops) }
            return (frame, RecipeWriter.mergedDevelops(recipe.develops, saved.develops))
        }
        return Dictionary(uniqueKeysWithValues: files(for: jobs, in: destination, output: output).compactMap { file in
            SourceStamp.of(file).map { (file, $0) }
        })
    }

    private static func files(for jobs: [(frame: Frame, develops: [Recipe.Develop])], in destination: URL,
                              output: OutputSettings) -> [URL] {
        let ext = output.encoding.fileExtension
        let suffix = output.size.fileSuffix
        var taken = Set<String>()
        let folder = destination.canonicalPath
        let recorded: [URL?] = jobs.map { job in
            for develop in latestOutputs(of: job.frame, in: job.develops)
            where develop.output.format == output.format && develop.output.size.fileSuffix == suffix {
                let file = URL(fileURLWithPath: develop.file)
                guard file.deletingLastPathComponent().canonicalPath == folder,
                      file.pathExtension.lowercased() == ext, isNamed(file, after: job.frame, suffix: suffix),
                      canReuseOutput(develop),
                      taken.insert(file.lastPathComponent.lowercased()).inserted else { continue }
                return destination.appendingPathComponent(file.lastPathComponent)
            }
            return nil
        }
        return zip(jobs, recorded).map { job, recorded in
            if let recorded { return recorded }
            let own = Set(latestOutputs(of: job.frame, in: job.develops)
                .filter { $0.output.size.fileSuffix == suffix && canReuseOutput($0) }.map(\.file.canonicalPath))
            let baseName = job.frame.name + suffix
            var number = 1
            while true {
                let name = number == 1 ? baseName : "\(baseName) \(number)"
                let url = destination.appendingPathComponent(name).appendingPathExtension(ext)
                let free = !FileManager.default.fileExists(atPath: url.path) || own.contains(url.canonicalPath)
                if free, taken.insert(url.lastPathComponent.lowercased()).inserted { return url }
                number += 1
            }
        }
    }

    /// Whether `file` has a name a develop of `frame` gives: the frame's, numbered or not, but not a
    /// raw's beside it, as a twin "DSC1 2" is. A receipt of another name is another raw's, as one a
    /// build before 2026-10-22 merged into a twin's record is.
    private static func isNamed(_ file: URL, after frame: Frame, suffix: String = "") -> Bool {
        let stem = file.deletingPathExtension().lastPathComponent
        let baseName = frame.name + suffix
        if stem == baseName { return true }
        guard stem.hasPrefix(baseName + " "), let number = Int(stem.dropFirst(baseName.count + 1)), number > 1 else { return false }
        let raw = frame.url.deletingLastPathComponent().appendingPathComponent(stem).appendingPathExtension(frame.url.pathExtension)
        return !FileManager.default.fileExists(atPath: raw.path)
    }

    private static func latestOutputs(of frame: Frame, in develops: [Recipe.Develop]) -> [Recipe.Develop] {
        var seen = Set<String>()
        return develops.reversed().filter { $0.belongs(to: frame) && seen.insert($0.file.canonicalPath).inserted }
    }

    private static func canReuseOutput(_ develop: Recipe.Develop) -> Bool {
        let file = URL(fileURLWithPath: develop.file)
        guard FileManager.default.fileExists(atPath: file.path), let recorded = develop.outputSource else { return true }
        return SourceStamp.of(file).map(recorded.isSameVersion(atSamePathAs:)) == true
    }

    /// The output `job` develops with: `output` with the frame's own grain and halation (`FrameControls.grain`, `.halation`),
    /// which its render has, in place of the roll's, and halation at the stock's own (`OutputSettings.defaultHalation`) where
    /// the frame's stock has none (`render.halation != "on"`). Its receipt records that, and the next develop compares it, so a
    /// change to the roll's grain or halation does not make again a frame whose own it does not reach, nor one on a stock
    /// without halation.
    static func output(_ output: OutputSettings, for job: Job) -> OutputSettings {
        var own = output
        if let grain = job.recipe.frame.grain { own.grain = grain }
        if job.recipe.render.halation == "on" {
            if let halation = job.recipe.frame.halation { own.halation = halation }
        } else {
            own.halation = OutputSettings.defaultHalation
        }
        return own
    }

    /// RAW 9's decode tile size for a develop running with `target` bytes: the explicit override given
    /// at init when one was passed, otherwise `DevelopBudget.learnedDecodeTile(forMemoryTarget:)`.
    func learnedDecodeTile(forMemoryTarget target: Int) -> Int? {
        if let explicitLearnedDecodeTile { return explicitLearnedDecodeTile }
        return DevelopBudget.learnedDecodeTile(forMemoryTarget: target)
    }

    /// Develops `jobs` into `destination` in order and returns what came of each, calling
    /// `progress` as each frame finishes. `memoryTarget`, when given, sets the budget for this
    /// develop in place of the developer's default. Cancelling the task stops the develop at frame
    /// boundaries. When given, `approvedReplacements` limits replacement to the listed file versions.
    public func develop(_ jobs: [Job], to destination: URL, output: OutputSettings,
                        memoryTarget: Int? = nil,
                        progress: @escaping @Sendable (Int, Outcome) -> Void = { _, _ in },
                        receiptFailed: (@Sendable (Int, URL) -> Void)? = nil,
                        remembersDestination: Bool = true,
                        approvedReplacements: [URL: SourceStamp]? = nil) async -> [Outcome] {
        let target = memoryTarget ?? self.memoryTarget
        let learnedTile = learnedDecodeTile(forMemoryTarget: target)
        reportLock.withLock {
            _lastMemoryTarget = target
            _lastLearnedDecodeTile = .some(learnedTile)
            _lastGateCeiling = nil
            _lastWeighedDecodeCost = nil
            _lastAdmissions = nil
            _lastFloor = nil
        }
        do {
            try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        } catch {
            return jobs.map { _ in .failed("Could not create \(destination.path): \(error.localizedDescription)") }
        }
        // A folder the sandbox does not let the app write fails every frame at its encode;
        // say so before decoding any of them.
        guard FileManager.default.isWritableFile(atPath: destination.path) else {
            return jobs.map { _ in .failed("Cannot write to \(destination.path)") }
        }
        // A develop record is the raw's only while the raw is the file it was made from: checked
        // before the names, so the develop of a raw since replaced is neither skipped nor written over.
        var checks = await checkingSources(jobs)
        if Task.isCancelled {
            return checks.map { if case .failed(let reason) = $0 { .failed(reason) } else { .stopped } }
        }
        // A future or conflicting saved recipe is a read error, never an absent record that
        // an export may silently overwrite. Jobs keep their immutable captured settings.
        for index in checks.indices {
            if Task.isCancelled { break }
            guard case .ready(var job, let source) = checks[index] else { continue }
            do {
                let latest = try await recipeWriter.load(for: job.frame, library: library)
                // A job captured before an earlier develop's receipts were saved, as a second develop
                // in one session is, still owns the outputs they record: their history joins the job's,
                // never their settings, so a replaced output of its own is not taken for another file's.
                if let latest, latest.raw.sha256 == job.recipe.raw.sha256 {
                    job.recipe.develops = RecipeWriter.mergedDevelops(job.recipe.develops, latest.develops)
                    checks[index] = .ready(job, source)
                }
                if job.recipe.editRevision == nil {
                    // The pre-v2 API captures choices without a revision. Acknowledge that
                    // intent before rendering; otherwise a receipt could preserve an earlier
                    // automatic render under the same revision. It cannot reset protected edits.
                    if latest?.manual != nil || latest?.heldManual != nil {
                        throw RecipeWriter.Failure.conflict("an unrevisioned develop cannot replace saved manual adjustments")
                    }
                    if let latest, latest.raw.sha256 == job.recipe.raw.sha256,
                       latest.render == job.recipe.render, latest.stock.id == job.recipe.stock.id,
                       latest.stock.digest == job.recipe.stock.digest, latest.roll == job.recipe.roll,
                       latest.frame == job.recipe.frame {
                        // An unchanged legacy resume must not rewrite its sidecar merely to
                        // introduce a revision, especially when stopping during source checks.
                        job.recipe.editRevision = latest.editRevision
                        job.recipe.editLineage = latest.editLineage
                    } else {
                        job.recipe = try await recipeWriter.commit(recipe: job.recipe, for: job.frame, library: library)
                    }
                    checks[index] = .ready(job, source)
                }
            } catch { checks[index] = .failed("\(jobs[index].frame.name): \(error.localizedDescription)") }
        }
        // Stopped before decode: no output has been written. Any acknowledged legacy
        // recipe migration remains saved for the next develop.
        if Task.isCancelled {
            return checks.map { if case .failed(let reason) = $0 { .failed(reason) } else { .stopped } }
        }
        let jobs = zip(jobs, checks).map { job, check in check.job ?? job }
        let files = Self.files(for: jobs, in: destination, output: output)
        let outputSources = files.map { SourceStamp.of($0) }
        let results = Results(count: jobs.count)
        let group = DispatchGroup()
        // Finished pictures waiting for their encode: 131 MB each at 8 bits, 262 MB at 16.
        let slots = output.format == .tiff16 ? picturesInFlight.sixteen : picturesInFlight.eight
        let pictures = DispatchSemaphore(value: slots)
        // Frames in flight as the format's plan allows and the app's footprint has room for.
        let plan = DevelopBudget.plan(for: output.format, lanes: laneCount, pictures: slots,
                                      allInHouse: jobs.allSatisfy { decoderChoices.choice(for: $0.frame) == .inHouse })
        decoder.keepsInHouseBuffers = plan.keepsInHouseBuffers
        let gate = MemoryGate(ceiling: target - DevelopBudget.margin, maxInFlight: plan.framesInFlight, turns: decodeTurns)
        reportLock.withLock { _lastGateCeiling = gate.ceiling }
        let operations: [Operation] = jobs.indices.compactMap { index in
            guard case .ready(_, let source) = checks[index] else {
                let outcome = checks[index].outcome ?? .stopped
                results.set(index, outcome)
                if outcome != .stopped { progress(index, outcome) }
                return nil
            }
            group.enter()
            let started = Flag()
            let operation = BlockOperation()
            operation.addExecutionBlock { [self, weak operation] in
                started.set()
                let finish: @Sendable (Outcome) -> Void = { outcome in
                    results.set(index, outcome)
                    // A frame stopped before it began is not one done.
                    if outcome != .stopped { progress(index, outcome) }
                    group.leave()
                }
                let file = files[index], outputSource = outputSources[index]
                developOne(jobs[index], index: index, to: file, output: Self.output(output, for: jobs[index]), source: source,
                           outputSource: outputSource, approvedReplacements: approvedReplacements, learnedTile: learnedTile,
                           pictures: pictures, gate: gate, stopped: { operation?.isCancelled ?? true },
                           receiptFailed: receiptFailed, remembersDestination: remembersDestination, finish: finish)
            }
            operation.completionBlock = {
                if !started.value {
                    results.set(index, .stopped)
                    group.leave()
                }
            }
            return operation
        }
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                laneQueue.addOperations(operations, waitUntilFinished: false)
                group.notify(queue: .global()) { continuation.resume() }
            }
        } onCancel: {
            for operation in operations { operation.cancel() }
        }
        reportLock.withLock {
            _lastAdmissions = (gate.counts.admitted, gate.counts.waited, gate.loneCount)
            _lastFloor = gate.floorReport
        }
        return results.all
    }

    /// What a frame's check before the develop found.
    enum SourceCheck: Sendable {
        /// The job, with its develops kept only if its raw is the one they were made from and the
        /// raw's SHA-256 recorded, and the raw's version it was read at.
        case ready(Job, SourceStamp)
        case failed(String)
        case stopped

        var job: Job? {
            if case .ready(let job, _) = self { return job }
            return nil
        }

        var outcome: Outcome? {
            switch self {
            case .ready: return nil
            case .failed(let reason): return .failed(reason)
            case .stopped: return .stopped
            }
        }
    }

    /// Each job's `checkingSource`, `checkLanes` raws at once. Cancelling the task stops it between
    /// megabytes of the raws being read and leaves the frames not yet checked stopped.
    func checkingSources(_ jobs: [Job]) async -> [SourceCheck] {
        let checks = Slots<SourceCheck>(jobs.map { _ in .stopped })
        let stop = Flag()
        let next = Ticket()
        let digests = digests, observe = observeCheck
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                DispatchQueue.global(qos: .userInitiated).async {
                    DispatchQueue.concurrentPerform(iterations: max(1, min(Self.checkLanes, jobs.count))) { _ in
                        while !stop.value, let index = next.take(below: jobs.count) {
                            observe?(index)
                            checks.set(index, Self.checkingSource(jobs[index], digests: digests, stopped: { stop.value }))
                        }
                    }
                    continuation.resume()
                }
            }
        } onCancel: {
            stop.set()
        }
        return checks.all
    }

    /// `job` checked against its raw, read whole unless `digests` knows the raw's version: its
    /// develops, and the SHA-256 they were made with, are kept only while the raw is the file they
    /// were made from, and the raw's SHA-256 is recorded for the develop to write. A recipe whose
    /// measurement was made from another raw fails: the one it records, when the raw is no longer
    /// it, or the version `measuredFrom` names. So does a raw that cannot be read whole.
    ///
    /// A merged frame's file is its merge document, checked so; its document must still be the one its frame was read with,
    /// and each included member is read whole unless `digests` knows its version, and must be the raw the document names
    /// (`MergeDocument.Member.isSame`). The versions read are kept with the job for its decode (`Job.verifiedMembers`).
    static func checkingSource(_ job: Job, digests: SourceDigests = .shared, stopped: () -> Bool = { false }) -> SourceCheck {
        var job = job
        let now: SourceDigests.Verified
        do {
            now = try digests.digest(of: job.frame.url, stopped: stopped)
        } catch SourceDigests.Failure.stopped {
            return .stopped
        } catch {
            return .failed("\(job.frame.name): \(error)")
        }
        if let frameSource = job.frameSource, frameSource != now.source {
            return .failed("\(job.frame.name): the raw changed after its header was read; develop again to read it again")
        }
        if let merge = job.frame.merge {
            guard let read = try? MergeDocument.read(job.frame.url), read == merge.document, SourceStamp.of(job.frame.url) == now.source else {
                return .failed("\(job.frame.name): the merge changed after it was read; develop again to read it again")
            }
            do {
                job.verifiedMembers = try FrameDecoder.verify(job.frame, reading: true, digests: digests, stopped: stopped)
            } catch FrameDecoder.Failure.stopped {
                return .stopped
            } catch {
                return .failed(error.localizedDescription)
            }
        }
        do { try job.recipe.validate() }
        catch { return .failed("\(job.frame.name): \(error.localizedDescription)") }
        if job.recipe.render.hasRetiredPrintCorrections || job.recipe.manual?.baseline.baseRender.hasRetiredPrintCorrections == true {
            return .failed("\(job.frame.name): \(DevelopmentResolver.Failure.retiredBaseline.localizedDescription)")
        }
        if let manual = job.recipe.manual, manual.baseline.sourceSHA256 != now.sha256 {
            return .failed("\(job.frame.name): the raw changed after its adjustments were made; reapply adjustments first")
        }
        if let match = job.recipe.frame.sceneColorMatch, match.rawSHA256 != now.sha256 {
            return .failed("\(job.frame.name): the raw changed after its scene color was matched")
        }
        let recorded = job.recipe.raw
        let isOther = recorded.sha256.map { $0 != now.sha256 || recorded.byteCount != Int(now.source.size) } ?? false
        if job.recipe.isMeasured {
            // Measured from this version by the caller, or recorded with the raw it was measured from.
            let vouched = job.measuredFrom.map { $0 == now.source } ?? !isOther
            guard vouched else {
                return .failed("\(job.frame.name): the raw changed after it was measured; develop again to measure it again")
            }
        }
        // Develops no SHA-256 vouches for are not this raw's.
        if isOther || recorded.sha256 == nil { job.recipe = job.recipe.forgettingDevelops() }
        job.recipe.raw.sha256 = now.sha256
        job.recipe.raw.byteCount = Int(now.source.size)
        return .ready(job, now.source)
    }

    /// Develops one frame, let in by `gate` when it has room for the frame's decode; a frame still
    /// waiting to be let in when `stopped` says so is stopped. `source` is the raw's version its
    /// check read; a raw changed by the end of its decode fails.
    private func developOne(_ job: Job, index: Int, to file: URL, output: OutputSettings, source: SourceStamp, outputSource: SourceStamp?,
                            approvedReplacements: [URL: SourceStamp]?,
                            learnedTile: Int?,
                            pictures: DispatchSemaphore, gate: MemoryGate, stopped: () -> Bool,
                            receiptFailed: (@Sendable (Int, URL) -> Void)?,
                            remembersDestination: Bool,
                            finish: @escaping @Sendable (Outcome) -> Void) {
        let observe = observeStage
        let recipe = job.recipe
        guard !stopped() else {
            finish(.stopped)
            return
        }
        guard SourceStamp.of(job.frame.url) == source else {
            finish(.failed("\(job.frame.name): the raw changed after it was checked; develop again to read it again"))
            return
        }
        // The stock by the id and digest the recipe names: the installed one, or the revision the archive keeps.
        let stockDigest = recipe.stock.digest
        let stock: Stock
        switch self.stock(id: recipe.stock.id, digest: stockDigest) {
        case .success(let found):
            stock = found
        case .failure(.notInstalled):
            finish(.failed("\(job.frame.name): the stock \(recipe.stock.displayName) is not installed"))
            return
        case .failure(.changed(let hasArchive)):
            let recovery = recipe.manual != nil ? "update the automatic baseline first" : "develop again to use its current version"
            let missing = hasArchive ? " and the revision it was made with (\(stockDigest.prefix(StockArchive.minimumPrefix))) is not archived" : ""
            finish(.failed("\(job.frame.name): the stock changed\(missing); \(recovery)"))
            return
        }
        // Skipped only if the decoder the frame goes to now made it, or failed on it last time.
        let lens = LensResolver.correction(for: job.frame.baseURL, settings: recipe.render.settings.lens)
        Self.log.info("\(job.frame.name, privacy: .public): lens \(lens.status.distortion.description, privacy: .public)")
        let meant = decoderChoices.decoderVersion(for: job.frame)
        // A merged frame's develop is skipped only if it was merged from this document's members by today's law; its
        // document's SHA-256 is the one its check read.
        let mergeReceipt = job.frame.merge.map { Recipe.MergeReceipt($0.document, sha256: recipe.raw.sha256 ?? "") }
        if recipe.lastDevelopMatches(file: file, output: output, decoderVersion: meant, autoRevision: job.autoRevision, lens: lens,
                                     merge: mergeReceipt, stock: stock),
           FileManager.default.fileExists(atPath: file.path) {
            if remembersDestination, var receipt = recipe.develops.last, receipt.remembersDestination == false {
                receipt.date = Date()
                receipt.remembersDestination = nil
                var updated = recipe
                updated.develops = Array((recipe.develops + [receipt]).suffix(Recipe.keptDevelops))
                let snapshot = updated
                Task { [recipeWriter, library] in
                    do {
                        _ = try await recipeWriter.mergeExport(recipe: snapshot, for: job.frame, library: library)
                    } catch {
                        Self.log.error("could not remember the develop destination: \(error.localizedDescription, privacy: .public)")
                    }
                    finish(.alreadyDeveloped(file))
                }
            } else {
                finish(.alreadyDeveloped(file))
            }
            return
        }
        if let approvedReplacements, let outputSource, approvedReplacements[file] != outputSource {
            finish(.failed("\(job.frame.name): the output changed and needs another approval"))
            return
        }
        // Every seed the frame's masks read is in the library before its decode, so a lost one fails the frame in milliseconds, not
        // after a decode; a selection never made fails it too, rather than print the mask as covering nothing. A develop never runs a
        // model (masking-plan section 7; R6 section 8).
        let seedStore = MaskRasterStore(library: library)
        let seedsNeeded = MaskSeeds.needs(recipe.render.settings.manual)
        if let failure = Self.seedFailure(seedsNeeded, store: seedStore) {
            finish(.failed("\(job.frame.name): \(failure)"))
            return
        }
        // And every patch a removal that is on puts in the picture, read whole and checked against its name here, for the same
        // reason: a lost or damaged one fails the frame before its decode, rather than print the object back (docs/remove-plan.md,
        // section 4.7).
        let removals = recipe.render.settings.lens.removals
        if let failure = Self.patchFailure(removals, store: patches.store) {
            finish(.failed("\(job.frame.name): \(failure)"))
            return
        }
        let renderer: FilmRenderer
        do {
            renderer = try self.renderer(for: stock, settings: recipe.render.settings, knownDigest: stockDigest)
        } catch {
            finish(.failed("\(job.frame.name): \(error)"))
            return
        }
        // Let in once the plan allows another frame and the footprint has room for its decode.
        let size = Self.pixelSize(of: job.frame.baseURL)
        let choice = decoderChoices.choice(for: job.frame)
        let tile = choice == .raw9 ? learnedTile : decodeTile
        // A merged frame is weighed at its merge's peak, and let in alone (`MemoryGate.admit`'s `runsAlone`).
        let decodeCost = job.frame.isMerged
            ? DevelopBudget.mergeCost(width: size.width, height: size.height, decoder: choice, tile: tile,
                                      inHouseKept: decoder.inHouseKeptBytes)
            : DevelopBudget.decodeCost(width: size.width, height: size.height, decoder: choice,
                                       tile: tile, inHouseKept: decoder.inHouseKeptBytes)
        reportLock.withLock { _lastWeighedDecodeCost = decodeCost }
        // HEIC's two frames in flight peak as one's film passes meet the other's decode. JPEG's
        // develops stay far under the target, and counting 16-bit TIFF's film passes halved its speed
        // (docs/manual-development-validation.md, "fix⁗").
        let film = DevelopBudget.filmPassAdmission(format: output.format, width: size.width, height: size.height,
                                                   stock: stock, settings: recipe.render.settings)
        let filmPasses = film.filmPasses
        // A frame's masks in every format: the margin was set on frames without them.
        let masks = DevelopBudget.maskCost(settings: recipe.render.settings, width: size.width, height: size.height)
        // Presence's analysis is made and let go inside the film passes, as the masks' coverage is, so it is weighed with them.
        let presence = DevelopBudget.presenceCost(settings: recipe.render.settings, width: size.width, height: size.height,
                                                  stockPresence: renderer.stock.scenePresence)
        // Its removals' patches, which the stage's source holds unpacked from the frame's decode to its render: no more than that
        // source keeps, and nothing for a frame with none.
        let patchesNeeded = removals.filter(\.isOn).patches
        let patchBytes = min(patchesNeeded.reduce(0) { $0 + PatchStore.byteCount(of: $1) }, patches.maximumBytes)
        observe?(index, .admit, true)
        let admitted = gate.admit(decode: decodeCost, filmPasses: filmPasses, masks: masks + presence + patchBytes + film.everyFormat,
                                  render: film.floatDyes, frame: index,
                                  showsOver: choice == .raw9 ? DevelopBudget.learnedShowsOver : nil, runsAlone: job.frame.isMerged,
                                  stopped: stopped)
        observe?(index, .admit, false)
        guard admitted else {
            finish(.stopped)
            return
        }
        guard !stopped() else {
            gate.leave(frame: index)
            finish(.stopped)
            return
        }
        guard SourceStamp.of(job.frame.url) == source else {
            gate.leave(frame: index)
            finish(.failed("\(job.frame.name): the raw changed after it was checked; develop again to read it again"))
            return
        }
        // A recipe developed before keeps its decode settings, so it develops the same again; its noise
        // reduction on the scale of the decoder that recorded it, RAW 9's own or RAW 8's, which the
        // in-house decoder shares, so it reaches only a decode on the same scale.
        var options = DecodeOptions()
        options.tileSize = decodeTile
        options.learnedTileSize = learnedTile
        if let pins = recipe.develops.last?.decode {
            if pins.decoderVersion == AppleRawDecoder.learnedDecoderVersion {
                options.learnedLuminanceNoiseReduction = pins.luminanceNoiseReduction
            } else {
                options.luminanceNoiseReduction = pins.luminanceNoiseReduction
                if let colour = pins.colorNoiseReduction { options.colorNoiseReduction = colour }
            }
        }
        options.lensCorrection = false
        let format = output.encoding
        var decoded: LinearFrame!
        do {
            observe?(index, .decode, true)
            defer { observe?(index, .decode, false) }
            // A merged frame's members are the ones its check read whole; one stopped between members is stopped.
            decoded = try frames.decode(job.frame, with: decoder, options: options, check: .verified(job.verifiedMembers),
                                        stopped: stopped)
        } catch FrameDecoder.Failure.stopped {
            gate.leave(frame: index)
            finish(.stopped)
            return
        } catch let failure as FrameDecoder.Failure {
            gate.leave(frame: index)
            finish(.failed(failure.description))
            return
        } catch {
            gate.leave(frame: index)
            finish(.failed("\(job.frame.name): \(error)"))
            return
        }
        // The SHA-256 the recipe records is of the raw as checked, so the decode must be of it too.
        guard Self.sourceUnchanged(job, source: source) else {
            gate.leave(frame: index)
            finish(.failed(Self.changedWhileDeveloping(job.frame)))
            return
        }
        // What the encode records of the decode, taken now so its texture can go before the encode.
        let pins = decoded.pins, readback = decoded.readback, decodedBy = decoded.decoderVersion
        // The seeds, loaded and each checked against its name, outside the render lock so one lane's load overlaps another's render:
        // a file damaged since the check above fails the frame here, never printed as something else. The lane holds them until its
        // render is done; the gate counted them (`DevelopBudget.maskCost`). A frame decoded when a Stop comes still finishes, as
        // every frame in flight does: a develop stops at frame boundaries.
        let seeds: MaskSeeds
        do {
            seeds = seedsNeeded.rasters.isEmpty ? .none : try seedStore.seeds(seedsNeeded.rasters)
        } catch {
            gate.leave(frame: index)
            finish(.failed("\(job.frame.name): \(error); remove the mask or make its selection again"))
            return
        }
        // The patches, unpacked into the source the stage reads, outside the render lock as the seeds are. The stage leaves out a
        // patch its source does not give, which is right for a preview and would print the object back here, so one damaged or
        // gone since the check before the decode fails the frame now.
        if patchesNeeded.contains(where: { patches.patch($0) == nil }) {
            gate.leave(frame: index)
            let failure = Self.patchFailure(removals, store: patches.store) ?? "a removal’s pixels could not be read; develop again"
            finish(.failed("\(job.frame.name): \(failure)"))
            return
        }
        observe?(index, .waitPicture, true)
        pictures.wait()
        observe?(index, .waitPicture, false)
        let picture: CGImage
        do {
            observe?(index, .render, true)
            defer { observe?(index, .render, false) }
            picture = try renderLock.withLock {
                // The scene takes the decode's place; its texture becomes the film's densities, keeping two frame-sized textures.
                // A 16-bit develop holds them in 32-bit floats (`DyeStorage`), twice a half-float frame: the decode goes first,
                // so it holds the scene and the densities, 24 bytes a pixel against 16 (`DevelopBudget.floatDyesCost`).
                let settings = recipe.render.settings
                let dyes = output.format.dyes
                var rendered: PooledTexture
                do {
                    let scene: LinearFrame
                    var spare: PooledTexture?
                    (scene, spare) = try lensStage.correct(decoded, with: lens, reusingDecode: true)
                    if dyes != .half {
                        spare = nil
                        decoded = nil
                    }
                    rendered = try renderer.render(scene, settings: settings, inPlace: true, seeds: seeds,
                                                   densities: spare, dyes: dyes, grainStrips: grainStrips).image
                }
                // The render waited for the GPU; return its densities before GeometryStage or making the picture.
                decoded = nil
                if !settings.geometry.isIdentity {
                    let resolved = try ResolvedGeometry(settings.geometry, sourceWidth: rendered.width,
                                                        sourceHeight: rendered.height)
                    rendered = try geometryStage.apply(rendered, resolved: resolved)
                }
                // The render goes back to the pool once the picture is made, so the mapping takes its texture in place.
                return try encoder.picture(rendered.texture, colorSpace: gpu.workingColorSpace, format: format,
                                           space: output.space, longEdge: output.size.longEdge, gamut: settings.outputGamut,
                                           consumingTexture: true)
            }
        } catch {
            pictures.signal()
            gate.leave(frame: index)
            finish(.failed("\(job.frame.name): \(error)"))
            return
        }
        gate.filmPassesDone(frame: index)
        withExtendedLifetime(seeds) {}
        encodeQueue.addOperation { [self] in
            observe?(index, .encode, true)
            defer {
                observe?(index, .encode, false)
                gate.leave(frame: index)
                pictures.signal()
            }
            do {
                // Written beside the final name and moved over it, so a stopped or failed
                // develop never leaves half a file under a frame's name.
                let partial = file.deletingLastPathComponent()
                    .appendingPathComponent(".\(file.lastPathComponent).partial-\(UUID().uuidString.prefix(8))")
                defer { try? FileManager.default.removeItem(at: partial) }
                guard Self.sourceUnchanged(job, source: source) else {
                    finish(.failed(Self.changedWhileDeveloping(job.frame)))
                    return
                }
                try encoder.write(picture, to: partial, format: format, metadataFrom: job.frame.baseURL, software: software)
                guard Self.sourceUnchanged(job, source: source) else {
                    finish(.failed(Self.changedWhileDeveloping(job.frame)))
                    return
                }
                if let outputSource {
                    guard SourceStamp.of(file) == outputSource else {
                        finish(.failed("\(job.frame.name): the output changed while it was developed; develop again to choose a safe file name"))
                        return
                    }
                    _ = try FileManager.default.replaceItemAt(file, withItemAt: partial)
                } else {
                    guard !FileManager.default.fileExists(atPath: file.path) else {
                        finish(.failed("\(job.frame.name): another file took the output name while it was developed; develop again to choose a safe file name"))
                        return
                    }
                    try FileManager.default.moveItem(at: partial, to: file)
                }
                // The raw's SHA-256 is the one its check read (checkingSource).
                var written = recipe
                written.develops.append(Recipe.Develop(
                    date: Date(), software: software, output: output, file: file.path,
                    width: picture.width, height: picture.height, render: recipe.render, decode: pins, readback: readback,
                    stockDigest: stockDigest, renderVersion: RenderGraph.version(for: recipe.render.settings, stock: stock, lens: lens,
                                                                                 dyes: output.format.dyes),
                    fallbackFrom: decodedBy == meant ? nil : meant, outputSource: SourceStamp.of(file),
                    autoRevision: job.autoRevision,
                    rawFile: job.frame.url.path, rawSource: source,
                    remembersDestination: remembersDestination ? nil : false, merge: mergeReceipt))
                written.develops = Array(written.develops.suffix(Recipe.keptDevelops))
                written.version = max(written.version, written.requiredVersion)
                let receipt = written
                Task { [recipeWriter, library] in
                    do {
                        _ = try await recipeWriter.mergeExport(recipe: receipt, for: job.frame, library: library)
                        finish(.developed(file))
                    } catch {
                        receiptFailed?(index, file)
                        finish(.failed("\(job.frame.name): the image was written to \(file.path), but its recipe could not be saved: \(error.localizedDescription)"))
                    }
                }
            } catch {
                finish(.failed("\(job.frame.name): \(error.localizedDescription)"))
            }
        }
    }

    /// Whether the frame's file and, for a merged frame, every verified member still have the versions checked.
    static func sourceUnchanged(_ job: Job, source: SourceStamp) -> Bool {
        SourceStamp.of(job.frame.url) == source
            && job.verifiedMembers.allSatisfy { SourceStamp.of($0.key) == $0.value }
    }

    static func changedWhileDeveloping(_ frame: Frame) -> String {
        "\(frame.name): the \(frame.isMerged ? "merge" : "raw") changed while it was developed"
    }

    /// Why a frame cannot print its masks, found before its decode: a selection a mask that is on has not made, or a seed the
    /// library does not hold. `nil` when every seed `needs` names is there.
    static func seedFailure(_ needs: MaskSeeds.Needs, store: MaskRasterStore) -> String? {
        if let kind = needs.pending.first {
            return "its \(kind.rawValue.capitalized) mask’s selection has not been made; make it or remove the mask"
        }
        if let lost = store.missing(needs.rasters).first {
            return "\(MaskRasterStore.Failure.missing(lost.id)); remove the mask or make its selection again"
        }
        return nil
    }

    /// Why a frame cannot print what was removed from it, found before its decode: a patch of a removal that is on which the
    /// library does not hold, or holds as a file that does not unpack to the pixels its name is the hash of. The removal is named
    /// by its row. `nil` when every such patch is there and sound; a removal that is off is not looked for, as its patch is never
    /// read.
    static func patchFailure(_ removals: [Removal], store: PatchStore) -> String? {
        var checked = Set<PatchID>()
        for (row, removal) in removals.enumerated() where removal.isOn && checked.insert(removal.patch.id).inserted {
            do {
                _ = try store.load(removal.patch)
            } catch {
                return "\(error) (Removal \(row + 1)); delete it and remove the object again"
            }
        }
        return nil
    }

    private final class Results: @unchecked Sendable {
        private let lock = NSLock()
        private var outcomes: [Outcome]
        init(count: Int) { outcomes = Array(repeating: .stopped, count: count) }
        func set(_ index: Int, _ outcome: Outcome) { lock.withLock { outcomes[index] = outcome } }
        var all: [Outcome] { lock.withLock { outcomes } }
    }

    private final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var isSet = false
        func set() { lock.withLock { isSet = true } }
        var value: Bool { lock.withLock { isSet } }
    }
}

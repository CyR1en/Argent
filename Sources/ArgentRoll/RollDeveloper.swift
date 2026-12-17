import ArgentCore
import CoreGraphics
import Foundation
import os

/// Apple's decoder keeps working
/// surfaces in its Core Image context, so each decode gets a context of its own
public final class RollDeveloper: @unchecked Sendable {
    private static let log = Logger(subsystem: "camera.argent.Argent", category: "develop")
    public static let lanes = 2
    public let laneCount: Int
    public let picturesInFlight: (eight: Int, sixteen: Int)
    public static let decodeTile: Int? = 768
    public static let learnedDecodeTile: Int? = 1024
    public static let inHouseDecodesAtOnce: Int? = 1
    public let decodeTile: Int?
    private let explicitLearnedDecodeTile: Int??
    public var learnedDecodeTile: Int? { learnedDecodeTile(forMemoryTarget: memoryTarget) }

    public struct Job: Sendable {
        public var frame: Frame
        public var recipe: Recipe
        public var measuredFrom: SourceStamp?
        public var frameSource: SourceStamp?
        public var autoRevision: String?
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

    public static let checkLanes = 3
    public let digests: SourceDigests
    var observeCheck: (@Sendable (Int) -> Void)?

    public enum Outcome: Sendable, Equatable {
        case developed(URL)
        case alreadyDeveloped(URL)
        case failed(String)
        case stopped

        public var file: URL? {
            switch self {
            case .developed(let url), .alreadyDeveloped(let url): return url
            case .failed, .stopped: return nil
            }
        }
    }

    public let software: String
    public let library: URL
    public let recipeWriter: RecipeWriter
    private let gpu: GPU
    private let decoder: ChosenDecoder
    private let frames: FrameDecoder
    public let decoderChoices: DecoderChoices
    private let encoder: ImageEncoder
    private let lensStage: LensStage
    private let geometryStage: GeometryStage
    private let grainStrips: FilmGrainStrips
    private let patches: PatchStore.Cache
    private let stocks: [String: (stock: Stock, digest: String)]
    public let archive: StockArchive
    private var archived: [StockRevision: Stock?] = [:]
    private let archivedLock = NSLock()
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
    public let memoryTarget: Int
    private let decodeTurns: DecodeTurns
    private let laneQueue = OperationQueue()
    private let encodeQueue = OperationQueue()
    public enum Stage: String, Sendable { case admit, decode, waitPicture, render, encode }
    public var observeStage: (@Sendable (Int, Stage, Bool) -> Void)?
    private let reportLock = NSLock()
    private var _lastAdmissions: (admitted: Int, waited: Int, alone: Int)?
    private var _lastFloor: (floor: Int?, readAfter: TimeInterval?, quiet: Bool, largestExcess: Int)?
    private var _lastMemoryTarget: Int?
    private var _lastLearnedDecodeTile: Int??
    private var _lastGateCeiling: Int?
    private var _lastWeighedDecodeCost: Int?
    var lastAdmissions: (admitted: Int, waited: Int, alone: Int)? { reportLock.withLock { _lastAdmissions } }
    var lastFloor: (floor: Int?, readAfter: TimeInterval?, quiet: Bool, largestExcess: Int)? { reportLock.withLock { _lastFloor } }
    public var lastMemoryTarget: Int? { reportLock.withLock { _lastMemoryTarget } }
    public var lastLearnedDecodeTile: Int? { reportLock.withLock { _lastLearnedDecodeTile ?? nil } }
    var lastGateCeiling: Int? { reportLock.withLock { _lastGateCeiling } }
    var lastWeighedDecodeCost: Int? { reportLock.withLock { _lastWeighedDecodeCost } }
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
        let gpu = try GPU(maxIdlePoolBytes: maxIdlePoolBytes)
        gpu.maskFields.maximumBytes = 0
        gpu.maskRefiner.maximumBytes = 0
        gpu.presenceAnalyses.maximumBytes = 0
        self.gpu = gpu
        decoder = ChosenDecoder(gpu: gpu, choices: decoderChoices, contextPerDecode: true, inHouseAtOnce: inHouseDecodesAtOnce)
        frames = FrameDecoder(gpu: gpu, digests: digests)
        encoder = try ImageEncoder(gpu: gpu)
        _ = try gpu.shaderLibrary()
        grainStrips = FilmGrainStrips(gpu: gpu)
        patches = PatchStore.Cache(PatchStore(library: library))
        lensStage = try LensStage(gpu: gpu, patches: patches)
        geometryStage = try GeometryStage(gpu: gpu)
        let digests = Slots<String>(Array(repeating: "", count: stocks.count))
        DispatchQueue.concurrentPerform(iterations: stocks.count) { digests.set($0, stocks[$0].digest) }
        self.stocks = Dictionary(zip(stocks, digests.all).map { ($0.0.id, ($0.0, $0.1)) }, uniquingKeysWith: { first, _ in first })
        self.archive = archive ?? StockArchive.inferred(from: stocks)
        laneQueue.maxConcurrentOperationCount = lanes
        laneQueue.qualityOfService = .userInitiated
        laneQueue.name = "Argent develop: decode and render"
        encodeQueue.maxConcurrentOperationCount = ProcessInfo.processInfo.activeProcessorCount
        encodeQueue.qualityOfService = .userInitiated
        encodeQueue.name = "Argent develop: encode"
    }

    public func digest(ofStock id: String) -> String? { stocks[id]?.digest }

    enum StockResolution: Error, Equatable {
        case notInstalled
        case changed(hasArchive: Bool)
    }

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

    public func archivedStock(id: String, digest: String) -> Stock? {
        if case .success(let found) = stock(id: id, digest: digest) { return found }
        return nil
    }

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

    var rendererKeys: Set<RendererKey> { renderersLock.withLock { Set(renderers.keys) } }

    static func pixelSize(of url: URL) -> (width: Int, height: Int) {
        guard let layout = try? ARWLayout.read(from: url), layout.cropSize.width > 0, layout.cropSize.height > 0
        else { return (7008, 4672) }
        return (layout.cropSize.width, layout.cropSize.height)
    }

    public var lastGateReport: String? {
        let (floor, admissions) = reportLock.withLock { (_lastFloor, _lastAdmissions) }
        guard let floor, let admissions else { return nil }
        let read = floor.readAfter.map { String(format: "%.3f s", $0) } ?? "never"
        return "gate floor \(floor.floor.map { "\($0 >> 20) MB" } ?? "none") read after \(read)"
            + (floor.quiet ? " quiet" : " not quiet") + ", largest excess \(floor.largestExcess >> 20) MB,"
            + " admitted \(admissions.admitted), waited \(admissions.waited), alone \(admissions.alone)"
    }

    var grainStripBytes: Int { grainStrips.heldBytes }
    var lastRenderTookGrainStrips: Bool { grainStrips.lastRenderTookStrips }

    public var heldReport: String {
        "developer pool idle \(gpu.texturePool.idleByteCount >> 20) MB, grain strips \(grainStrips.heldBytes >> 20) MB,"
            + " in-house kept \(decoder.inHouseKeptBytes >> 20) MB,"
            + " film passes \(renderersLock.withLock { renderers.count }), mask fields \(gpu.maskFields.residentBytes >> 20) MB"
            + " (\(gpu.maskFields.statistics.allocations) made), patches \(patches.residentBytes >> 20) MB"
    }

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

    public static func files(for jobs: [Job], in destination: URL, output: OutputSettings) -> [URL] {
        files(for: jobs.map { ($0.frame, $0.recipe.develops) }, in: destination, output: output)
    }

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

    func learnedDecodeTile(forMemoryTarget target: Int) -> Int? {
        if let explicitLearnedDecodeTile { return explicitLearnedDecodeTile }
        return DevelopBudget.learnedDecodeTile(forMemoryTarget: target)
    }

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
        var checks = await checkingSources(jobs)
        if Task.isCancelled {
            return checks.map { if case .failed(let reason) = $0 { .failed(reason) } else { .stopped } }
        }
        for index in checks.indices {
            if Task.isCancelled { break }
            guard case .ready(var job, let source) = checks[index] else { continue }
            do {
                let latest = try await recipeWriter.load(for: job.frame, library: library)
                if let latest, latest.raw.sha256 == job.recipe.raw.sha256 {
                    job.recipe.develops = RecipeWriter.mergedDevelops(job.recipe.develops, latest.develops)
                    checks[index] = .ready(job, source)
                }
                if job.recipe.editRevision == nil {
                    if latest?.manual != nil || latest?.heldManual != nil {
                        throw RecipeWriter.Failure.conflict("an unrevisioned develop cannot replace saved manual adjustments")
                    }
                    if let latest, latest.raw.sha256 == job.recipe.raw.sha256,
                       latest.render == job.recipe.render, latest.stock.id == job.recipe.stock.id,
                       latest.stock.digest == job.recipe.stock.digest, latest.roll == job.recipe.roll,
                       latest.frame == job.recipe.frame {
                        job.recipe.editRevision = latest.editRevision
                        job.recipe.editLineage = latest.editLineage
                    } else {
                        job.recipe = try await recipeWriter.commit(recipe: job.recipe, for: job.frame, library: library)
                    }
                    checks[index] = .ready(job, source)
                }
            } catch { checks[index] = .failed("\(jobs[index].frame.name): \(error.localizedDescription)") }
        }
        if Task.isCancelled {
            return checks.map { if case .failed(let reason) = $0 { .failed(reason) } else { .stopped } }
        }
        let jobs = zip(jobs, checks).map { job, check in check.job ?? job }
        let files = Self.files(for: jobs, in: destination, output: output)
        let outputSources = files.map { SourceStamp.of($0) }
        let results = Results(count: jobs.count)
        let group = DispatchGroup()
        let slots = output.format == .tiff16 ? picturesInFlight.sixteen : picturesInFlight.eight
        let pictures = DispatchSemaphore(value: slots)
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

    enum SourceCheck: Sendable {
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
            let vouched = job.measuredFrom.map { $0 == now.source } ?? !isOther
            guard vouched else {
                return .failed("\(job.frame.name): the raw changed after it was measured; develop again to measure it again")
            }
        }
        if isOther || recorded.sha256 == nil { job.recipe = job.recipe.forgettingDevelops() }
        job.recipe.raw.sha256 = now.sha256
        job.recipe.raw.byteCount = Int(now.source.size)
        return .ready(job, now.source)
    }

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
        let lens = LensResolver.correction(for: job.frame.baseURL, settings: recipe.render.settings.lens)
        Self.log.info("\(job.frame.name, privacy: .public): lens \(lens.status.distortion.description, privacy: .public)")
        let meant = decoderChoices.decoderVersion(for: job.frame)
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
        let seedStore = MaskRasterStore(library: library)
        let seedsNeeded = MaskSeeds.needs(recipe.render.settings.manual)
        if let failure = Self.seedFailure(seedsNeeded, store: seedStore) {
            finish(.failed("\(job.frame.name): \(failure)"))
            return
        }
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
        let size = Self.pixelSize(of: job.frame.baseURL)
        let choice = decoderChoices.choice(for: job.frame)
        let tile = choice == .raw9 ? learnedTile : decodeTile
        let decodeCost = job.frame.isMerged
            ? DevelopBudget.mergeCost(width: size.width, height: size.height, decoder: choice, tile: tile,
                                      inHouseKept: decoder.inHouseKeptBytes)
            : DevelopBudget.decodeCost(width: size.width, height: size.height, decoder: choice,
                                       tile: tile, inHouseKept: decoder.inHouseKeptBytes)
        reportLock.withLock { _lastWeighedDecodeCost = decodeCost }
        let film = DevelopBudget.filmPassAdmission(format: output.format, width: size.width, height: size.height,
                                                   stock: stock, settings: recipe.render.settings)
        let filmPasses = film.filmPasses
        let masks = DevelopBudget.maskCost(settings: recipe.render.settings, width: size.width, height: size.height)
        let presence = DevelopBudget.presenceCost(settings: recipe.render.settings, width: size.width, height: size.height,
                                                  stockPresence: renderer.stock.scenePresence)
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
        guard Self.sourceUnchanged(job, source: source) else {
            gate.leave(frame: index)
            finish(.failed(Self.changedWhileDeveloping(job.frame)))
            return
        }
        let pins = decoded.pins, readback = decoded.readback, decodedBy = decoded.decoderVersion
        let seeds: MaskSeeds
        do {
            seeds = seedsNeeded.rasters.isEmpty ? .none : try seedStore.seeds(seedsNeeded.rasters)
        } catch {
            gate.leave(frame: index)
            finish(.failed("\(job.frame.name): \(error); remove the mask or make its selection again"))
            return
        }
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
                decoded = nil
                if !settings.geometry.isIdentity {
                    let resolved = try ResolvedGeometry(settings.geometry, sourceWidth: rendered.width,
                                                        sourceHeight: rendered.height)
                    rendered = try geometryStage.apply(rendered, resolved: resolved)
                }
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

    static func sourceUnchanged(_ job: Job, source: SourceStamp) -> Bool {
        SourceStamp.of(job.frame.url) == source
            && job.verifiedMembers.allSatisfy { SourceStamp.of($0.key) == $0.value }
    }

    static func changedWhileDeveloping(_ frame: Frame) -> String {
        "\(frame.name): the \(frame.isMerged ? "merge" : "raw") changed while it was developed"
    }

    static func seedFailure(_ needs: MaskSeeds.Needs, store: MaskRasterStore) -> String? {
        if let kind = needs.pending.first {
            return "its \(kind.rawValue.capitalized) mask’s selection has not been made; make it or remove the mask"
        }
        if let lost = store.missing(needs.rasters).first {
            return "\(MaskRasterStore.Failure.missing(lost.id)); remove the mask or make its selection again"
        }
        return nil
    }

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

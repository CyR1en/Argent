import ArgentCore
import ArgentRoll
import CoreGraphics
import CryptoKit
import Foundation

/// `argent-spike ready masks|render|snap|crop|helper`: how long the masks and Remove take to be ready and to answer, on the CC0 samples and
/// the real models, through the same public calls the app makes. Each line of the result is a time in milliseconds or the digest
/// of what was made, so a change that is faster and a change that is different are told apart. `scripts/measure/ready/bench.zsh`
/// runs it alone on the machine and compares two results.
enum ReadyBench {
    static let usage = """
    usage: argent-spike ready masks  --models DIR --raw FILE [--out FILE] [--runs N]
           argent-spike ready render --stock DIR --raw FILE [--out FILE] [--runs N]
           argent-spike ready snap   --raw FILE [--out FILE] [--runs N]
           argent-spike ready crop   --raw FILE [--out FILE] [--runs N]
           argent-spike ready helper --models DIR --helper FILE --root DIR --raw FILE [--out FILE] [--runs N]
    """

    struct Failure: Error, CustomStringConvertible {
        let description: String
        init(_ description: String) { self.description = description }
    }

    struct Result: Codable {
        var section: String
        var times: [String: [Double]] = [:]
        var digests: [String: String] = [:]
        var notes: [String: String] = [:]
    }

    final class Recorder {
        var result: Result
        init(_ section: String) { result = Result(section: section) }

        func time(_ name: String, _ milliseconds: Double) { result.times[name, default: []].append(milliseconds) }

        @discardableResult func timed<T>(_ name: String, _ work: () async throws -> T) async rethrows -> T {
            let start = ContinuousClock.now
            let value = try await work()
            time(name, ReadyBench.ms(ContinuousClock.now - start))
            return value
        }

        /// A digest that differs between two runs of one process is a result that is not repeatable, and is said to be.
        func digest(_ name: String, _ value: String) {
            if let old = result.digests[name], old != value { result.digests[name] = "UNSTABLE" } else { result.digests[name] = value }
        }
    }

    static func ms(_ duration: Duration) -> Double {
        Double(duration.components.seconds) * 1000 + Double(duration.components.attoseconds) * 1e-15
    }

    static func sha(_ parts: UnsafeRawBufferPointer...) -> String {
        var hash = SHA256()
        for part in parts { hash.update(bufferPointer: part) }
        return hash.finalize().prefix(12).map { String(format: "%02x", $0) }.joined()
    }

    static func sha(_ bytes: [UInt8]) -> String { bytes.withUnsafeBytes { sha($0) } }

    static func sha(_ image: CGImage) -> String {
        guard let data = image.dataProvider?.data as Data? else { return "none" }
        return "\(image.width)x\(image.height) " + data.withUnsafeBytes { sha($0) }
    }

    static func run(_ arguments: [String]) async throws {
        var rest = ArraySlice(arguments), options: [String: String] = [:]
        guard let section = rest.popFirst() else { throw Failure(usage) }
        while let flag = rest.popFirst() {
            guard flag.hasPrefix("--"), let value = rest.popFirst() else { throw Failure(usage) }
            options[String(flag.dropFirst(2))] = value
        }
        func url(_ name: String) throws -> URL {
            guard let path = options[name] else { throw Failure("--\(name) is needed\n\(usage)") }
            return URL(fileURLWithPath: path).standardizedFileURL
        }
        let recorder = Recorder(section), raw = try url("raw"), runs = options["runs"].flatMap(Int.init)
        let frame = Frame(id: 0, url: raw, info: try ARWFrameInfo.read(from: raw))
        switch section {
        case "masks": try await masks(recorder, frame: frame, models: try url("models"), runs: runs ?? 5)
        case "render": try await render(recorder, frame: frame, stock: try url("stock"), runs: runs ?? 40)
        case "snap": try await snap(recorder, frame: frame, runs: runs ?? 8)
        case "crop": try await crop(recorder, frame: frame, runs: runs ?? 4)
        case "helper":
            try await helper(recorder, frame: frame, models: try url("models"), helper: try url("helper"), root: try url("root"), runs: runs ?? 2)
        default: throw Failure(usage)
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(recorder.result)
        if let out = options["out"] { try data.write(to: URL(fileURLWithPath: out), options: .atomic) } else { print(String(decoding: data, as: UTF8.self)) }
    }

    private static func scratch() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("argent-ready-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    private static func films(stocks: URL?) throws -> FilmPreviews {
        let loaded: [Stock] = try stocks.map { [try Stock.load(from: $0)] } ?? []
        return try FilmPreviews(stocks: loaded, decoderChoices: DecoderChoices(route: .raw9))
    }

    // MARK: Masks

    /// The Masks tab opened on a frame, then each kind clicked: the first of each as the tab has just opened, then again with the
    /// answers forgotten, which is a click on a frame like it. `idle` is a click after the tab was closed and opened again.
    private static func masks(_ r: Recorder, frame: Frame, models directory: URL, runs: Int) async throws {
        let folder = try scratch()
        defer { try? FileManager.default.removeItem(at: folder) }
        let support = FileManager.default.temporaryDirectory.appendingPathComponent("argent-ready-ledger", isDirectory: true)
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        let models = MaskModels(directory: directory, ledgerFile: support.appendingPathComponent("Mask models.json"))
        if models.needsPreparation { try await r.timed("masks.prepare.firstUse") { _ = try await models.prepare() } }
        await models.unloadAll()
        let films = try films(stocks: nil)
        let engine = BundledSmartMasks(films: films, models: models, app: "ready-bench")
        let inference = MaskInference(engine: engine, turns: films.decodeTurns)
        for kind in [SmartKind.sky, .subject, .person] where !inference.availability(of: kind).isAvailable {
            throw Failure("\(kind) \(inference.availability(of: kind).reason ?? "is not available")")
        }

        func click(_ kind: SmartKind, _ name: String) async throws {
            let outcome = await r.timed(name) {
                await inference.ask(kind, on: frame, sourceSHA256: String(repeating: "0", count: 64), lens: .default).outcome.value
            }
            switch outcome {
            case .found(let seed, _): r.digest("masks.\(kind.rawValue)", "\(seed.raster.width)x\(seed.raster.height) \(seed.raster.identity.hex.prefix(24))")
            case .nothingFound: r.digest("masks.\(kind.rawValue)", "nothing")
            case .failed(let why): throw Failure("\(kind): \(why)")
            case .cancelled: throw Failure("\(kind) was cancelled")
            }
        }

        inference.tabOpened()
        inference.tabShows(frame, lens: .default)
        await r.timed("masks.picture.first") { _ = await engine.picture(of: frame, lens: .default, stopped: { false }) }
        for kind in [SmartKind.subject, .sky, .person] { try await click(kind, "masks.\(kind.rawValue).first") }
        for _ in 0..<runs {
            for kind in [SmartKind.subject, .sky, .person] {
                inference.forget(frame.url)
                try await click(kind, "masks.\(kind.rawValue).again")
            }
        }
        r.result.notes["masks.footprint.MB"] = "\(DevelopBudget.footprint() >> 20)"
        inference.tabClosed()
        await inference.waitUntilIdle()
        try await Task.sleep(for: .seconds(MaskInference.unloadSettle))
        r.result.notes["masks.footprint.closed.MB"] = "\(DevelopBudget.footprint() >> 20)"
    }

    // MARK: Render

    /// A slider dragged on a frame that carries masks, at the size of a full window: what the app asks of the previews at each
    /// tick. `rebake` moves the mask itself, so its coverage is made again; `slider` moves only the mask's Exposure.
    private static func render(_ r: Recorder, frame: Frame, stock: URL, runs: Int) async throws {
        let folder = try scratch()
        defer { try? FileManager.default.removeItem(at: folder) }
        let films = try films(stocks: stock)
        let store = MaskRasterStore(library: folder)
        films.maskSeeds = StoredMaskSeeds(store: store)
        let width = 1024, height = 683
        let raster = try MaskRaster(width: width, height: height, plane: (0..<(width * height)).map { i in
            let x = Float(i % width) / Float(width), y = Float(i / width) / Float(height)
            let edge = 0.42 + 0.06 * sin(x * 19) + 0.02 * sin(x * 97)
            return UInt8(max(0, min(255, (edge - y) * 24 * 255 + 128)))
        })
        let ref = try await r.timed("render.seed.store") { try store.store(raster) }
        let maskFrame = try MaskFrame(orientation: 1, width: 7008, height: 4672, decoder: .raw9, lensCorrection: true)
        let sky = MaskComponent(shape: .smart(SmartSelection(kind: .sky, raster: ref, frame: maskFrame)))
        func radial(_ x: Float) -> MaskComponent {
            MaskComponent(shape: .radial(.init(center: MaskPoint(x: x, y: 0.34), semiAxisA: 0.18, semiAxisB: 0.12, angle: 0.3, feather: 50)))
        }
        let ids = [UUID(), UUID()]
        func settings(exposure: Float, x: Float) throws -> DevelopSettings {
            let masks = try MaskSet(masks: [
                Mask(id: ids[0], components: [sky], adjustments: try ManualAdjustments(exposureEV: exposure, highlights: -30)),
                Mask(id: ids[1], components: [radial(x)], adjustments: try ManualAdjustments(exposureEV: 0.6, shadows: 20)),
            ])
            return DevelopSettings(grain: 1, halation: true, manual: try ManualRenderSettings(adjustments: ManualAdjustments.identity.settingMasks(masks), referenceStops: 0.4))
        }
        let pixels = 2560
        func picture(_ name: String?, _ settings: DevelopSettings) async throws -> CGImage {
            let start = ContinuousClock.now
            guard let image = await films.frameFilm(frame, stock: 0, settings: settings, space: .displayP3, pixels: pixels) else { throw Failure("no picture") }
            if let name { r.time(name, ms(ContinuousClock.now - start)) }
            return image
        }
        _ = try await picture("render.first", try settings(exposure: -1, x: 0.5))
        for step in 0..<6 { _ = try await picture(nil, try settings(exposure: -1.1 - Float(step) * 0.01, x: 0.5)) }
        for step in 0..<runs { _ = try await picture("render.slider", try settings(exposure: -1.2 - Float(step) * 0.01, x: 0.5)) }
        for step in 0..<runs { _ = try await picture("render.rebake", try settings(exposure: -1, x: 0.3 + Float(step) * 0.004)) }
        r.digest("render.masked", sha(try await picture(nil, try settings(exposure: -1.7, x: 0.61))))
    }

    // MARK: Remove

    static let sign = (x: Float(0.929), y: Float(0.677))

    /// The first click on an object in a session and the clicks after it.
    private static func snap(_ r: Recorder, frame: Frame, runs: Int) async throws {
        let films = try films(stocks: nil)
        guard let picture = await r.timed("snap.picture.first", { await films.maskInputPicture(frame, lens: .default) }) else { throw Failure("no picture") }
        let selector = ObjectSelector()
        let availability = await r.timed("snap.availability") { await selector.availability() }
        guard availability == .ready else { throw Failure("Snap is \(availability)") }
        for run in 0...runs {
            let selection = try await r.timed(run == 0 ? "snap.first" : "snap.again") {
                try await selector.select(.point(x: sign.x, y: sign.y), in: picture.image)
            }
            r.digest("snap.selection", "\(selection.width)x\(selection.height) \(sha(selection.coverage))")
        }
    }

    /// A box round the sign, so that what the crop and the helper are given never depends on the segmenter.
    private static func signPlan(_ films: FilmPreviews, _ frame: Frame) throws -> RemovalPipeline.Plan {
        let width = 1024, height = 683
        let coverage = (0..<(width * height)).map { i -> UInt8 in
            let x = Float(i % width) / Float(width), y = Float(i / width) / Float(height)
            let dx = (x - sign.x) / 0.018, dy = (y - 0.677) / 0.026
            return dx * dx + dy * dy <= 1 ? 255 : 0
        }
        return try RemovalPipeline.plan(try RemovalPipeline.Selection(width: width, height: height, coverage: coverage),
                                        geometry: films.lensCorrection(for: frame, settings: .default)?.geometry, frameWidth: 7008, frameHeight: 4672)
    }

    /// What the app does itself between Return and the helper's first step, and after its last: the full-size decode's crop, the
    /// job made from it and the patch made from the answer. The answer here is the fake engine's, which costs nothing.
    private static func crop(_ r: Recorder, frame: Frame, runs: Int) async throws {
        let films = try films(stocks: nil), plan = try signPlan(films, frame)
        for run in 0...runs {
            let crop = try await r.timed(run == 0 ? "crop.input.first" : "crop.input.again") {
                try await films.removalInput(frame, lens: .default, box: plan.box)
            }
            let prepared = try await r.timed("crop.prepare") { try RemovalPipeline.prepare(crop, plan: plan, seed: 42) }
            let output = try await FakeRemovalEngine().run(prepared.job) { _, _ in }
            let patch = try await r.timed("crop.finish") { try RemovalPipeline.finish(output, prepared: prepared, faces: [], made: Date(timeIntervalSince1970: 0)) }
            r.digest("crop.job", sha(prepared.job.image) + " " + sha(prepared.job.mask))
            r.digest("crop.patch", String(patch.identity.hex.prefix(24)))
        }
    }

    /// The helper from its start: the load, a size announced as the app announces it, the jobs at that size, and then a job at a
    /// size nothing announced.
    private static func helper(_ r: Recorder, frame: Frame, models: URL, helper: URL, root: URL, runs: Int) async throws {
        let films = try films(stocks: nil), plan = try signPlan(films, frame)
        let crop = try await films.removalInput(frame, lens: .default, box: plan.box)
        let prepared = try RemovalPipeline.prepare(crop, plan: plan, seed: 42), size = (width: prepared.job.width, height: prepared.job.height)
        r.result.notes["helper.size"] = "\(size.width)x\(size.height)"
        let log = root.appendingPathComponent("argent-remove.log")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let engine = FolderEngine(root: root, launcher: { root in
            FileManager.default.createFile(atPath: log.path, contents: nil)
            let process = Process()
            process.executableURL = helper
            process.arguments = ["--root", root.path, "--models", models.path]
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = FileHandle.nullDevice
            process.standardError = (try? FileHandle(forWritingTo: log)) ?? FileHandle.nullDevice
            try process.run()
            return process
        }, unloadLimit: 20)
        func until(_ what: String, _ limit: Double = 240, _ done: () -> Bool) async throws {
            let start = ContinuousClock.now
            while !done() {
                if case .absent(let why) = engine.state { throw Failure("\(what): \(why)") }
                guard ms(ContinuousClock.now - start) < limit * 1000 else { throw Failure("\(what) took over \(limit) s") }
                try await Task.sleep(for: .milliseconds(2))
            }
        }
        do {
            let known = FileManager.default.fileExists(atPath: root.appendingPathComponent(".compiled.json").path)
            try await r.timed(known ? "helper.load" : "helper.load.firstUse") {
                engine.load()
                try await until("the load") { engine.state == .ready }
            }
            try await r.timed("helper.compile") {
                engine.prepare(width: size.width, height: size.height)
                try await until("the compile to begin", 5) { if case .preparing = engine.state { true } else { false } }
                try await until("the compile") { engine.state == .ready }
            }
            for _ in 0..<runs {
                let first = Mark(), start = ContinuousClock.now
                let output = try await r.timed("helper.job") { try await engine.run(prepared.job) { done, _ in if done == 1 { first.set() } } }
                if let at = first.at { r.time("helper.job.firstStep", ms(at - start)) }
                r.digest("helper.output", sha(output.image) + " " + sha(output.attention))
            }
            let other = (width: size.width == 768 ? 640 : 768, height: size.height == 512 ? 640 : 512)
            let job = try RemovalJob(width: other.width, height: other.height, image: [UInt8](repeating: 128, count: other.width * other.height * 3),
                                     mask: (0..<(other.width * other.height)).map { $0 % other.width < 200 ? 255 : 0 }, steps: 2, seed: 7)
            _ = try await r.timed("helper.job.newSize.2steps") { try await engine.run(job) { _, _ in } }
            r.result.notes["helper.log"] = (try? String(contentsOf: log, encoding: .utf8))?.split(separator: "\n")
                .last { $0.contains("peak") }.map(String.init) ?? "none"
            await r.timed("helper.unload") { await engine.unload() }
        } catch {
            await engine.unload()
            throw error
        }
    }

    private final class Mark: @unchecked Sendable {
        private let lock = NSLock()
        private var when: ContinuousClock.Instant?
        var at: ContinuousClock.Instant? { lock.withLock { when } }
        func set() { lock.withLock { if when == nil { when = .now } } }
    }
}

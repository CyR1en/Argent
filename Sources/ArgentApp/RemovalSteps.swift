import ArgentCore
import ArgentRoll
import CoreGraphics
import Foundation

struct RemovalFrame: Sendable, Equatable {
    var width: Int
    var height: Int
    var geometry: LensGeometry?
}

protocol RemovalSteps: Sendable {
    func frame(_ frame: Frame, lens: LensSettings) async throws -> RemovalFrame
    func plan(_ selection: RemovalPipeline.Selection, on frame: RemovalFrame) throws -> RemovalPipeline.Plan
    func plan(retrying patch: RemovalPatch, on frame: RemovalFrame) throws -> RemovalPipeline.Plan
    func crop(_ frame: Frame, matching stamp: SourceStamp, lens: LensSettings, box: RemovalPatch.Box) async throws -> RemovalPipeline.Crop
    func prepare(_ crop: RemovalPipeline.Crop, plan: RemovalPipeline.Plan, steps: Int, guidance: Float, seed: UInt64) throws -> RemovalPipeline.Prepared
    func run(_ job: RemovalJob, progress: @escaping @Sendable (RemovalQueue.Progress) async -> Void) async throws -> RemovalOutput
    func finish(_ output: RemovalOutput, prepared: RemovalPipeline.Prepared, faces: [FaceMeasure]) throws -> RemovalPatch
    func heal(_ prepared: RemovalPipeline.Prepared, faces: [FaceMeasure]) throws -> RemovalPatch?
    func store(_ patch: RemovalPatch) throws -> PatchRef
    func load(_ ref: PatchRef) throws -> RemovalPatch

    func snapAvailability() async -> ObjectSelector.Availability
    func snap(_ prompt: ObjectSelector.Prompt, excluded: [CGPoint], on frame: Frame, lens: LensSettings) async throws -> RemovalPipeline.Selection

    func decoder(for frame: Frame) -> String?
    func geometry(for frame: Frame, lens: LensSettings) -> LensGeometry?

    var engineState: RemovalEngineState { get }
    var needsModel: Bool { get }
    func forgetEngine() async
    func noteUse()
    /// Something is selected whose job will have this working size (`RemovalQueue.prepare`): the bundled model compiles for a
    /// size at its first call with it, seven to ten seconds, and does it now, while the selection is still being looked at.
    func prepareSize(width: Int, height: Int)
    func developWillStart() async
    func developDidEnd()
    /// Taken when warming is decided on and handed to it. Once the engine has been let cool or forgotten an older pass warms nothing:
    /// work begun before that may not start it again.
    var warmPass: Int { get }
    /// Everything a removal on this frame waits for, made ready before it is asked for.
    func warm(for frame: Frame, lens: LensSettings, pass: Int) async
    /// What no one frame needs: the engine loaded, and compiled for the likeliest size if asked, and Snap's own model.
    func warmModels(compiles: Bool, pass: Int) async
    func cool()
    /// The memory is wanted now, and not after the idle time.
    func unloadForMemory()
}

extension RemovalSteps {
    var needsModel: Bool { false }
    func forgetEngine() async {}
    func prepareSize(width: Int, height: Int) {}
    var warmPass: Int { 0 }
    func warm(for frame: Frame, lens: LensSettings, pass: Int) async {}
    func warmModels(compiles: Bool, pass: Int) async {}
    func cool() {}
    func unloadForMemory() {}
    func heal(_ prepared: RemovalPipeline.Prepared, faces: [FaceMeasure]) throws -> RemovalPatch? { nil }
}

struct RemovalRequest: Sendable {
    enum Source: Sendable {
        case selection(RemovalPipeline.Selection)
        case retrying(PatchRef)
    }

    var frame: Frame
    var stamp: SourceStamp
    var shown: LensSettings
    var lens: LensSettings
    var source: Source
    var steps: Int
    var guidance: Float
    var seed: UInt64
    var faces: [FaceMeasure]
}

extension RemovalSteps {
    func patch(for request: RemovalRequest, progress: @escaping @Sendable (RemovalQueue.Progress) async -> Void) async throws -> RemovalPatch {
        let frame = try await self.frame(request.frame, lens: request.shown)
        try Task.checkCancellation()
        var seed = request.seed
        let plan: RemovalPipeline.Plan
        switch request.source {
        case .selection(let selection):
            plan = try self.plan(selection, on: frame)
        case .retrying(let ref):
            let old = try load(ref)
            if old.notes.seed == seed { seed &+= 1 }
            plan = try self.plan(retrying: old, on: frame)
        }
        let crop = try await self.crop(request.frame, matching: request.stamp, lens: request.lens, box: plan.box)
        let prepared = try prepare(crop, plan: plan, steps: request.steps, guidance: request.guidance, seed: seed)
        try Task.checkCancellation()
        if case .selection = request.source, let healed = try heal(prepared, faces: request.faces) {
            try Task.checkCancellation()
            _ = try store(healed)
            return healed
        }
        let output = try await run(prepared.job, progress: progress)
        try Task.checkCancellation()
        let patch = try finish(output, prepared: prepared, faces: request.faces)
        _ = try store(patch)
        return patch
    }
}

final class LiveRemovalSteps: RemovalSteps, @unchecked Sendable {
    typealias Engine = (engine: any RemovalEngine, needsModel: Bool)

    private let films: FilmPreviews
    private let patches: PatchStore
    private let makeEngine: @Sendable () -> Engine
    private let selector = ObjectSelector()
    private let lock = NSLock()
    private var made: RemovalQueue?
    private var madeWithoutModel = false
    private var pass = 0
    private var lastSize: (width: Int, height: Int)?
    nonisolated(unsafe) private let defaults: UserDefaults

    init(films: FilmPreviews, library: URL, models: RemoveModelFolders? = nil, defaults: UserDefaults = .standard,
         makeEngine: (@Sendable () -> any RemovalEngine)? = nil) {
        self.films = films
        self.defaults = defaults
        patches = PatchStore(library: library)
        if let makeEngine {
            self.makeEngine = { (makeEngine(), false) }
        } else {
            let support = library.deletingLastPathComponent()
            let folders = models ?? RemoveModelFolders(bundled: MaskModels.bundledDirectory,
                                                       downloaded: support.appendingPathComponent("Models", isDirectory: true))
            self.makeEngine = { LiveRemovalSteps.engine(models: folders, support: support) }
        }
    }

    static let needsModelWords = "Remove’s model is not installed. Download it in Settings, under Remove’s model."
    private static var helper: URL? { Bundle.main.url(forAuxiliaryExecutable: "argent-remove") }
    private static func root(in support: URL) -> URL { support.appendingPathComponent("Remove", isDirectory: true) }

    static func engine(models: RemoveModelFolders, support: URL) -> Engine {
        guard let helper else {
            return (FakeRemovalEngine(state: .absent("This copy of Argent has no Remove helper (argent-remove). Build the app with scripts/build-app.sh.")), false)
        }
        guard let folder = models.model else { return (FakeRemovalEngine(state: .absent(needsModelWords)), true) }
        return (FolderEngine(root: root(in: support), launcher: { root in
            let log = root.appendingPathComponent("argent-remove.log")
            FileManager.default.createFile(atPath: log.path, contents: nil)
            let process = Process()
            process.executableURL = helper
            process.arguments = ["--root", root.path, "--models", folder.path]
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = FileHandle.nullDevice
            process.standardError = (try? FileHandle(forWritingTo: log)) ?? FileHandle.nullDevice
            try process.run()
            return process
        }), false)
    }

    static let deleteCompiledLimit: Duration = .seconds(30)

    /// Deletes the copies Core AI compiled of the downloaded model, 5.6 GB in the helper's cache, before the model itself is
    /// removed. The helper does it (`argent-remove --delete-compiled`): the cache is its process's, and its ledger names the
    /// copies. Returns when it has, or when `deleteCompiledLimit` has passed; with no helper there is nothing compiled.
    static func deleteCompiledCopies(of models: RemoveModelFolders, support: URL) async {
        guard let helper else { return }
        let root = root(in: support)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let process = Process()
        process.executableURL = helper
        process.arguments = ["--root", root.path, "--models", models.downloaded.path, "--delete-compiled"]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let once = ResumeOnce(continuation)
            process.terminationHandler = { _ in once.resume() }
            do { try process.run() } catch {
                once.resume()
                return
            }
            Task {
                try? await Task.sleep(for: deleteCompiledLimit)
                if process.isRunning { process.terminate() }
                once.resume()
            }
        }
    }

    private var queue: RemovalQueue {
        lock.withLock {
            if let made { return made }
            let (engine, needsModel) = makeEngine()
            let queue = RemovalQueue(engine: engine)
            made = queue
            madeWithoutModel = needsModel
            return queue
        }
    }

    func frame(_ frame: Frame, lens: LensSettings) async throws -> RemovalFrame {
        if let held = films.brushPicture(for: frame, lens: lens)?.frame {
            return RemovalFrame(width: held.width, height: held.height, geometry: geometry(for: frame, lens: lens))
        }
        guard let picture = await films.maskInputPicture(frame, lens: lens) else {
            throw RemovalRunFailure.failed("The RAW could not be decoded.")
        }
        return RemovalFrame(width: picture.source.pictureWidth, height: picture.source.pictureHeight, geometry: geometry(for: frame, lens: lens))
    }

    func plan(_ selection: RemovalPipeline.Selection, on frame: RemovalFrame) throws -> RemovalPipeline.Plan {
        try RemovalPipeline.plan(selection, geometry: frame.geometry, frameWidth: frame.width, frameHeight: frame.height)
    }

    func plan(retrying patch: RemovalPatch, on frame: RemovalFrame) throws -> RemovalPipeline.Plan {
        try RemovalPipeline.plan(retrying: patch, frameWidth: frame.width, frameHeight: frame.height)
    }

    func crop(_ frame: Frame, matching stamp: SourceStamp, lens: LensSettings, box: RemovalPatch.Box) async throws -> RemovalPipeline.Crop {
        try await films.removalInput(frame, lens: lens, box: box, matching: stamp)
    }

    func prepare(_ crop: RemovalPipeline.Crop, plan: RemovalPipeline.Plan, steps: Int, guidance: Float, seed: UInt64) throws -> RemovalPipeline.Prepared {
        try RemovalPipeline.prepare(crop, plan: plan, steps: steps, guidance: guidance, seed: seed)
    }

    func run(_ job: RemovalJob, progress: @escaping @Sendable (RemovalQueue.Progress) async -> Void) async throws -> RemovalOutput {
        let (said, saying) = AsyncStream.makeStream(of: RemovalQueue.Progress.self)
        let reader = Task { for await word in said { await progress(word) } }
        defer { saying.finish() }
        lock.withLock { lastSize = (job.width, job.height) }
        do {
            let output = try await queue.run(job) { saying.yield($0) }
            saying.finish()
            await reader.value
            return output
        } catch {
            reader.cancel()
            throw error
        }
    }

    func finish(_ output: RemovalOutput, prepared: RemovalPipeline.Prepared, faces: [FaceMeasure]) throws -> RemovalPatch {
        try RemovalPipeline.finish(output, prepared: prepared, faces: faces)
    }

    func heal(_ prepared: RemovalPipeline.Prepared, faces: [FaceMeasure]) throws -> RemovalPatch? {
        try RemovalPipeline.healed(prepared, faces: faces)
    }

    func store(_ patch: RemovalPatch) throws -> PatchRef { try patches.store(patch) }

    func load(_ ref: PatchRef) throws -> RemovalPatch { try patches.load(ref) }

    static let snapReadyKey = "removeSnapReadyOn"

    /// Asking is what has macOS download Snap's model, and only an ask tells that it is here. So it is asked for ahead of a
    /// person's own use only where this macOS has answered before.
    var hasSnapAnswered: Bool { defaults.string(forKey: Self.snapReadyKey) == MaskModels.osBuild }

    func snapAvailability() async -> ObjectSelector.Availability {
        let availability = await selector.availability()
        if availability == .ready, !hasSnapAnswered { defaults.set(MaskModels.osBuild, forKey: Self.snapReadyKey) }
        return availability
    }

    func snap(_ prompt: ObjectSelector.Prompt, excluded: [CGPoint], on frame: Frame, lens: LensSettings) async throws -> RemovalPipeline.Selection {
        guard let picture = await films.maskInputPicture(frame, lens: lens) else {
            throw RemovalRunFailure.failed("The RAW could not be decoded.")
        }
        let selection = try await selector.select(prompt, excluded: excluded.map { (x: Float($0.x), y: Float($0.y)) }, in: picture.image)
        #if DEBUG
        ReadyProbe.note(.snap)
        #endif
        return selection
    }

    func decoder(for frame: Frame) -> String? { films.decoderChoices.decoderVersion(for: frame) }

    func geometry(for frame: Frame, lens: LensSettings) -> LensGeometry? {
        films.lensCorrection(for: frame, settings: lens)?.geometry
    }

    var engineState: RemovalEngineState { queue.state }

    var needsModel: Bool {
        _ = queue
        return lock.withLock { madeWithoutModel }
    }

    func forgetEngine() async {
        let forgotten = lock.withLock { () -> RemovalQueue? in
            pass += 1
            return made
        }
        guard let queue = forgotten else { return }
        await queue.developWillStart()
        lock.withLock {
            guard made === queue else { return }
            made = nil
            madeWithoutModel = false
        }
        // Kept warm, a queue nobody has any more would load its engine again.
        queue.cool()
        queue.developDidEnd()
    }

    func noteUse() { queue.noteUse() }

    func prepareSize(width: Int, height: Int) {
        lock.withLock { lastSize = (width, height) }
        queue.prepare(width: width, height: height)
    }

    /// The size of the last selection, since the engine holds one size at a time and warming another would take that one away.
    /// Before there is one, the size of everything up to 256 pixels long: `cropBox` gives it 128 around, and 512 at least.
    static func likeliestSize(after last: (width: Int, height: Int)?) -> (width: Int, height: Int) {
        last ?? (RemovalPatch.shortSide, RemovalPatch.shortSide)
    }

    var warmPass: Int { lock.withLock { pass } }

    private func warmQueue(compiles: Bool, pass mine: Int) {
        guard warmPass == mine else { return }
        let queue = queue
        // Asked and warmed under the lock `cool` and `forgetEngine` begin with, so that it comes wholly before or not at all.
        lock.withLock {
            guard pass == mine, made === queue else { return }
            if case .absent = queue.state { return }
            queue.warm(size: compiles ? Self.likeliestSize(after: lastSize) : nil)
        }
    }

    func warmModels(compiles: Bool, pass: Int) async {
        warmQueue(compiles: compiles, pass: pass)
        guard hasSnapAnswered, let blank = Self.blank else { return }
        await warmSnap(in: blank)
    }

    private func warmSnap(in picture: CGImage) async {
        guard await selector.warm(in: picture) else { return }
        #if DEBUG
        ReadyProbe.note(.snap)
        #endif
    }

    func warm(for frame: Frame, lens: LensSettings, pass: Int) async {
        warmQueue(compiles: true, pass: pass)
        guard let picture = await films.maskInputPicture(frame, lens: lens, priority: .veryLow, ahead: true), !Task.isCancelled else { return }
        if hasSnapAnswered { await warmSnap(in: picture.image) }
    }

    /// Under the lock a warming holds, so that one decided on before this comes wholly before it or not at all.
    func cool() {
        lock.withLock {
            pass += 1
            made?.cool()
        }
    }

    func unloadForMemory() { lock.withLock { made }?.unloadForMemory() }

    private static let blank: CGImage? = {
        let side = 512
        return CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                         bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)?.makeImage()
    }()

    func developWillStart() async { await lock.withLock { made }?.developWillStart() }

    func developDidEnd() { lock.withLock { made }?.developDidEnd() }
}

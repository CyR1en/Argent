import ArgentCore
import ArgentRoll
import CoreGraphics
import Foundation

/// What a removal's plan needs to know of its frame: the full-size upright decode's size, and the corrected picture's geometry, `nil`
/// where the lens stage does not warp (`RemovalPipeline.plan`).
struct RemovalFrame: Sendable, Equatable {
    var width: Int
    var height: Int
    var geometry: LensGeometry?
}

/// The steps of a removal, from a selection to a stored patch, and the queue's rules around them (docs/remove-plan.md, sections 4.4
/// and 4.5). The model (`RollModel+Remove.swift`) decides what is asked, in what order and what becomes of the result; these do
/// the work. The app's are `LiveRemovalSteps`, over the pipeline, the previews, the queue, the patch store and the segmenter; a
/// suite gives its own, so the model's rules are tested with no decode, no model and no file.
///
/// Safe to call from any thread: the model calls the pure steps off the main actor.
protocol RemovalSteps: Sendable {
    /// The frame as `lens` corrects it. Throws when its raw cannot be decoded now.
    func frame(_ frame: Frame, lens: LensSettings) async throws -> RemovalFrame
    func plan(_ selection: RemovalPipeline.Selection, on frame: RemovalFrame) throws -> RemovalPipeline.Plan
    /// The plan of a removal made again: its patch's own object over its own box.
    func plan(retrying patch: RemovalPatch, on frame: RemovalFrame) throws -> RemovalPipeline.Plan
    /// The decode over `box` with `lens`'s removals composited: `lens` holds only the removals made before the one being made.
    func crop(_ frame: Frame, matching stamp: SourceStamp, lens: LensSettings, box: RemovalPatch.Box) async throws -> RemovalPipeline.Crop
    func prepare(_ crop: RemovalPipeline.Crop, plan: RemovalPipeline.Plan, steps: Int, guidance: Float, seed: UInt64) throws -> RemovalPipeline.Prepared
    /// Runs the job in the queue. `progress` returns once the row says it, so a caption is never behind its run. Cancelling the task
    /// takes the job out of the queue or stops it between two steps.
    func run(_ job: RemovalJob, progress: @escaping @Sendable (RemovalQueue.Progress) async -> Void) async throws -> RemovalOutput
    func finish(_ output: RemovalOutput, prepared: RemovalPipeline.Prepared, faces: [FaceMeasure]) throws -> RemovalPatch
    /// The patch made with no model, where what is round the selection is smooth, or `nil` where the model must draw it
    /// (`RemovalPipeline.healed`).
    func heal(_ prepared: RemovalPipeline.Prepared, faces: [FaceMeasure]) throws -> RemovalPatch?
    /// Returns once the patch is on the disk and flushed: only then does a record name it.
    func store(_ patch: RemovalPatch) throws -> PatchRef
    func load(_ ref: PatchRef) throws -> RemovalPatch

    /// Whether this Mac can snap a stroke to the object under it.
    func snapAvailability() async -> ObjectSelector.Availability
    /// The object under `prompt` in the frame as `lens` shows it, earlier removals composited.
    func snap(_ prompt: ObjectSelector.Prompt, excluded: [CGPoint], on frame: Frame, lens: LensSettings) async throws -> RemovalPipeline.Selection

    /// The decoder the frame's decodes come from now, as a patch's notes record it; `nil` when it cannot be told.
    func decoder(for frame: Frame) -> String?
    /// The corrected picture's geometry for `lens`, without a decode; `nil` where there is no warp to carry an outline through.
    func geometry(for frame: Frame, lens: LensSettings) -> LensGeometry?

    var engineState: RemovalEngineState { get }
    /// Whether there is no engine because Remove's model is not installed: Return then offers its download
    /// (`RollModel.showRemoveModel`) and does not say that a removal failed.
    var needsModel: Bool { get }
    /// Remove's model was installed, or is about to be removed: the engine made for what was there is let go, its process
    /// gone before this returns, and the next use looks for the model again.
    func forgetEngine() async
    /// The Remove tab opened on a frame, or a stroke began.
    func noteUse()
    /// Something is selected whose job will have this working size (`RemovalQueue.prepare`): the bundled model compiles for a
    /// size at its first call with it, seven to ten seconds, and does it now, while the selection is still being looked at.
    func prepareSize(width: Int, height: Int)
    /// Returns once the model's memory is back, before a develop's gate reads the footprint.
    func developWillStart() async
    func developDidEnd()
}

extension RemovalSteps {
    var needsModel: Bool { false }
    func forgetEngine() async {}
    func prepareSize(width: Int, height: Int) {}
    func heal(_ prepared: RemovalPipeline.Prepared, faces: [FaceMeasure]) throws -> RemovalPatch? { nil }
}

/// One run of the model for a frame, as the model asks for it.
struct RemovalRequest: Sendable {
    enum Source: Sendable {
        case selection(RemovalPipeline.Selection)
        /// Try Again and Better: the removal's patch as it is now.
        case retrying(PatchRef)
    }

    var frame: Frame
    var stamp: SourceStamp
    /// The frame's lens settings as it is shown now: the picture the selection was made on, whose decode the frame view may hold.
    var shown: LensSettings
    /// The frame's lens settings with only the removals made before this one.
    var lens: LensSettings
    var source: Source
    var steps: Int
    var guidance: Float
    var seed: UInt64
    /// The frame's faces as its measurement found them, for the note of a face redrawn.
    var faces: [FaceMeasure]
}

extension RemovalSteps {
    /// A request, through every step to a patch in the store. Off the main actor: the plan, the job and the patch are each a pass
    /// over the crop's pixels.
    func patch(for request: RemovalRequest, progress: @escaping @Sendable (RemovalQueue.Progress) async -> Void) async throws -> RemovalPatch {
        // A removal changes neither the picture's size nor its geometry, so they are asked of the picture as shown, which costs
        // no decode where the frame view holds one.
        let frame = try await self.frame(request.frame, lens: request.shown)
        try Task.checkCancellation()
        var seed = request.seed
        let plan: RemovalPipeline.Plan
        switch request.source {
        case .selection(let selection):
            plan = try self.plan(selection, on: frame)
        case .retrying(let ref):
            let old = try load(ref)
            // Try Again is another roll of the dice: never the seed that drew what is there.
            if old.notes.seed == seed { seed &+= 1 }
            plan = try self.plan(retrying: old, on: frame)
        }
        let crop = try await self.crop(request.frame, matching: request.stamp, lens: request.lens, box: plan.box)
        let prepared = try prepare(crop, plan: plan, steps: request.steps, guidance: request.guidance, seed: seed)
        try Task.checkCancellation()
        // A new removal in smooth surroundings, a speck of dust on a sky, is filled from them with no model. Try Again and
        // Better ask the model, so a fill that is wrong has a way out. It goes round the queue: it waits for no develop
        // and for no other removal, and says nothing of its progress, which is a quarter of a second at the largest size.
        if case .selection = request.source, let healed = try heal(prepared, faces: request.faces) {
            // A removal cancelled meanwhile leaves no file behind.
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

/// The app's steps: the base's pieces, each called as its package built it.
final class LiveRemovalSteps: RemovalSteps, @unchecked Sendable {
    /// What removals run on, and whether it is no engine for want of the model.
    typealias Engine = (engine: any RemovalEngine, needsModel: Bool)

    private let films: FilmPreviews
    private let patches: PatchStore
    private let makeEngine: @Sendable () -> Engine
    private let selector = ObjectSelector()
    private let lock = NSLock()
    private var made: RemovalQueue?
    /// The engine `made` holds is none, for want of the model.
    private var madeWithoutModel = false

    /// - Parameters:
    ///   - models: where Remove's model is looked for; the app's own `Models` and the downloads' beside `library` when `nil`.
    ///   - makeEngine: a suite's engine, in place of the helper.
    init(films: FilmPreviews, library: URL, models: RemoveModelFolders? = nil, makeEngine: (@Sendable () -> any RemovalEngine)? = nil) {
        self.films = films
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

    /// What Return says where Remove's model is not installed and its download cannot be offered.
    static let needsModelWords = "Remove’s model is not installed. Download it in Settings, under Remove’s model."
    /// Remove's helper in the bundle: `Contents/MacOS/argent-remove`.
    private static var helper: URL? { Bundle.main.url(forAuxiliaryExecutable: "argent-remove") }
    /// The folder the helper serves, in the app's Application Support `support`: its jobs, its state and its ledger of compiled copies.
    private static func root(in support: URL) -> URL { support.appendingPathComponent("Remove", isDirectory: true) }

    /// The engine removals run on: the helper in the bundle, started on `Remove` in the app's Application Support when the model is
    /// wanted and gone when it is not, on the model wherever it is whole: the app's own `Contents/Resources/Models`, or the
    /// downloads' folder (`RemoveModelFolders`). With no model there is no engine, and Return offers the model's download; a
    /// bundle with no helper has none either, and Return says so.
    static func engine(models: RemoveModelFolders, support: URL) -> Engine {
        guard let helper else {
            return (FakeRemovalEngine(state: .absent("This copy of Argent has no Remove helper (argent-remove). Build the app with scripts/build-app.sh.")), false)
        }
        guard let folder = models.model else { return (FakeRemovalEngine(state: .absent(needsModelWords)), true) }
        return (FolderEngine(root: root(in: support), launcher: { root in
            // The helper inherits the app's sandbox and container. Its own lines, which say its times and its footprint, go to a
            // log beside its folder, begun again at each start.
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

    /// How long the helper is given to delete its compiled copies before the model's files go without it.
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

    /// The queue, made on first use and never at launch: making it is what looks for the engine.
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
        // The frame view's decode says the picture's size for nothing; without one, the picture smart masks are given does.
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
        // The queue reports from its own threads and does not wait; one reader gives the row its words in the order they were said.
        let (said, saying) = AsyncStream.makeStream(of: RemovalQueue.Progress.self)
        let reader = Task { for await word in said { await progress(word) } }
        defer { saying.finish() }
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

    func snapAvailability() async -> ObjectSelector.Availability { await selector.availability() }

    func snap(_ prompt: ObjectSelector.Prompt, excluded: [CGPoint], on frame: Frame, lens: LensSettings) async throws -> RemovalPipeline.Selection {
        guard let picture = await films.maskInputPicture(frame, lens: lens) else {
            throw RemovalRunFailure.failed("The RAW could not be decoded.")
        }
        return try await selector.select(prompt, excluded: excluded.map { (x: Float($0.x), y: Float($0.y)) }, in: picture.image)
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

    /// The queue goes with its engine, whose process has ended when this returns: the next use makes both again, on the model
    /// as it is then. Nothing is made here: a session that removed nothing has no queue to forget.
    ///
    /// The queue is held while its engine goes, as for a develop, and forgotten only then: no second helper is started on the
    /// folder while the first is still leaving it. A removal asked of it meanwhile is not left waiting on a queue that is
    /// gone: let go, it runs on the engine that was, and its row says what that engine says.
    func forgetEngine() async {
        guard let queue = lock.withLock({ made }) else { return }
        await queue.developWillStart()
        lock.withLock {
            guard made === queue else { return }
            made = nil
            madeWithoutModel = false
        }
        queue.developDidEnd()
    }

    func noteUse() { queue.noteUse() }

    func prepareSize(width: Int, height: Int) { queue.prepare(width: width, height: height) }

    // A develop never makes the queue: a session that removed nothing has no model to send away.
    func developWillStart() async { await lock.withLock { made }?.developWillStart() }

    func developDidEnd() { lock.withLock { made }?.developDidEnd() }
}

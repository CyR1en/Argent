import ArgentCore
import Foundation
import Synchronization
import Testing
@testable import ArgentRoll

final class FakeSmartEngine: SmartMaskEngine, @unchecked Sendable {
    let lock = NSLock()
    var answers: [SmartKind: SmartResult] = [:]
    var failure: (any Error)?
    var finds: [SmartKind] = []
    var running = 0, mostRunning = 0
    var unloads = 0
    var skyLoaded = false
    var pictures = 0
    var holdsPictures = false
    var picturesLetGo: [String] = []
    var holds = false
    var releasesModels = false
    private var held: [CheckedContinuation<Void, Never>] = []
    var stages: [SmartStage] = [.finding]
    var warmSteps = 3, stepsTaken = 0, stepsRunning = 0
    var holdsWarmSteps = false
    private var heldSteps: [CheckedContinuation<Void, Never>] = []
    private var warmStopped: (@Sendable () -> Bool)?
    var isWarmingStopped: Bool { lock.withLock { warmStopped }?() == true }

    func availability(of kind: SmartKind) -> SmartAvailability { .available }
    var pins: SmartModelPins { SmartModelPins() }

    func picture(of frame: Frame, lens: LensSettings, stopped: @escaping @Sendable () -> Bool) async -> SmartPictureHandle? {
        lock.withLock { pictures += 1 }
        while lock.withLock({ holdsPictures }) {
            if Task.isCancelled || stopped() {
                lock.withLock { picturesLetGo.append(frame.url.lastPathComponent) }
                return nil
            }
            try? await Task.sleep(for: .milliseconds(2))
        }
        return SmartPictureHandle(frame: frame.url, content: 0)
    }

    func find(_ kind: SmartKind, on picture: SmartPictureHandle, frame: Frame, sourceSHA256: String,
              stage: @escaping @Sendable (SmartStage) -> Void) async throws -> (SmartResult, MaskFrame) {
        lock.withLock {
            finds.append(kind)
            running += 1
            mostRunning = max(mostRunning, running)
            if kind == .sky { skyLoaded = true }
        }
        defer { lock.withLock { running -= 1 } }
        for next in lock.withLock({ stages }) { stage(next) }
        if lock.withLock({ holds }) { await withCheckedContinuation { continuation in lock.withLock { held.append(continuation) } } }
        if let failure = lock.withLock({ failure }) { throw failure }
        let answer = lock.withLock { answers[kind] } ?? .seed(Self.seed(kind))
        return (answer, try Self.maskFrame())
    }

    func unloadSky() async -> Bool {
        lock.withLock {
            defer { skyLoaded = false }
            if skyLoaded { unloads += 1 }
            return skyLoaded
        }
    }

    func releasePictures() {}

    func takeReleasedModels() -> Bool { lock.withLock { releasesModels } }

    func warm(stopped: @escaping @Sendable () -> Bool, giveWay: @escaping @Sendable () async -> Void) async {
        lock.withLock { warmStopped = stopped }
        for _ in 0..<lock.withLock({ skyLoaded ? 0 : warmSteps }) {
            await giveWay()
            guard !stopped() else { return }
            lock.withLock {
                stepsTaken += 1
                stepsRunning += 1
            }
            if lock.withLock({ holdsWarmSteps }) { await withCheckedContinuation { continuation in lock.withLock { heldSteps.append(continuation) } } }
            lock.withLock {
                stepsRunning -= 1
                skyLoaded = true
            }
        }
    }

    func releaseStep() {
        let waiting = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            defer { heldSteps = [] }
            return heldSteps
        }
        for continuation in waiting { continuation.resume() }
    }

    var heldStepCount: Int { lock.withLock { heldSteps.count } }
    var steps: (taken: Int, running: Int) { lock.withLock { (stepsTaken, stepsRunning) } }

    func release() {
        let waiting = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            defer { held = [] }
            return held
        }
        for continuation in waiting { continuation.resume() }
    }

    var heldCount: Int { lock.withLock { held.count } }

    static func maskFrame() throws -> MaskFrame { try MaskFrame(orientation: 1, width: 7008, height: 4672, decoder: .raw9, lensCorrection: true) }

    static func provenance(_ kind: SmartKind, engine: String? = nil, revision: String = "1", parameters: [String: String] = [:]) -> RasterProvenance {
        RasterProvenance(engine: engine ?? (kind == .sky ? "coreai:test" : kind == .person ? AppleSegmentation.personEngine : AppleSegmentation.subjectEngine),
                         engineRevision: revision, parameters: parameters, operatingSystem: "test", app: "test",
                         input: .init(kind: "neutral-print", width: 2560, height: 1707, colorSpace: "sRGB", sourceSHA256: String(repeating: "0", count: 64)),
                         created: Date(timeIntervalSince1970: 0))
    }

    static func seed(_ kind: SmartKind, value: UInt8 = 255) -> SmartSeed {
        var plane = [UInt8](repeating: 0, count: 32 * 32)
        for y in 0..<32 { for x in 0..<16 { plane[y * 32 + x] = value } }
        plane[1] = UInt8(SmartKind.allCases.firstIndex(of: kind)! + 1)
        return SmartSeed(kind: kind, raster: try! MaskRaster(width: 32, height: 32, plane: plane), provenance: provenance(kind))
    }
}

@Suite(.serialized) struct MaskInferenceTests {
    private func frame(_ name: String = "DSC1.ARW") throws -> (Frame, URL) {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("argent-mask-inference-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent(name)
        try Data([1, 2, 3]).write(to: url)
        return (Frame(id: 0, url: url, info: ARWFrameInfo()), folder)
    }

    private final class Stages: @unchecked Sendable {
        let lock = NSLock()
        var seen: [SmartStage] = []
        func add(_ stage: SmartStage) { lock.withLock { seen.append(stage) } }
        var all: [SmartStage] { lock.withLock { seen } }
    }

    @Test func aClickFindsItsSelectionAndSaysWhereItStandsFromTheStart() async throws {
        let (frame, folder) = try frame()
        defer { try? FileManager.default.removeItem(at: folder) }
        let engine = FakeSmartEngine(), queue = MaskInference(engine: engine, turns: DecodeTurns())
        let stages = Stages()
        let asked = queue.ask(.sky, on: frame, sourceSHA256: "abc", lens: .default) { stages.add($0) }
        #expect(stages.all.first == .queued)
        let outcome = await asked.outcome.value
        guard case .found(let seed, let maskFrame) = outcome else { Issue.record("\(outcome)"); return }
        #expect(seed.kind == .sky && maskFrame.width == 7008)
        #expect(stages.all.contains(.reading) && stages.all.contains(.finding))
        #expect(queue.statistics.runs == 1)
    }

    @Test func asksOfOneFrameAndKindJoinAndBackgroundIsSubjectsRun() async throws {
        let (frame, folder) = try frame()
        defer { try? FileManager.default.removeItem(at: folder) }
        let engine = FakeSmartEngine()
        engine.holds = true
        let queue = MaskInference(engine: engine, turns: DecodeTurns())
        let first = queue.ask(.subject, on: frame, sourceSHA256: "abc", lens: .default)
        let second = queue.ask(.subject, on: frame, sourceSHA256: "abc", lens: .default)
        let background = queue.ask(.background, on: frame, sourceSHA256: "abc", lens: .default)
        while engine.heldCount == 0 { await Task.yield() }
        let deadline = Date().addingTimeInterval(5)
        while queue.statistics.joined < 2, Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        engine.lock.withLock { engine.holds = false }
        engine.release()
        let a = await first.outcome.value, b = await second.outcome.value, c = await background.outcome.value
        guard case .found(let subject, _) = a, case .found(let again, _) = b, case .found(let inverse, _) = c else {
            Issue.record("\(a) \(b) \(c)"); return
        }
        #expect(engine.finds == [.subject])
        #expect(subject.raster == again.raster && inverse.raster == subject.raster)
        #expect(inverse.kind == .background && subject.kind == .subject)
        #expect(queue.statistics.runs == 1 && queue.statistics.joined == 2)
        let later = await queue.ask(.background, on: frame, sourceSHA256: "abc", lens: .default).outcome.value
        guard case .found(let kept, _) = later else { Issue.record("\(later)"); return }
        #expect(kept.raster == subject.raster && kept.kind == .background && queue.statistics.kept == 1)
        #expect(engine.finds == [.subject])
    }

    @Test func oneSelectionRunsAtATimeAndAFrameSwitchKeepsEachToItsFrame() async throws {
        let (one, folder) = try frame("DSC1.ARW"), (two, folder2) = try frame("DSC2.ARW")
        defer { try? FileManager.default.removeItem(at: folder); try? FileManager.default.removeItem(at: folder2) }
        let engine = FakeSmartEngine(), queue = MaskInference(engine: engine, turns: DecodeTurns())
        engine.answers = [.person: .seed(FakeSmartEngine.seed(.person, value: 200))]
        let sky = queue.ask(.sky, on: one, sourceSHA256: "one", lens: .default), person = queue.ask(.person, on: two, sourceSHA256: "two", lens: .default)
        let a = await sky.outcome.value, b = await person.outcome.value
        guard case .found(let skySeed, _) = a, case .found(let personSeed, _) = b else { Issue.record("\(a) \(b)"); return }
        #expect(skySeed.kind == .sky && personSeed.kind == .person && skySeed.raster != personSeed.raster)
        #expect(engine.mostRunning == 1)
    }

    @Test func aCancelledAskIsLetGoAndItsRunStops() async throws {
        let (frame, folder) = try frame()
        defer { try? FileManager.default.removeItem(at: folder) }
        let engine = FakeSmartEngine()
        engine.holds = true
        let queue = MaskInference(engine: engine, turns: DecodeTurns())
        let running = queue.ask(.sky, on: frame, sourceSHA256: "abc", lens: .default)
        while engine.heldCount == 0 { await Task.yield() }
        let queued = queue.ask(.person, on: frame, sourceSHA256: "abc", lens: .default)
        queue.cancel(queued.ticket)
        queue.cancel(running.ticket)
        #expect(!queue.isRunning(on: frame.url))
        engine.release()
        #expect(await running.outcome.value == .cancelled)
        #expect(await queued.outcome.value == .cancelled)
        await queue.waitUntilIdle()
        #expect(engine.finds == [.sky])
        engine.holds = false
        guard case .found = await queue.ask(.sky, on: frame, sourceSHA256: "abc", lens: .default).outcome.value else { Issue.record("not found"); return }
        #expect(engine.finds == [.sky, .sky])
    }

    @Test(arguments: [false, true])
    func cancellingAJoinedAskReturnsBeforeTheSharedInferenceFinishes(byTicket: Bool) async throws {
        let (frame, folder) = try frame()
        defer { try? FileManager.default.removeItem(at: folder) }
        let engine = FakeSmartEngine(), queue = MaskInference(engine: engine, turns: DecodeTurns())
        engine.holds = true
        defer {
            engine.lock.withLock { engine.holds = false }
            engine.release()
        }
        let remaining = queue.ask(.subject, on: frame, sourceSHA256: "abc", lens: .default)
        let startDeadline = ContinuousClock.now + .seconds(5)
        while engine.heldCount == 0, ContinuousClock.now < startDeadline { try await Task.sleep(for: .milliseconds(10)) }
        try #require(engine.heldCount == 1)

        let joined = queue.ask(.background, on: frame, sourceSHA256: "abc", lens: .default)
        defer { joined.outcome.cancel() }
        let joinDeadline = ContinuousClock.now + .seconds(5)
        while queue.statistics.joined == 0, ContinuousClock.now < joinDeadline { try await Task.sleep(for: .milliseconds(10)) }
        try #require(queue.statistics.joined == 1)

        let answer = Mutex<SmartOutcome?>(nil)
        let observer = Task {
            let outcome = await joined.outcome.value
            answer.withLock { $0 = outcome }
        }
        if byTicket { queue.cancel(joined.ticket) } else { joined.outcome.cancel() }

        let cancelDeadline = ContinuousClock.now + .seconds(5)
        while answer.withLock({ $0 == nil }), ContinuousClock.now < cancelDeadline { try await Task.sleep(for: .milliseconds(10)) }
        try #require(answer.withLock { $0 } == .cancelled, "The request should return before inference is released")
        #expect(engine.heldCount == 1)
        #expect(queue.isRunning(on: frame.url))

        engine.release()
        await observer.value
        let maskFrame = try FakeSmartEngine.maskFrame()
        #expect(await remaining.outcome.value == .found(FakeSmartEngine.seed(.subject), maskFrame))
        #expect(engine.lock.withLock { engine.finds } == [.subject])
    }

    @Test func nothingFoundAndAFailureAreAnswersAndAFailureIsNotKept() async throws {
        let (frame, folder) = try frame()
        defer { try? FileManager.default.removeItem(at: folder) }
        let engine = FakeSmartEngine(), queue = MaskInference(engine: engine, turns: DecodeTurns())
        engine.answers = [.person: .nothingFound(.person, FakeSmartEngine.provenance(.person))]
        guard case .nothingFound(.person, _, _) = await queue.ask(.person, on: frame, sourceSHA256: "abc", lens: .default).outcome.value else {
            Issue.record("expected nothing found"); return
        }
        engine.failure = MaskError.invalid("Vision failed")
        guard case .failed(let why) = await queue.ask(.subject, on: frame, sourceSHA256: "abc", lens: .default).outcome.value else {
            Issue.record("expected a failure"); return
        }
        #expect(why.contains("Vision failed"))
        engine.failure = nil
        guard case .found = await queue.ask(.subject, on: frame, sourceSHA256: "abc", lens: .default).outcome.value else { Issue.record("not found"); return }
        #expect(engine.finds == [.person, .subject, .subject])
    }

    @Test func aDevelopsFrameGoesFirstAndTheSelectionSaysItWaits() async throws {
        let (frame, folder) = try frame()
        defer { try? FileManager.default.removeItem(at: folder) }
        let engine = FakeSmartEngine(), turns = DecodeTurns(), queue = MaskInference(engine: engine, turns: turns)
        turns.isDevelopRunning = true
        #expect(turns.admitFrame(fits: { _ in true }, stopped: { false }) == false)
        let stages = Stages()
        let asked = queue.ask(.subject, on: frame, sourceSHA256: "abc", lens: .default) { stages.add($0) }
        let deadline = Date().addingTimeInterval(5)
        while !stages.all.contains(.waitingForDevelop), Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(stages.all.contains(.waitingForDevelop))
        #expect(engine.finds.isEmpty)
        turns.frameLeft()
        guard case .found = await asked.outcome.value else { Issue.record("not found"); return }
        #expect(engine.finds == [.subject])
        engine.holds = true
        let sky = queue.ask(.sky, on: frame, sourceSHA256: "abc", lens: .default)
        while engine.heldCount == 0 { await Task.yield() }
        #expect(turns.counts.previewsRunning == 1)
        engine.release()
        _ = await sky.outcome.value
        turns.isDevelopRunning = false
    }

    @Test func theSkyModelGoesWithTheTabAndBeforeADevelop() async throws {
        let (frame, folder) = try frame()
        defer { try? FileManager.default.removeItem(at: folder) }
        let engine = FakeSmartEngine(), turns = DecodeTurns(), queue = MaskInference(engine: engine, turns: turns)
        queue.tabOpened()
        queue.tabShows(frame, lens: .default)
        _ = await queue.ask(.sky, on: frame, sourceSHA256: "abc", lens: .default).outcome.value
        await queue.waitUntilIdle()
        #expect(engine.skyLoaded && engine.unloads == 0)
        queue.tabOpened()
        queue.tabClosed()
        await queue.waitUntilIdle()
        #expect(engine.skyLoaded && engine.unloads == 0 && queue.isTabOpen)
        queue.tabClosed()
        await queue.waitUntilIdle()
        #expect(!engine.skyLoaded && engine.unloads == 1)
        queue.forget(frame.url)
        _ = await queue.ask(.sky, on: frame, sourceSHA256: "abc", lens: .default).outcome.value
        #expect(!engine.skyLoaded && engine.unloads == 2)
        queue.tabOpened()
        queue.forget(frame.url)
        _ = await queue.ask(.sky, on: frame, sourceSHA256: "abc", lens: .default).outcome.value
        #expect(engine.skyLoaded)
        queue.developWillStart()
        await queue.waitUntilIdle()
        #expect(!engine.skyLoaded && engine.unloads == 3)
        turns.isDevelopRunning = true
        queue.forget(frame.url)
        _ = await queue.ask(.sky, on: frame, sourceSHA256: "abc", lens: .default).outcome.value
        #expect(!engine.skyLoaded && engine.unloads == 4)
        turns.isDevelopRunning = false
        #expect(queue.statistics.unloads == 4)
    }

    @Test func thePictureMadeAheadGoesWithItsFrame() async throws {
        let (first, folder) = try frame()
        defer { try? FileManager.default.removeItem(at: folder) }
        let second = Frame(id: 1, url: folder.appendingPathComponent("DSC2.ARW"), info: ARWFrameInfo())
        let third = Frame(id: 2, url: folder.appendingPathComponent("DSC3.ARW"), info: ARWFrameInfo())
        let engine = FakeSmartEngine(), queue = MaskInference(engine: engine, turns: DecodeTurns())
        engine.holdsPictures = true
        func settled(_ condition: @Sendable () -> Bool) async {
            let deadline = Date().addingTimeInterval(5)
            while !condition(), Date() < deadline { try? await Task.sleep(for: .milliseconds(2)) }
        }
        queue.tabOpened()
        queue.tabShows(first, lens: .default)
        await settled { engine.lock.withLock { engine.pictures } == 1 }
        queue.tabShows(first, lens: .default)
        try await Task.sleep(for: .milliseconds(20))
        #expect(engine.lock.withLock { engine.pictures } == 1 && engine.lock.withLock { engine.picturesLetGo }.isEmpty)
        queue.tabShows(second, lens: .default)
        await settled { engine.lock.withLock { engine.picturesLetGo } == ["DSC1.ARW"] }
        #expect(engine.lock.withLock { engine.picturesLetGo } == ["DSC1.ARW"], "the frame left is let go, and the one shown is not")
        queue.tabShows(third, lens: .default)
        await settled { engine.lock.withLock { engine.picturesLetGo }.count == 2 }
        #expect(engine.lock.withLock { engine.picturesLetGo } == ["DSC1.ARW", "DSC2.ARW"])
        queue.tabClosed()
        await settled { engine.lock.withLock { engine.picturesLetGo }.count == 3 }
        #expect(engine.lock.withLock { engine.picturesLetGo } == ["DSC1.ARW", "DSC2.ARW", "DSC3.ARW"] && !queue.isTabOpen)
        engine.lock.withLock { engine.holdsPictures = false }
        queue.tabOpened()
        queue.tabShows(first, lens: .default)
        await settled { engine.lock.withLock { engine.pictures } == 4 }
        try await Task.sleep(for: .milliseconds(20))
        #expect(engine.lock.withLock { engine.picturesLetGo }.count == 3 && engine.lock.withLock { engine.pictures } == 4)
        engine.lock.withLock { engine.holdsPictures = true }
        queue.tabShows(second, lens: .default)
        await settled { engine.lock.withLock { engine.pictures } == 5 }
        queue.developWillStart()
        await settled { engine.lock.withLock { engine.picturesLetGo }.count == 4 }
        #expect(engine.lock.withLock { engine.picturesLetGo }.last == "DSC2.ARW" && queue.isTabOpen)
        queue.tabClosed()
        await queue.waitUntilIdle()
    }

    @Test func aPictureNobodyAskedForIsMadeOnlyWhileTheModelsAreHeldForIt() async throws {
        let (frame, folder) = try frame()
        defer { try? FileManager.default.removeItem(at: folder) }
        let engine = FakeSmartEngine(), queue = MaskInference(engine: engine, turns: DecodeTurns())
        engine.holdsPictures = true
        let other = try LensSettings(arguments: "distortion=off")
        @Sendable func letGo() -> Int { engine.lock.withLock { engine.picturesLetGo }.count }
        @Sendable func made() -> Int { engine.lock.withLock { engine.pictures } }
        queue.readyPicture(frame, lens: .default)
        try await Task.sleep(for: .milliseconds(20))
        #expect(made() == 0, "work that was on its way when all was let go")

        queue.holdAhead()
        queue.readyPicture(frame, lens: .default)
        try await until { made() == 1 }
        queue.readyPicture(frame, lens: .default)
        queue.readyPicture(frame, lens: other)
        try await until { made() == 2 && letGo() == 1 }

        queue.tabOpened()
        queue.unloadForMemory()
        try await until { letGo() == 2 }
        queue.tabShows(frame, lens: other)
        try await until { made() == 3 }
        queue.unloadForMemory()
        queue.releaseAhead()
        try await Task.sleep(for: .milliseconds(20))
        #expect(letGo() == 2, "the open tab's own picture is wanted")
        queue.tabClosed()
        try await until { letGo() == 3 }
        await queue.waitUntilIdle()
    }

    /// The one that gives up and the one that comes may meet anywhere, and what the one that comes asked for stays.
    @Test func aCallToWarmGivenUpTakesNothingFromTheNext() async throws {
        let engine = FakeSmartEngine(), queue = MaskInference(engine: engine, turns: DecodeTurns())
        for round in 0..<300 {
            let given = Task { await queue.warm() }
            if round % 3 > 0 { await Task.yield() }
            async let cancelled: Void = Task.detached { given.cancel() }.value
            async let next: Void = Task.detached { await queue.warm() }.value
            _ = await (cancelled, next)
            await given.value
            await queue.waitUntilIdle()
            try #require(engine.lock.withLock { engine.skyLoaded }, "round \(round)")
            queue.cool()
            await queue.waitUntilIdle()
            try #require(!engine.lock.withLock { engine.skyLoaded }, "round \(round)")
        }
    }

    @Test func aSubjectClickThatLoadedAModelSettlesAndNoOtherDoes() async throws {
        let (frame, folder) = try frame()
        defer { try? FileManager.default.removeItem(at: folder) }
        let engine = FakeSmartEngine(), turns = DecodeTurns(), queue = MaskInference(engine: engine, turns: turns)
        engine.releasesModels = true
        _ = await queue.ask(.subject, on: frame, sourceSHA256: "abc", lens: .default).outcome.value
        #expect(queue.statistics.unloads == 1, "the settle ran after a Subject click that loaded models")
        queue.forget(frame.url)
        _ = await queue.ask(.background, on: frame, sourceSHA256: "abc", lens: .default).outcome.value
        #expect(queue.statistics.unloads == 2, "Background is Subject's run, and settles too")
        queue.forget(frame.url)
        _ = await queue.ask(.person, on: frame, sourceSHA256: "abc", lens: .default).outcome.value
        #expect(queue.statistics.unloads == 2)
        engine.releasesModels = false
        queue.forget(frame.url)
        _ = await queue.ask(.subject, on: frame, sourceSHA256: "abc", lens: .default).outcome.value
        #expect(queue.statistics.unloads == 2)
    }

    private func until(_ condition: @Sendable () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(2)) }
        try #require(condition())
    }

    @Test func whatIsWarmStaysThroughTheTabAndGoesWhenItIsCooled() async throws {
        let (frame, folder) = try frame()
        defer { try? FileManager.default.removeItem(at: folder) }
        let engine = FakeSmartEngine(), queue = MaskInference(engine: engine, turns: DecodeTurns())
        await queue.warm()
        #expect(engine.skyLoaded && engine.steps.taken == 3)
        await queue.warm()
        #expect(engine.steps.taken == 3)
        _ = await queue.ask(.sky, on: frame, sourceSHA256: "abc", lens: .default).outcome.value
        #expect(engine.skyLoaded, "a click with no tab open leaves a warm model where it is")
        queue.tabOpened()
        queue.tabClosed()
        await queue.waitUntilIdle()
        #expect(engine.skyLoaded && engine.unloads == 0)
        queue.tabOpened()
        queue.cool()
        await queue.waitUntilIdle()
        #expect(engine.skyLoaded, "the tab still needs it")
        queue.tabClosed()
        await queue.waitUntilIdle()
        #expect(!engine.skyLoaded && engine.unloads == 1)
        await queue.warm()
        queue.cool()
        queue.cool()
        await queue.waitUntilIdle()
        #expect(!engine.skyLoaded && engine.unloads == 2 && queue.statistics.unloads == 2)
    }

    @Test func memoryThatIsWantedTakesTheModelsUnderAnOpenTab() async throws {
        let (frame, folder) = try frame()
        defer { try? FileManager.default.removeItem(at: folder) }
        let engine = FakeSmartEngine(), queue = MaskInference(engine: engine, turns: DecodeTurns())
        queue.holdAhead()
        queue.tabOpened()
        await queue.warm()
        #expect(engine.skyLoaded)
        queue.releaseAhead()
        await queue.waitUntilIdle()
        #expect(engine.skyLoaded, "the tab still needs it")
        queue.unloadForMemory()
        await queue.waitUntilIdle()
        #expect(!engine.skyLoaded && queue.isTabOpen)
        _ = await queue.ask(.sky, on: frame, sourceSHA256: "abc", lens: .default).outcome.value
        #expect(engine.skyLoaded, "a click loads it again")
        queue.tabClosed()
    }

    @Test func callsToWarmShareOneRunAndOnlyTheLastToLeaveStopsIt() async throws {
        let engine = FakeSmartEngine(), queue = MaskInference(engine: engine, turns: DecodeTurns())
        engine.holdsWarmSteps = true
        let first = Task { await queue.warm() }
        try await until { engine.heldStepCount == 1 }
        let second = Task { await queue.warm() }
        try await until { queue.warmCalls == 2 }
        first.cancel()
        engine.lock.withLock { engine.holdsWarmSteps = false }
        engine.releaseStep()
        await first.value
        await second.value
        #expect(engine.steps.taken == 3 && engine.skyLoaded)
        let late = Task { await queue.warm() }
        late.cancel()
        await late.value
        await queue.waitUntilIdle()
        #expect(engine.skyLoaded, "what was finished before is not the late call's to let go")

        queue.cool()
        await queue.waitUntilIdle()
        engine.lock.withLock { engine.holdsWarmSteps = true }
        let alone = Task { await queue.warm() }
        try await until { engine.heldStepCount == 1 }
        alone.cancel()
        engine.releaseStep()
        await alone.value
        await queue.waitUntilIdle()
        #expect(engine.steps.taken == 4 && !engine.skyLoaded, "stopped after the step in flight, and let go")
    }

    @Test func aClickOvertakesTheWarmingWhichWaitsForIt() async throws {
        let (frame, folder) = try frame()
        defer { try? FileManager.default.removeItem(at: folder) }
        let engine = FakeSmartEngine(), queue = MaskInference(engine: engine, turns: DecodeTurns())
        engine.holdsWarmSteps = true
        let warming = Task { await queue.warm() }
        try await until { engine.heldStepCount == 1 }
        guard case .found = await queue.ask(.person, on: frame, sourceSHA256: "abc", lens: .default).outcome.value else { Issue.record("not found"); return }
        #expect(engine.steps.taken == 1 && engine.steps.running == 1, "the click was answered with the first step still running")

        engine.lock.withLock { (engine.holds, engine.holdsWarmSteps) = (true, false) }
        let click = queue.ask(.sky, on: frame, sourceSHA256: "abc", lens: .default)
        try await until { engine.heldCount == 1 }
        engine.releaseStep()
        try await Task.sleep(for: .milliseconds(50))
        #expect(engine.steps.taken == 1 && engine.steps.running == 0, "no step begins beside a click")
        engine.release()
        _ = await click.outcome.value
        await warming.value
        #expect(engine.steps.taken == 3 && engine.skyLoaded)
    }

    @Test func aDevelopStopsTheWarmingAndGetsTheMemoryBack() async throws {
        let engine = FakeSmartEngine(), turns = DecodeTurns(), queue = MaskInference(engine: engine, turns: turns)
        engine.holdsWarmSteps = true
        let warming = Task { await queue.warm() }
        try await until { engine.heldStepCount == 1 }
        #expect(turns.counts.previewsRunning == 1, "the develop's first frame waits for the step in flight")
        turns.isDevelopRunning = true
        queue.developWillStart()
        engine.releaseStep()
        await warming.value
        await queue.waitUntilIdle()
        #expect(engine.steps.taken == 1 && !engine.skyLoaded && engine.unloads == 1)
        #expect(turns.counts.previewsRunning == 0)
        await queue.warm()
        #expect(engine.steps.taken == 1, "nothing is loaded while a develop runs")
        turns.isDevelopRunning = false
        engine.lock.withLock { engine.holdsWarmSteps = false }
        await queue.warm()
        #expect(engine.steps.taken == 4 && engine.skyLoaded)
    }

    @Test(.timeLimit(.minutes(1))) func aClickAsADevelopIsAskedForGetsTheWarmingsTurn() async throws {
        let (frame, folder) = try frame()
        defer { try? FileManager.default.removeItem(at: folder) }
        let engine = FakeSmartEngine(), turns = DecodeTurns(), queue = MaskInference(engine: engine, turns: turns)
        engine.holdsWarmSteps = true
        let warming = Task { await queue.warm() }
        try await until { engine.heldStepCount == 1 }
        turns.isDevelopRunning = true
        let stages = Stages()
        let click = queue.ask(.sky, on: frame, sourceSHA256: "abc", lens: .default) { stages.add($0) }
        try await until { stages.all.contains(.waitingForDevelop) }
        engine.releaseStep()
        guard case .found = await click.outcome.value else { Issue.record("not found"); return }
        await warming.value
        #expect(engine.steps.taken == 1 && !engine.skyLoaded)
    }

    @Test func workOnTheModelsFilesWaitsForTheWarmingToEnd() async throws {
        let engine = FakeSmartEngine(), queue = MaskInference(engine: engine, turns: DecodeTurns())
        engine.holdsWarmSteps = true
        let warming = Task { await queue.warm() }
        try await until { engine.heldStepCount == 1 }
        async let placed = queue.serialized { engine.steps.running == 0 && !engine.lock.withLock { engine.skyLoaded } }
        let deadline = ContinuousClock.now + .seconds(5)
        while !engine.isWarmingStopped, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(2)) }
        #expect(engine.isWarmingStopped, "it asks the warming to stop, and waits for the step in flight")
        // Nothing is held after this one, so that a warming nobody stopped ends too and does not keep the test.
        engine.lock.withLock { engine.holdsWarmSteps = false }
        engine.releaseStep()
        #expect(try await placed, "no model is loaded or loading as its files are replaced")
        await warming.value
        #expect(engine.steps.taken == 1)
    }

    @Test func aSeedFromAnEarlierModelIsStaleAndNothingElseIs() {
        let da3 = ModelProvenance(recipeID: "da3-2", weightsSHA256: "w2", canarySHA256: "c", fileSHA256: "f")
        let eomt = ModelProvenance(recipeID: "eomt-1", weightsSHA256: "e1", canarySHA256: "c", fileSHA256: "f")
        let pins = SmartModelPins(sky: da3, water: eomt)
        func sky(_ recipe: String, _ weights: String = "w2", ran: Bool = false, eomtRecipe: String = "eomt-1") -> RasterProvenance {
            var p = ["model.recipe": recipe, "model.weights": weights, "veto": WaterVeto.version, "gate.revision": "2", "veto.ran": String(ran)]
            if ran { p["eomt.recipe"] = eomtRecipe; p["eomt.weights"] = "e1" }
            return FakeSmartEngine.provenance(.sky, parameters: p)
        }
        #expect(!pins.isStale(sky("da3-2"), kind: .sky))
        #expect(pins.isStale(sky("da3-1"), kind: .sky))
        #expect(pins.isStale(sky("da3-2", "w1"), kind: .sky))
        #expect(!pins.isStale(sky("da3-2", ran: true), kind: .sky))
        #expect(pins.isStale(sky("da3-2", ran: true, eomtRecipe: "eomt-0"), kind: .sky))
        #expect(!pins.isStale(sky("da3-2", ran: false, eomtRecipe: "eomt-0"), kind: .sky))
        #expect(!SmartModelPins().isStale(sky("da3-1"), kind: .sky))
        #expect(!pins.isStale(FakeSmartEngine.provenance(.subject), kind: .subject))
        #expect(pins.isStale(FakeSmartEngine.provenance(.subject, revision: "0"), kind: .background))
        #expect(pins.isStale(FakeSmartEngine.provenance(.person, revision: "0"), kind: .person))
        #expect(pins.pin(for: .sky) != SmartModelPins(sky: eomt, water: eomt).pin(for: .sky))

        let mirrored = SmartModelPins(sky: da3, water: eomt, skySquare: SkyModelRunner.squareRecipe)
        func squared(_ square: String?) -> RasterProvenance {
            var p = ["model.recipe": "da3-2", "model.weights": "w2", "veto": WaterVeto.version, "gate.revision": "2", "veto.ran": "false"]
            p["model.square"] = square
            return FakeSmartEngine.provenance(.sky, parameters: p)
        }
        #expect(SkyModelRunner.squareRecipe != SmartModelPins.edgeSkySquare)
        #expect(mirrored.isStale(squared(nil), kind: .sky))
        #expect(mirrored.isStale(squared(SmartModelPins.edgeSkySquare), kind: .sky))
        #expect(!mirrored.isStale(squared(SkyModelRunner.squareRecipe), kind: .sky))
        #expect(mirrored.pin(for: .sky) != pins.pin(for: .sky))

        let s3od = ModelProvenance(recipeID: "s3od-1", weightsSHA256: "s1", canarySHA256: "c", fileSHA256: "f")
        let vit = ModelProvenance(recipeID: "vit-1", weightsSHA256: "v1", canarySHA256: "c", fileSHA256: "f")
        let current = SmartModelPins(sky: da3, water: eomt, subject: s3od, matte: vit)
        #expect(!pins.isStale(FakeSmartEngine.provenance(.subject), kind: .subject), "a build without the new Subject offers nothing")
        #expect(current.isStale(FakeSmartEngine.provenance(.subject), kind: .subject), "today's Vision seed, on a build with the models")
        #expect(current.isStale(FakeSmartEngine.provenance(.subject), kind: .background))
        func subject(_ recipe: String = "s3od-1", _ weights: String = "s1", design: String? = SubjectDesign.version, gate: Bool = false, gateRecipe: String = "eomt-1", edge: String = "crisp", matteRecipe: String = "vit-1") -> RasterProvenance {
            var p = ["model.recipe": recipe, "model.weights": weights, "gate.ran": String(gate), "edge": edge]
            if let design { p["design"] = design }
            if gate { p["eomt.recipe"] = gateRecipe; p["eomt.weights"] = "e1" }
            if edge == "matte" { p["matte.recipe"] = matteRecipe; p["matte.weights"] = "v1" }
            return FakeSmartEngine.provenance(.subject, engine: "coreai:\(recipe)", parameters: p)
        }
        #expect(!current.isStale(subject(), kind: .subject))
        #expect(!current.isStale(subject(edge: "matte"), kind: .subject))
        #expect(!current.isStale(subject(gate: true), kind: .background))
        #expect(current.isStale(subject("s3od-0"), kind: .subject))
        #expect(current.isStale(subject("s3od-1", "s0"), kind: .subject))
        #expect(current.isStale(subject(design: "older"), kind: .subject))
        #expect(!current.isStale(subject(design: nil), kind: .subject), "a provenance that cannot say is not called stale")
        #expect(current.isStale(subject(edge: "matte", matteRecipe: "vit-0"), kind: .subject))
        #expect(!current.isStale(subject(edge: "crisp", matteRecipe: "vit-0"), kind: .subject), "the matte did not shape a crisp seed")
        #expect(current.isStale(subject(gate: true, gateRecipe: "eomt-0"), kind: .subject))
        #expect(!current.isStale(subject(gate: false, gateRecipe: "eomt-0"), kind: .subject), "EoMT did not run")
        #expect(current.pin(for: .subject) != pins.pin(for: .subject) && current.pin(for: .subject).contains("s3od-1@s1"))
        #expect(current.isStale(FakeSmartEngine.provenance(.subject, parameters: ["fallback": "s3od is unavailable"]), kind: .subject))
    }
}

@testable import ArgentCore
@testable import ArgentRoll
import Foundation
import os
import Testing
@testable import ArgentApp

struct EditReadinessPlanTests {
    typealias Inputs = EditReadiness.Inputs
    typealias Plan = EditReadiness.Plan

    private static let all = Plan(masks: true, remove: .compiled, readiesFrame: true)

    /// A 16 GB Mac with everything installed, the panel shown on a frame whose picture has been up for a while.
    private func inputs(_ change: (inout Inputs) -> Void = { _ in }) -> Inputs {
        var inputs = Inputs(memory: 16 << 30, isRollOpen: true, isSettled: true, hasMaskModels: true, hasRemoveModel: true, isFrameOpen: true,
                            isPictureUp: true, frameAge: 10, isPanelShown: true, remembersPanel: true, sinceWanted: 0)
        change(&inputs)
        return inputs
    }

    private func plan(holding: Plan = .nothing, _ change: (inout Inputs) -> Void = { _ in }) -> Plan {
        EditReadiness.plan(inputs(change), holding: holding)
    }

    @Test func aFrameWithThePanelShownHasEverythingReady() {
        #expect(plan() == Self.all)
        #expect(plan(holding: Self.all) { $0.sinceWanted = 100_000 } == Self.all, "shown, it stays without an end")
    }

    @Test func anOpenRollHasTheModelsLoadedBeforeAnyFrameIsOpened() {
        let sheet: (inout Inputs) -> Void = { $0.isFrameOpen = false; $0.isPictureUp = false; $0.isPanelShown = false }
        #expect(plan { sheet(&$0); $0.remembersPanel = false } == Plan(masks: true, remove: .loaded))
        #expect(plan(sheet) == Plan(masks: true, remove: .compiled), "left shown, the panel comes with the first frame")
        #expect(plan { sheet(&$0); $0.isSettled = false } == .nothing, "Auto and the sheet come first")
    }

    @Test(arguments: [
        { $0.memory = (16 << 30) - 1 }, { $0.isRollOpen = false }, { $0.isStopped = true }, { $0.isPressed = true }, { $0.sincePressure = 119 },
        { $0.isPanelShown = false; $0.sinceWanted = 300 }, { $0.isPanelShown = false; $0.sinceWanted = nil },
        { $0.hasMaskModels = false; $0.hasRemoveModel = false },
    ] as [@Sendable (inout Inputs) -> Void])
    func everythingIsLetGo(_ change: @Sendable (inout Inputs) -> Void) {
        #expect(plan(holding: Self.all, change) == .nothing)
    }

    @Test(arguments: [{ $0.isSettled = false }, { $0.isPictureUp = false }, { $0.frameAge = 0.49 }] as [@Sendable (inout Inputs) -> Void])
    func nothingBeginsBeforeTheFramesOwnPictureAndNothingHeldIsDroppedForIt(_ change: @Sendable (inout Inputs) -> Void) {
        #expect(plan(change) == .nothing)
        #expect(plan(holding: Self.all, change) == Plan(masks: true, remove: .compiled))
    }

    @Test func onlyWhatIsInstalledIsReadied() {
        #expect(plan { $0.hasMaskModels = false } == Plan(masks: false, remove: .compiled, readiesFrame: true))
        #expect(plan(holding: Self.all) { $0.hasRemoveModel = false } == Plan(masks: true, remove: .off, readiesFrame: true))
    }

    @Test func aCompiledSizeIsKeptWhenTheFrameIsClosed() {
        #expect(plan(holding: Self.all) { $0.isFrameOpen = false; $0.isPictureUp = false; $0.isPanelShown = false; $0.remembersPanel = false }
            == Plan(masks: true, remove: .compiled))
    }

    @Test func itLooksAgainWhenTimeAloneChangesThePlan() {
        #expect(EditReadiness.nextLook(inputs()) == nil)
        #expect(EditReadiness.nextLook(inputs { $0.frameAge = 0.125 }) == 0.375)
        #expect(EditReadiness.nextLook(inputs { $0.isPanelShown = false; $0.sinceWanted = 100 }) == 200)
        #expect(EditReadiness.nextLook(inputs { $0.isPanelShown = false; $0.sinceWanted = 0.25; $0.frameAge = 0.25 }) == 0.25)
        #expect(EditReadiness.nextLook(inputs { $0.sincePressure = 20 }) == 100)
        for change in [{ $0.memory = 8 << 30 }, { $0.isRollOpen = false }, { $0.isStopped = true }, { $0.isPressed = true }] as [(inout Inputs) -> Void] {
            #expect(EditReadiness.nextLook(inputs { $0.frameAge = 0; change(&$0) }) == nil)
        }
    }

    @Test func theLikeliestSizeIsTheLastOne() {
        #expect(LiveRemovalSteps.likeliestSize(after: nil) == (512, 512))
        #expect(LiveRemovalSteps.likeliestSize(after: (896, 640)) == (896, 640))
    }
}

@MainActor @Suite(.serialized) struct EditReadinessTests {
    @MainActor struct Opened {
        let model: RollModel
        let frames: [Frame]
        let steps: FakeRemovalSteps
        let inference: MaskInference
        let measurements: MeasurementGate

        var readiness: EditReadiness { model.readiness }

        func showFrame(_ index: Int, picture: Bool = true) {
            model.selection = index
            model.openFrame()
            if picture { showPicture(index) }
        }

        func showPicture(_ index: Int) {
            model.maskEditor.filmShown(for: frames[index], settings: model.settings(for: frames[index], stock: model.stockIndex), renderedIn: 0)
        }

        func warmed(_ index: Int) -> FakeRemovalSteps.Warmth { .frame(frames[index].url, model.lensSettings(for: frames[index])) }
    }

    /// Nothing waits here for a time that must not have passed: short times say what comes, long ones what must not.
    private func withOpened(panel: Bool = false, installed: Bool = true, memory: UInt64 = 16 << 30, settles: Bool = true, starts: Bool = true,
                            times: EditReadiness.Times = .init(frameSettle: 0.02, quiet: 0.02), _ body: (Opened, AutoDecisionStateTests.Fixture) async throws -> Void) async throws {
        let shown = UserDefaults.standard.object(forKey: "manualInspectorShown")
        defer { UserDefaults.standard.set(shown, forKey: "manualInspectorShown") }
        try await AutoDecisionStateTests.withRoll { fixture in
            let model = fixture.model(), measurements = MeasurementGate()
            try await AutoDecisionStateTests.open(fixture, in: model, through: measurements)
            defer { AutoDecisionStateTests.close(model, measurements) }
            let frames = try #require(model.roll?.frames)
            if settles {
                measurements.openAll(frames)
                _ = try #require(await model.settledDecision())
            }
            let steps = FakeRemovalSteps(library: fixture.library), inference = MaskInference(engine: SessionSmartEngine(), turns: DecodeTurns())
            model.removalRuns.steps = steps
            model.smartMasks.inference = inference
            model.maskModelsInstallStateOverride = { installed ? .downloaded : .notInstalled(hasDownloadedFiles: false) }
            model.removeModelInstallStateOverride = { installed ? .downloaded : .notInstalled(hasDownloadedFiles: false) }
            model.askAboutUnsavableAdjustments = { _ in .proceed }
            model.isAdjustmentsShown = panel
            model.readiness.memory = memory
            model.readiness.times = times
            if starts { model.readiness.start(for: model) }
            try await body(Opened(model: model, frames: frames, steps: steps, inference: inference, measurements: measurements), fixture)
            model.readiness.letGo()
        }
    }

    private func waitFor(_ what: Comment, _ condition: @MainActor () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while !condition() {
            guard ContinuousClock.now < deadline else { Issue.record("timed out waiting: \(what)"); return }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    /// Long enough for everything `Times` has at 0.02 s to have come, had it been going to.
    private func rest() async throws { try await Task.sleep(for: .milliseconds(250)) }

    @Test func anOpenRollLoadsTheModelsAndAFrameReadiesItself() async throws {
        try await withOpened { opened, _ in
            try await waitFor("the models") { opened.steps.warmth == [.models(compiles: false)] }
            #expect(opened.inference.isHolding, "the mask models are held as a tab holds them")
            opened.showFrame(0)
            try await waitFor("the frame") { opened.steps.warmth.contains(opened.warmed(0)) }
            #expect(opened.steps.warmth.contains(.models(compiles: true)))
            #expect(opened.steps.events.isEmpty, "nothing is said to be used that nobody used")
        }
    }

    @Test func aPanelLeftShownHasTheSizeCompiledBeforeAFrameOpens() async throws {
        try await withOpened(panel: true) { opened, _ in
            try await waitFor("the size") { opened.steps.warmth == [.models(compiles: true)] }
        }
    }

    @Test func nothingBeginsWhileAutoMeasures() async throws {
        try await withOpened(settles: false) { opened, _ in
            opened.showFrame(0)
            try await rest()
            #expect(opened.steps.warmth.isEmpty && !opened.inference.isHolding)
            opened.measurements.openAll(opened.frames)
            try await waitFor("the frame, once Auto has measured") { opened.steps.warmth.contains(opened.warmed(0)) }
        }
    }

    @Test func aFrameWaitsForItsOwnPicture() async throws {
        try await withOpened { opened, _ in
            opened.showFrame(0, picture: false)
            try await rest()
            #expect(!opened.steps.warmth.contains(opened.warmed(0)))
            opened.showPicture(0)
            try await waitFor("the frame") { opened.steps.warmth.contains(opened.warmed(0)) }
        }
    }

    @Test func steppingThroughARollDoesNoWorkForTheFramesPassed() async throws {
        try await withOpened(times: .init(frameSettle: 0.4, quiet: 0.02)) { opened, _ in
            for index in 0..<5 {
                opened.showFrame(index)
                try await Task.sleep(for: .milliseconds(20))
            }
            try await waitFor("the last frame") { opened.steps.warmth.contains(opened.warmed(4)) }
            #expect(!opened.steps.warmth.contains { if case .frame(let url, _) = $0 { url != opened.frames[4].url } else { false } })
            opened.showFrame(5)
            try await waitFor("the next frame") { opened.steps.warmth.contains(opened.warmed(5)) }
            #expect(!opened.steps.warmth.contains(.cool) && opened.inference.isHolding, "the models stay for the next frame")
        }
    }

    @Test func aChangeOfLensReadiesTheFrameAgainAndKeepsItsDecode() async throws {
        try await withOpened { opened, _ in
            let model = opened.model, frame = opened.frames[0]
            opened.showFrame(0)
            await model.prepareManualAdjustments(for: frame)
            model.recordVisibleAutomatic(for: frame, stock: model.stockIndex, aim: model.printAim(for: frame),
                                         settings: model.settings(for: frame, stock: model.stockIndex))
            try await waitFor("the frame") { opened.steps.warmth.contains(opened.warmed(0)) }
            let before = opened.warmed(0), lens = try LensSettings(arguments: "distortion-amount=150")
            model.setManualAdjustments(model.manualAdjustments(for: frame).settingLens(lens), for: frame)
            try #require(opened.warmed(0) != before)
            opened.showPicture(0)
            try await waitFor("the frame again") { opened.steps.warmth.contains(opened.warmed(0)) }
            try await model.flushManualSaves()
        }
    }

    @Test(arguments: [false, true]) func aDevelopHasTheMemoryAndOnlyAShownPanelTakesItBack(panel: Bool) async throws {
        try await withOpened(panel: panel) { opened, fixture in
            let model = opened.model
            opened.showFrame(0)
            try await waitFor("the frame") { opened.steps.warmth.contains(opened.warmed(0)) }
            var atTheJobs: (warmth: [FakeRemovalSteps.Warmth], events: [FakeRemovalSteps.Event], masks: Bool)?
            model.observeDevelopJobs = { _ in
                atTheJobs = (opened.steps.warmth, opened.steps.events, opened.inference.isHolding)
                model.stopDevelop()
            }
            model.startDevelop(to: fixture.folder.appendingPathComponent("Export"))
            await model.developTask?.value
            let jobs = try #require(atTheJobs)
            #expect(jobs.warmth.last == .cool && jobs.events == [.developWillStart] && !jobs.masks)
            let gone = jobs.warmth.count
            if panel {
                try await waitFor("the frame again") { opened.steps.warmth.dropFirst(gone).contains(opened.warmed(0)) }
                #expect(opened.inference.isHolding)
            } else {
                try await rest()
                #expect(opened.steps.warmth.count == gone && !opened.inference.isHolding)
                opened.showFrame(1)
                try await waitFor("the next frame opened") { opened.steps.warmth.contains(opened.warmed(1)) }
            }
        }
    }

    @Test func memoryPressureLetsAllGoAndItComesBackAfterARest() async throws {
        try await withOpened(panel: true, times: .init(frameSettle: 0.02, quiet: 0.02, pressureRest: 0.3)) { opened, _ in
            opened.showFrame(0)
            try await waitFor("the frame") { opened.steps.warmth.contains(opened.warmed(0)) }
            opened.inference.tabOpened()
            let engine = try #require(opened.inference.engine as? SessionSmartEngine)
            await opened.inference.waitUntilIdle()
            let unloads = engine.lock.withLock { engine.unloads }
            opened.readiness.pressureChanged(isHigh: true)
            #expect(opened.steps.warmth.suffix(2) == [.cool, .unloadForMemory], "not after the idle time")
            #expect(!opened.inference.isHolding && opened.readiness.held == .nothing)
            await opened.inference.waitUntilIdle()
            #expect(engine.lock.withLock { engine.unloads } > unloads && opened.inference.isTabOpen, "under an open tab too")
            opened.inference.tabClosed()
            let count = opened.steps.warmth.count
            opened.readiness.pressureChanged(isHigh: false)
            #expect(opened.steps.warmth.count == count)
            try await waitFor("the frame again") { opened.steps.warmth.dropFirst(count).contains(opened.warmed(0)) }
        }
    }

    @Test func allIsLetGoSomeTimeAfterThePanelWasLastShown() async throws {
        try await withOpened(panel: true, times: .init(frameSettle: 0.02, quiet: 0.02, stay: 0.3)) { opened, _ in
            opened.showFrame(0)
            try await waitFor("the frame") { opened.steps.warmth.contains(opened.warmed(0)) }
            try await Task.sleep(for: .milliseconds(500))
            #expect(!opened.steps.warmth.contains(.cool) && opened.inference.isHolding, "shown, it stays")
            opened.model.isAdjustmentsShown = false
            try await waitFor("the end of the stay") { opened.steps.warmth.last == .cool }
            #expect(!opened.inference.isHolding)
        }
    }

    @Test func aTabOpenedByHandKeepsTheMaskModelsWhenTheRestIsLetGo() async throws {
        try await withOpened { opened, _ in
            opened.showFrame(0)
            try await waitFor("the models") { opened.inference.isHolding }
            opened.inference.tabOpened()
            opened.readiness.letGo()
            #expect(opened.inference.isTabOpen && !opened.inference.isHolding)
            opened.inference.tabClosed()
            #expect(!opened.inference.isTabOpen)
        }
    }

    @Test func aModelBeingDeletedStopsTheFramesWorkAndMasksAreReadiedWithoutIt() async throws {
        try await withOpened(panel: true) { opened, _ in
            opened.showFrame(0)
            try await waitFor("the frame") { opened.steps.warmth.contains(opened.warmed(0)) }
            opened.model.isRemovingRemoveModel = true
            opened.readiness.refresh()
            #expect(opened.steps.warmth.last == .cool && opened.readiness.held.remove == .off && opened.inference.isHolding)
            let count = opened.steps.warmth.count
            try await rest()
            #expect(opened.steps.warmth.count == count, "nothing warms an engine whose model is going")
            opened.model.isRemovingRemoveModel = false
            opened.readiness.refresh()
            try await waitFor("the frame again") { opened.steps.warmth.dropFirst(count).contains(opened.warmed(0)) }
        }
    }

    @Test func anEngineMadeAgainIsReadiedAgain() async throws {
        try await withOpened(panel: true) { opened, _ in
            opened.showFrame(0)
            try await waitFor("the frame") { opened.steps.warmth.contains(opened.warmed(0)) }
            opened.model.removeModelChanged()
            await opened.model.removalRuns.modelTask?.value
            #expect(opened.steps.events.contains(.forgetEngine))
            let count = opened.steps.warmth.count
            try await waitFor("the engine and the frame") {
                let since = opened.steps.warmth.dropFirst(count)
                return opened.steps.warmth.filter { $0 == .models(compiles: true) }.count > 1 && since.contains(opened.warmed(0))
            }
        }
    }

    @Test(arguments: [true, false]) func aSmallMacAndOneWithoutTheModelsAreAsTheyWere(isSmall: Bool) async throws {
        try await withOpened(panel: true, installed: isSmall, memory: isSmall ? (16 << 30) - 1 : 64 << 30) { opened, _ in
            opened.showFrame(0)
            try await rest()
            #expect(opened.steps.warmth.isEmpty && opened.steps.events.isEmpty && !opened.inference.isHolding)
            #expect(!opened.model.maskModels.isShown && !opened.model.removeModel.isShown, "no sheet is shown and no download begins")
        }
    }

    /// `DecodeTurns` orders nothing while no develop runs, so what keeps warming out of the way is the order of the queue.
    @Test func theMaskPictureIsMadeAfterEverythingThatWaitsForADecode() async throws {
        try await withOpened(starts: false) { opened, _ in
            let films = try #require(opened.model.films), frames = opened.frames
            let started = OSAllocatedUnfairLock(initialState: [String]()), gate = DispatchSemaphore(value: 0)
            films.observeWork = { line in
                guard line.hasSuffix(" +"), line.hasPrefix("sheet-decode ") || line.hasPrefix("mask-input-decode ") else { return }
                started.withLock { $0.append(line) }
                gate.wait()
            }
            defer { films.observeWork = nil; for _ in 0..<16 { gate.signal() } }
            var asked = frames[0..<4].map { frame in Task { _ = await films.measure(frame, priority: .low) } }
            try await waitFor("the decodes under way") { started.withLock { $0.count } >= 2 }
            asked.append(Task { _ = await films.maskInputPicture(frames[7], lens: .default, priority: .veryLow) })
            try await rest()
            asked += zip(frames[4..<7], [Operation.QueuePriority.low, .normal, .high]).map { frame, priority in
                Task { _ = await films.measure(frame, priority: priority) }
            }
            try await rest()
            for count in 3...8 {
                gate.signal()
                try await waitFor("the next decode") { started.withLock { $0.count } >= min(count, 8) }
            }
            for _ in 0..<8 { gate.signal() }
            for task in asked { await task.value }
            let order = started.withLock { $0 }
            #expect(order.count == 8 && order.last == "mask-input-decode \(frames[7].name) +", "\(order)")
        }
    }

    @Test func followingTheModelTakesTheMainActorUnderAMillisecond() async throws {
        try await withOpened(panel: true) { opened, _ in
            opened.showFrame(0)
            try await waitFor("the frame") { opened.steps.warmth.contains(opened.warmed(0)) }
            let clock = ContinuousClock()
            var times: [Double] = []
            for index in 0..<200 {
                opened.showFrame(index % 8)
                times.append(clock.measure { opened.readiness.refresh() }.milliseconds)
            }
            times.sort()
            #expect(times[100] < 1, "median \(times[100]) ms, longest \(times[199]) ms")
        }
    }
}

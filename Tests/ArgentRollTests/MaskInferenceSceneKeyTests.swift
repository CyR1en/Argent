import ArgentCore
import Foundation
import Synchronization
import Testing
@testable import ArgentRoll

@Suite struct MaskInferenceSceneKeyTests {
    @MainActor @Test func aMainActorAskResolvesTheSceneOffTheMainThread() async throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let frame = try raw(in: folder)
        let onMainThread = Mutex<Bool?>(nil)
        let engine = try SceneSmartEngine(checkKeyThread: { onMainThread.withLock { $0 = Thread.isMainThread } })
        let inference = MaskInference(engine: engine, turns: DecodeTurns())
        let maskFrame = try FakeSmartEngine.maskFrame()

        let asked = inference.ask(.person, on: frame, sourceSHA256: "abc", lens: .default)

        #expect(await asked.outcome.value == .found(FakeSmartEngine.seed(.person), maskFrame))
        let resolvedOnMain = onMainThread.withLock { $0 }
        #expect(resolvedOnMain == false)
    }

    @Test func cancellingAnOutcomeDropsPendingWorkBeforeAndDuringSceneLookup() async throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let first = try raw(in: folder)
        let next = try raw(in: folder, named: "DSC2.ARW")
        let (started, signal) = AsyncStream<Void>.makeStream()
        let release = DispatchSemaphore(value: 0)
        let engine = try SceneSmartEngine(checkKeyThread: {
            signal.yield(())
            signal.finish()
            _ = release.wait(timeout: .now() + 5)
        })
        let inference = MaskInference(engine: engine, turns: DecodeTurns())

        let resolving = inference.ask(.person, on: first, sourceSHA256: "abc", lens: .default)
        for await _ in started { break }
        let queued = inference.ask(.person, on: next, sourceSHA256: "abc", lens: .default)
        #expect(inference.isRunning(on: first.url))
        #expect(inference.isRunning(on: next.url))

        queued.outcome.cancel()
        resolving.outcome.cancel()
        #expect(!inference.isRunning(on: first.url))
        release.signal()

        #expect(await queued.outcome.value == .cancelled)
        #expect(await resolving.outcome.value == .cancelled)
        #expect(!inference.isRunning(on: next.url))
        #expect(inference.statistics.runs == 0)
    }

    @Test func aPersonMaskAfterRemoveMeasuresTheRepairedScene() async throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let frame = try raw(in: folder)
        let engine = try SceneSmartEngine()
        let inference = MaskInference(engine: engine, turns: DecodeTurns())
        let patchID = try #require(PatchID(hex: String(repeating: "a", count: 64)))
        let removal = Removal(patch: try PatchRef(id: patchID, width: 16, height: 16))
        let hidden = try LensSettings.default.settingRemovals([removal.setting(isOn: false)])
        let repaired = try LensSettings.default.settingRemovals([removal])
        let maskFrame = try FakeSmartEngine.maskFrame()

        let before = await inference.ask(.person, on: frame, sourceSHA256: "abc", lens: .default).outcome.value
        let withHiddenRemoval = await inference.ask(.person, on: frame, sourceSHA256: "abc", lens: hidden).outcome.value
        let after = await inference.ask(.person, on: frame, sourceSHA256: "abc", lens: repaired).outcome.value
        let unchanged = await inference.ask(.person, on: frame, sourceSHA256: "abc", lens: repaired).outcome.value

        #expect(before == .found(FakeSmartEngine.seed(.person), maskFrame))
        #expect(withHiddenRemoval == before)
        #expect(after == .nothingFound(.person, FakeSmartEngine.provenance(.person), maskFrame))
        #expect(unchanged == after)
        #expect(inference.statistics.runs == 2 && inference.statistics.kept == 2)
    }

    @Test func aLensChangeDoesNotJoinASelectionOfTheEarlierScene() async throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let frame = try raw(in: folder)
        let corrected = try LensSettings(arguments: "defringe-purple=8")
        let engine = try SceneSmartEngine()
        let turns = DecodeTurns()
        let inference = MaskInference(engine: engine, turns: turns)
        turns.isDevelopRunning = true
        // Both asks are pending while the develop holds its frame's turn.
        try #require(turns.admitFrame(fits: { _ in true }, stopped: { false }) == false)
        let original = inference.ask(.subject, on: frame, sourceSHA256: "abc", lens: .default)
        let changed = inference.ask(.subject, on: frame, sourceSHA256: "abc", lens: corrected)
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            let counts = inference.statistics
            if counts.runs + counts.joined == 2 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(inference.statistics.runs == 2 && inference.statistics.joined == 0)
        turns.frameLeft()
        turns.isDevelopRunning = false

        let maskFrame = try FakeSmartEngine.maskFrame()
        #expect(await original.outcome.value == .found(FakeSmartEngine.seed(.subject), maskFrame))
        #expect(await changed.outcome.value == .found(FakeSmartEngine.seed(.subject, value: 128), maskFrame))
        #expect(inference.statistics.runs == 2 && inference.statistics.joined == 0)
    }

    private func raw(in folder: URL, named name: String = "DSC1.ARW") throws -> Frame {
        let url = folder.appendingPathComponent(name)
        try Data([1, 2, 3]).write(to: url)
        return Frame(id: 0, url: url, info: ARWFrameInfo())
    }

    /// Uses the preview's scene identity, with a selection that makes the input scene observable without a model or real RAW.
    private final class SceneSmartEngine: SmartMaskEngine {
        let films: FilmPreviews
        let checkKeyThread: @Sendable () -> Void

        init(checkKeyThread: @escaping @Sendable () -> Void = {}) throws {
            films = try FilmPreviews(stocks: [], decoderChoices: DecoderChoices(route: .apple))
            self.checkKeyThread = checkKeyThread
        }

        func availability(of kind: SmartKind) -> SmartAvailability { .available }
        var pins: SmartModelPins { SmartModelPins() }
        func pictureKey(of frame: Frame, lens: LensSettings) -> String? {
            checkKeyThread()
            return films.key(frame, lens: lens)
        }
        func picture(of frame: Frame, lens: LensSettings, stopped: @escaping @Sendable () -> Bool) async -> SmartPictureHandle? {
            SmartPictureHandle(frame: frame.url, content: lens)
        }

        func find(_ kind: SmartKind, on picture: SmartPictureHandle, frame: Frame, sourceSHA256: String,
                  stage: @escaping @Sendable (SmartStage) -> Void) async throws -> (SmartResult, MaskFrame) {
            let lens = try #require(picture.content as? LensSettings)
            let maskFrame = try FakeSmartEngine.maskFrame()
            if lens.removals.contains(where: \.isOn) {
                return (.nothingFound(kind, FakeSmartEngine.provenance(kind)), maskFrame)
            }
            let value: UInt8 = lens.defringe.purpleAmount > 0 ? 128 : 255
            return (.seed(FakeSmartEngine.seed(kind, value: value)), maskFrame)
        }

        func unloadSky() async -> Bool { false }
        func releasePictures() {}
    }
}
